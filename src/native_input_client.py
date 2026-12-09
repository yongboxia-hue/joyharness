"""Synchronous client for the native macOS keyboard-output gateway.

Maintains a persistent keep-alive Unix domain socket connection protected by a
lock (avoiding per-keystroke socket/connect/accept/close overhead) while
transparently reconnecting if the gateway restarts or closes an idle/one-shot
socket.
"""

from __future__ import annotations

import itertools
import json
import os
import socket
import tempfile
import threading
from pathlib import Path

DEFAULT_GATEWAY_TIMEOUT = 3.0
_MAX_RESPONSE_BYTES = 65_536
_request_counter = itertools.count(1)


class NativeInputError(RuntimeError):
    pass


class NativeInputClient:
    def __init__(
        self,
        socket_path: str | Path,
        timeout: float = DEFAULT_GATEWAY_TIMEOUT,
        auth_token: str | None = None,
    ) -> None:
        self.socket_path = str(socket_path)
        self.timeout = float(timeout)
        self.auth_token = auth_token
        self._lock = threading.Lock()
        self._sock: socket.socket | None = None
        self._recv_buf = bytearray()
        self._pid = os.getpid()

    @classmethod
    def from_environment(cls) -> "NativeInputClient | None":
        if os.environ.get("JOYHARNESS_INPUT_BACKEND", "").lower() != "native":
            return None
        path = os.environ.get("JOYHARNESS_NATIVE_INPUT_SOCKET")
        if not path:
            path = str(Path(tempfile.gettempdir()) / "joyharness-runtime" / "input.sock")
        token = os.environ.get("JOYHARNESS_GATEWAY_TOKEN") or None
        return cls(path, auth_token=token)

    def close(self) -> None:
        with self._lock:
            self._close_locked()

    def _close_locked(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
        self._recv_buf.clear()

    def _connect_locked(self) -> socket.socket:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            sock.settimeout(self.timeout)
            sock.connect(self.socket_path)
        except BaseException:
            try:
                sock.close()
            except OSError:
                pass
            raise
        self._sock = sock
        self._recv_buf.clear()
        return sock

    def request(self, operation: str, **payload) -> dict:
        request_id = f"{self._pid}-{next(_request_counter)}"
        request: dict = {"id": request_id, "operation": operation, **payload}
        if self.auth_token is not None:
            request["token"] = self.auth_token
        encoded = (json.dumps(request, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")

        with self._lock:
            reused = self._sock is not None
            try:
                sock = self._sock if reused else self._connect_locked()
                sock.settimeout(self.timeout)
                sock.sendall(encoded)
                response_data = self._read_line_locked(sock)
            except (OSError, TimeoutError, NativeInputError) as first_error:
                self._close_locked()
                # If a *previously open* keep-alive socket was closed by the
                # server while idle (or the server only serves one request per
                # connection), reconnect once and send the request cleanly.
                # Never retry on TimeoutError — the server may already be running
                # the action.
                is_stale_disconnect = reused and (
                    isinstance(first_error, (BrokenPipeError, ConnectionResetError))
                    or (
                        isinstance(first_error, NativeInputError)
                        and "closed without a response" in str(first_error)
                    )
                )
                if not is_stale_disconnect:
                    if isinstance(first_error, NativeInputError):
                        raise
                    raise NativeInputError(
                        f"Native input gateway unavailable: {first_error}"
                    ) from first_error
                try:
                    sock = self._connect_locked()
                    sock.sendall(encoded)
                    response_data = self._read_line_locked(sock)
                except NativeInputError:
                    self._close_locked()
                    raise
                except (OSError, TimeoutError) as retry_error:
                    self._close_locked()
                    raise NativeInputError(
                        f"Native input gateway unavailable: {retry_error}"
                    ) from retry_error

        try:
            response = json.loads(response_data)
        except json.JSONDecodeError as error:
            raise NativeInputError("Native input gateway returned invalid JSON") from error
        if not isinstance(response, dict):
            raise NativeInputError("Native input gateway returned invalid JSON")
        if response.get("id") != request_id or response.get("operation") != operation:
            raise NativeInputError("Native input gateway returned a mismatched response")
        if response.get("ok") is not True:
            raise NativeInputError(response.get("error") or "Native input gateway rejected the action")
        return response

    def _read_line_locked(self, connection: socket.socket) -> str:
        buf = self._recv_buf
        while True:
            newline = buf.find(b"\n")
            if newline != -1:
                line = bytes(buf[:newline])
                del buf[: newline + 1]
                try:
                    return line.decode("utf-8")
                except UnicodeDecodeError as error:
                    raise NativeInputError("Native input gateway returned invalid UTF-8") from error
            chunk = connection.recv(4096)
            if not chunk:
                raise NativeInputError("Native input gateway closed without a response")
            buf.extend(chunk)
            if len(buf) > _MAX_RESPONSE_BYTES:
                raise NativeInputError("Native input response exceeded 64 KiB")
