"""Keyboard simulation wrapper — macOS native-client only.

All real key synthesis happens on the Swift side (InputGateway.swift,
CoreGraphicsKeyboardEmitter), reached over the local Unix socket set up by
NativeInputClient.

Thread-safe and reference-counted: when both left and right Joy-Cons (or two
mappings on one controller) hold the same modifier key, the key stays down
until the last holder releases it. `tap` and `send_combination` execute as a
single gateway transaction (no duplicate client-side release/press round-trips).
"""

from __future__ import annotations

import logging
import threading

from .native_input_client import NativeInputClient

logger = logging.getLogger(__name__)

_KEY_ALIASES: dict[str, str] = {
    "command": "cmd",
    "cmd_l": "cmd",
    "windows": "cmd",
    "win": "cmd",
    "super": "cmd",
    "control": "ctrl",
    "ctrl_l": "ctrl",
    "option": "alt",
    "alt_l": "alt",
    "return": "enter",
    "esc": "escape",
    "function": "fn",
}

_state_lock = threading.RLock()
_held_counts: dict[str, int] = {}
# Kept in sync with `_held_counts.keys()` for any diagnostic/test inspection.
_held_keys: set[str] = set()
_client_cache: NativeInputClient | None = None
_client_resolved = False


def normalize_key(key_name: str) -> str:
    lower = key_name.lower().strip()
    return _KEY_ALIASES.get(lower, lower)


def _native_client() -> NativeInputClient:
    global _client_cache, _client_resolved
    with _state_lock:
        if not _client_resolved:
            _client_cache = NativeInputClient.from_environment()
            _client_resolved = True
        if _client_cache is None:
            raise RuntimeError(
                "JoyHarness runtime tried to send a key without the native input "
                "backend configured. Set JOYHARNESS_INPUT_BACKEND=native and "
                "JOYHARNESS_NATIVE_INPUT_SOCKET before starting (RuntimeManager.swift "
                "and scripts/start-joyharness.sh already do this)."
            )
        return _client_cache


def is_valid_key(key_name: str) -> bool:
    return _is_valid_key_static(key_name)


# ---------------------------------------------------------------------------
# Public API (unchanged interface)
# ---------------------------------------------------------------------------

def press(key: str) -> None:
    """Hold a key down. Reference-counted across concurrent holders."""
    canonical = normalize_key(key)
    with _state_lock:
        current = _held_counts.get(canonical, 0)
        if current > 0:
            _held_counts[canonical] = current + 1
            return
        try:
            _native_client().request("press", key=canonical)
            _held_counts[canonical] = 1
            _held_keys.add(canonical)
            logger.debug("keyboard press: %s", canonical)
        except Exception:
            logger.exception("keyboard press failed: %s", canonical)
            raise


def release(key: str) -> None:
    """Release one hold on a key; sends key-up when the last holder releases."""
    canonical = normalize_key(key)
    with _state_lock:
        current = _held_counts.get(canonical, 0)
        if current <= 0:
            return
        if current > 1:
            _held_counts[canonical] = current - 1
            return
        try:
            _native_client().request("release", key=canonical)
            _held_counts.pop(canonical, None)
            _held_keys.discard(canonical)
            logger.debug("keyboard release: %s", canonical)
        except Exception:
            logger.exception("keyboard release failed: %s", canonical)
            raise


def tap(key: str, duration: float = 0.02) -> None:
    """Press and release a key in a single native gateway transaction.

    InputGateway already temporarily releases and restores any matching held
    key atomically, saving two extra IPC round-trips and preventing stuck state
    if an intermediate request fails.
    """
    canonical = normalize_key(key)
    with _state_lock:
        try:
            _native_client().request(
                "tap",
                key=canonical,
                duration_ms=max(1, min(10_000, round(duration * 1000))),
            )
        except Exception:
            logger.exception("keyboard tap failed: %s", canonical)
            raise
    logger.debug("keyboard tap: %s", canonical)


def send_combination(keys: list[str], hold: float = 0.05) -> None:
    """Press multiple keys simultaneously, then release in reverse order.

    Executed as a single transaction in InputGateway, which handles held-key
    suspension and restoration atomically.
    """
    canonical_keys = [normalize_key(k) for k in keys]
    with _state_lock:
        try:
            _native_client().request(
                "combination",
                keys=canonical_keys,
                hold_ms=max(1, min(10_000, round(hold * 1000))),
            )
        except Exception:
            logger.exception("keyboard combination failed: %s", "+".join(canonical_keys))
            raise
    logger.debug("keyboard combination: %s", "+".join(canonical_keys))


def focus_input() -> None:
    """Move the caret into the frontmost window's text input.

    The native app does the work: reading and writing the accessibility tree
    needs the Accessibility grant, which only it holds.
    """
    try:
        result = _native_client().request("focus_input")
        logger.info("focus input → %s", result.get("detail", "ok"))
    except Exception as error:
        # Not every window has somewhere to type, so this must not tear the
        # reader down -- but it is logged at INFO, because a button that
        # silently does nothing is indistinguishable from a broken one.
        logger.info("focus input did nothing: %s", error)


def run_script(
    script_id: str,
    kind: str,
    content: str,
    timeout_seconds: float = 5.0,
) -> None:
    """Ask the native app to execute a user-defined script asynchronously.

    Running inside the native app process inherits macOS Accessibility and
    Automation grants and never blocks the HID read loop.
    """
    try:
        result = _native_client().request(
            "run_script",
            script_id=script_id,
            kind=kind,
            content=content,
            timeout_ms=max(500, min(60_000, round(float(timeout_seconds) * 1000))),
        )
        logger.info("run script [%s] → %s", script_id, result.get("detail", "started"))
    except Exception as error:
        logger.warning("run script [%s] failed: %s", script_id, error)


def release_all() -> None:
    """Release every currently held key on the native gateway.

    Always notifies the gateway when configured, even if local `_held_keys` is
    empty, because a previous `press` could have succeeded on Swift before its
    acknowledgement timed out.
    """
    with _state_lock:
        had_local = bool(_held_counts or _held_keys)
        _held_counts.clear()
        _held_keys.clear()
        try:
            if not _client_resolved:
                client = NativeInputClient.from_environment()
                if client is None:
                    return
            else:
                client = _client_cache
                if client is None:
                    return
            client.request("release_all")
        except Exception:
            if had_local:
                logger.warning("keyboard release_all failed", exc_info=True)
            else:
                logger.debug("keyboard release_all skipped/failed", exc_info=True)


def is_held(key: str) -> bool:
    """Check if a key is currently being held."""
    canonical = normalize_key(key)
    with _state_lock:
        return _held_counts.get(canonical, 0) > 0


def type_text(text: str) -> None:
    """Type a string."""
    with _state_lock:
        _native_client().request("type_text", text=text)
    logger.debug("typed: %s", text)


def _is_valid_key_static(key_name: str) -> bool:
    lower = key_name.lower().strip()
    if len(lower) == 1:
        return lower in set("abcdefghijklmnopqrstuvwxyz0123456789=-[]';\\,/.`")
    return lower in {
        "ctrl", "control", "ctrl_l", "ctrl_r", "alt", "alt_l", "alt_r", "option",
        "shift", "shift_l", "shift_r", "cmd", "command", "cmd_l", "cmd_r",
        "windows", "win", "super", "enter", "return", "tab", "space", "backspace",
        "delete", "escape", "esc", "up", "down", "left", "right", "home", "end",
        "page_up", "page_down", "caps_lock", "print_screen", "insert", "menu", "num_lock",
        "pause", "scroll_lock", "fn", "function",
        *(f"f{index}" for index in range(1, 21)),
    }
