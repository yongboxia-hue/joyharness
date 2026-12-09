"""Property-based & randomized stateful regression tests for JoyHarness.

Encodes every historical production bug (2026-09-14 SIGABRT/orphan/status race,
2026-09-15 corrupt status & upgrade overlap, 2026-10-16 & 2026-12-07/09 SIGPIPE
timeout + short_long misfire + reader thread death, v0.2.0 config merge, v0.2.2
combo modifier flags, v0.2.4 IMU sleep & script redaction) plus newly audited
invariants (zero deadzone div-by-zero, AppleScript injection, multi-source key
refcounting, partial-failure modifier rollback, lock-file non-truncation,
atomic IPC command claiming).

Zero external dependencies so GitHub Actions runs the entire suite out of the
box. Override seed with JOYHARNESS_PROP_SEED=<int> to reproduce or explore.
"""

from __future__ import annotations

import copy
import json
import math
import os
import random
import socket
import string
import struct
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from src import (
    config_loader,
    hid_access,
    joystick_handler,
    key_mapper,
    key_repeat,
    keyboard_output,
    process_guard,
    runtime_ipc,
    side_button_reader,
    window_switcher,
)
from src.native_input_client import NativeInputClient, NativeInputError

_BASE_SEED = int(os.environ.get("JOYHARNESS_PROP_SEED", "20261209"))
_SHIPPED_CONFIG = config_loader.load_config(config_loader.USER_CONFIG_PATH)


def _rng(offset: int) -> random.Random:
    return random.Random(_BASE_SEED + offset)


class FakeKeyboardBackend:
    """In-memory fault-injecting keyboard output simulator."""

    def __init__(self, rng: random.Random, fail_rate: float = 0.0) -> None:
        self.rng = rng
        self.fail_rate = fail_rate
        self.held_counts: dict[str, int] = {}
        self.events: list[tuple[str, object]] = []
        self.discrete_actions_fired: list[tuple[str, object]] = []

    def _maybe_fail(self, op: str) -> None:
        if self.fail_rate > 0 and self.rng.random() < self.fail_rate:
            msg = self.rng.choice([
                "Native input gateway unavailable: timed out",
                "Native input gateway closed without a response",
                "Native input gateway unavailable: [Errno 61] Connection refused",
            ])
            raise NativeInputError(msg)

    def press(self, key: str) -> None:
        canonical = keyboard_output.normalize_key(key)
        self._maybe_fail("press")
        self.held_counts[canonical] = self.held_counts.get(canonical, 0) + 1
        self.events.append(("press", canonical))

    def release(self, key: str) -> None:
        canonical = keyboard_output.normalize_key(key)
        self._maybe_fail("release")
        cur = self.held_counts.get(canonical, 0)
        if cur > 1:
            self.held_counts[canonical] = cur - 1
        else:
            self.held_counts.pop(canonical, None)
        self.events.append(("release", canonical))

    def tap(self, key: str, duration: float = 0.02) -> None:
        canonical = keyboard_output.normalize_key(key)
        self._maybe_fail("tap")
        self.events.append(("tap", canonical))
        self.discrete_actions_fired.append(("tap", canonical))

    def send_combination(self, keys: list[str], hold: float = 0.05) -> None:
        canonical = tuple(keyboard_output.normalize_key(k) for k in keys)
        self._maybe_fail("combination")
        self.events.append(("combination", canonical))
        self.discrete_actions_fired.append(("combination", canonical))

    def focus_input(self) -> None:
        self.events.append(("focus_input", None))
        self.discrete_actions_fired.append(("focus_input", None))

    def run_script(self, script_id: str, kind: str, content: str, timeout_seconds: float = 5.0) -> None:
        self.events.append(("run_script", script_id))
        self.discrete_actions_fired.append(("run_script", script_id))

    def release_all(self) -> None:
        self.held_counts.clear()
        self.events.append(("release_all", None))

    def type_text(self, text: str) -> None:
        self._maybe_fail("type_text")
        self.events.append(("type_text", text))


class KeyMapperPropertyTests(unittest.TestCase):
    """Stateful property tests covering 2026-10-16, 12-07 & 12-09 failure modes."""

    def test_short_long_mutual_exclusion_under_gateway_timeout(self) -> None:
        """Exact regression for 2026-10-16 & 2026-12-07: long-press A (shift+enter)
        timing out must NEVER cause cleanup or subsequent release to misfire Enter.
        """
        rng = _rng(101)
        for trial in range(150):
            now = [100.0]
            fired: list[list[str]] = []
            fail_long = rng.choice([True, False])
            cleanup_kind = rng.choice(["cancel", "release", "cancel_then_release"])

            def fake_combo(keys: list[str], hold: float = 0.05) -> None:
                fired.append(list(keys))
                if fail_long and keys == ["shift", "enter"]:
                    raise NativeInputError("Native input gateway unavailable: timed out")

            with (
                patch.object(key_mapper.time, "monotonic", side_effect=lambda: now[0]),
                patch.object(key_mapper.time, "sleep"),
                patch.object(keyboard_output, "send_combination", side_effect=fake_combo),
                patch.object(keyboard_output, "release_all"),
                patch.object(key_repeat, "system_key_repeat", return_value=(0.375, 0.09)),
            ):
                mapper = key_mapper.KeyMapper(copy.deepcopy(_SHIPPED_CONFIG), mode="single_right")
                mapper.button_down_name("A")
                now[0] += rng.uniform(0.36, 2.0)
                if fail_long:
                    with self.assertRaises(NativeInputError):
                        mapper.poll()
                else:
                    mapper.poll()

                if cleanup_kind == "cancel":
                    mapper.cancel_all_inputs()
                elif cleanup_kind == "release":
                    mapper.button_up_name("A")
                else:
                    mapper.cancel_all_inputs()
                    mapper.button_up_name("A")

                self.assertEqual(
                    fired,
                    [["shift", "enter"]],
                    f"trial={trial} fail_long={fail_long} cleanup={cleanup_kind} misfired: {fired}",
                )

    def test_random_stateful_traces_never_misfire_on_cancel_or_leak_pending(self) -> None:
        """250 randomized traces x 40 actions with fault injection."""
        rng = _rng(202)
        buttons = ["A", "B", "X", "Y", "R", "ZR", "Plus", "Home", "RStick", "SL", "SR"]
        directions = ["up", "down", "left", "right"]

        for trial in range(250):
            now = [1000.0]
            cfg = copy.deepcopy(_SHIPPED_CONFIG)
            # Also exercise double_tap and multi_trigger with optional slots.
            cfg["profiles"]["single_right"]["mappings"]["buttons"]["SL"] = {
                "action": "double_tap",
                "single": {"keys": ["cmd", "l"]},
                "double": {"keys": ["cmd", "k"]},
            }
            cfg["profiles"]["single_right"]["mappings"]["buttons"]["SR"] = {
                "action": "multi_trigger",
                "tap": {"keys": ["escape"]},
                "double": {"keys": ["cmd", "w"]},
                "hold": {"keys": ["shift", "enter"]},
            }
            backend = FakeKeyboardBackend(rng, fail_rate=rng.uniform(0.0, 0.45))

            with (
                patch.object(key_mapper.time, "monotonic", side_effect=lambda: now[0]),
                patch.object(key_mapper.time, "sleep"),
                patch.object(keyboard_output, "press", side_effect=backend.press),
                patch.object(keyboard_output, "release", side_effect=backend.release),
                patch.object(keyboard_output, "tap", side_effect=backend.tap),
                patch.object(keyboard_output, "send_combination", side_effect=backend.send_combination),
                patch.object(keyboard_output, "focus_input", side_effect=backend.focus_input),
                patch.object(keyboard_output, "run_script", side_effect=backend.run_script),
                patch.object(keyboard_output, "release_all", side_effect=backend.release_all),
                patch.object(key_repeat, "system_key_repeat", return_value=(0.375, 0.09)),
            ):
                mapper = key_mapper.KeyMapper(cfg, mode="single_right")
                for _ in range(40):
                    now[0] += rng.choice([0.0, 0.01, 0.05, 0.2, 0.4, 1.0, 3.5])
                    op = rng.choice([
                        "down", "up", "poll", "stick", "center",
                        "pause", "resume", "allow", "cancel", "reload",
                    ])
                    try:
                        if op == "down":
                            mapper.button_down_name(rng.choice(buttons))
                        elif op == "up":
                            mapper.button_up_name(rng.choice(buttons))
                        elif op == "poll":
                            mapper.poll()
                        elif op == "stick":
                            mapper.stick_direction(rng.choice(directions))
                        elif op == "center":
                            mapper.stick_centered()
                        elif op == "pause":
                            before = len(backend.discrete_actions_fired)
                            mapper.set_paused(True)
                            self._assert_all_pending_empty(mapper, trial, "pause")
                            self.assertEqual(backend.held_counts, {})
                            # Escape tap during app_switch cancel is allowed; no combo/enter misfire.
                            added = backend.discrete_actions_fired[before:]
                            for kind, val in added:
                                self.assertEqual((kind, val), ("tap", "escape"))
                        elif op == "resume":
                            mapper.set_paused(False)
                        elif op == "allow":
                            choice = rng.choice([None, ["A"], ["B", "X"], ["ZR"]])
                            prev_allowed = mapper._allowed_buttons
                            next_allowed = frozenset(choice) if choice is not None else None
                            mapper.set_allowed_buttons(choice)
                            if next_allowed != prev_allowed:
                                self._assert_all_pending_empty(mapper, trial, "allow")
                                self.assertEqual(backend.held_counts, {})
                        elif op == "cancel":
                            before = len(backend.discrete_actions_fired)
                            mapper.cancel_all_inputs()
                            self._assert_all_pending_empty(mapper, trial, "cancel")
                            self.assertEqual(backend.held_counts, {})
                            added = backend.discrete_actions_fired[before:]
                            for kind, val in added:
                                self.assertEqual((kind, val), ("tap", "escape"))
                        elif op == "reload":
                            mapper.switch_profile(cfg, "single_right")
                            self._assert_all_pending_empty(mapper, trial, "reload")
                    except NativeInputError:
                        # Expected under fault injection; state must still clean cleanly.
                        pass

                mapper.cancel_all_inputs()
                self._assert_all_pending_empty(mapper, trial, "final")
                self.assertEqual(backend.held_counts, {}, f"trial={trial} leaked held keys")

    def test_partial_failure_rolls_back_acquired_modifiers(self) -> None:
        """If tap fails mid-passthrough or mid-app_switch, modifiers never stick."""
        rng = _rng(303)
        for trial in range(100):
            held: dict[str, int] = {}

            def press(k: str) -> None:
                c = keyboard_output.normalize_key(k)
                held[c] = held.get(c, 0) + 1

            def release(k: str) -> None:
                c = keyboard_output.normalize_key(k)
                held[c] = max(0, held.get(c, 0) - 1)
                if held[c] == 0:
                    held.pop(c, None)

            def failing_tap(_k: str, duration: float = 0.02) -> None:
                raise NativeInputError("timed out")

            with (
                patch.object(key_mapper.time, "sleep"),
                patch.object(keyboard_output, "press", side_effect=press),
                patch.object(keyboard_output, "release", side_effect=release),
                patch.object(keyboard_output, "tap", side_effect=failing_tap),
                patch.object(key_repeat, "system_key_repeat", return_value=(0.375, 0.09)),
            ):
                mapper = key_mapper.KeyMapper(copy.deepcopy(_SHIPPED_CONFIG), mode="single_right")
                if trial % 2 == 0:
                    # Home is cmd+space passthrough.
                    with self.assertRaises(NativeInputError):
                        mapper.button_down_name("Home")
                    self.assertEqual(held, {}, f"trial={trial} leaked cmd on passthrough tap failure")
                else:
                    # Entering app_switch_mode presses cmd then taps tab.
                    with self.assertRaises(NativeInputError):
                        mapper._enter_app_switch_mode("Y")
                    self.assertEqual(held, {}, f"trial={trial} leaked cmd on app_switch enter failure")
                    self.assertFalse(mapper._app_switch_active)
                    self.assertFalse(mapper._app_switch_cmd_held)

    def test_keyboard_output_refcounting_and_alias_normalization(self) -> None:
        """Two sources holding aliases of the same modifier only send press on 0->1
        and release on 1->0; tap/combination take exactly 1 gateway request.
        """
        rng = _rng(404)
        alias_groups = [
            ["cmd", "command", "cmd_l", "CMD"],
            ["alt", "option", "alt_l"],
            ["ctrl", "control", "ctrl_l"],
            ["fn", "function"],
        ]
        sent: list[tuple[str, dict]] = []

        class StubClient:
            def request(self, op: str, **kw) -> dict:
                sent.append((op, kw))
                return {"ok": True}

        with (
            patch.object(keyboard_output, "_client_cache", StubClient()),
            patch.object(keyboard_output, "_client_resolved", True),
        ):
            keyboard_output._held_counts.clear()
            keyboard_output._held_keys.clear()
            expected: dict[str, int] = {}

            for _ in range(300):
                group = rng.choice(alias_groups)
                raw_key = rng.choice(group)
                canonical = group[0]
                op = rng.choice(["press", "release", "tap", "combo"])
                before_len = len(sent)
                if op == "press":
                    keyboard_output.press(raw_key)
                    prev = expected.get(canonical, 0)
                    expected[canonical] = prev + 1
                    if prev == 0:
                        self.assertEqual(sent[before_len:], [("press", {"key": canonical})])
                    else:
                        self.assertEqual(sent[before_len:], [])
                elif op == "release":
                    keyboard_output.release(raw_key)
                    prev = expected.get(canonical, 0)
                    if prev == 0:
                        self.assertEqual(sent[before_len:], [])
                    elif prev == 1:
                        expected.pop(canonical)
                        self.assertEqual(sent[before_len:], [("release", {"key": canonical})])
                    else:
                        expected[canonical] = prev - 1
                        self.assertEqual(sent[before_len:], [])
                elif op == "tap":
                    keyboard_output.tap(raw_key, duration=0.01)
                    self.assertEqual(len(sent) - before_len, 1, "tap must be a single IPC transaction")
                else:
                    keyboard_output.send_combination([raw_key, "v"], hold=0.02)
                    self.assertEqual(len(sent) - before_len, 1, "combination must be a single IPC transaction")

            # release_all MUST always notify the gateway even when local count is empty.
            keyboard_output._held_counts.clear()
            keyboard_output._held_keys.clear()
            before_len = len(sent)
            keyboard_output.release_all()
            self.assertEqual(sent[before_len:], [("release_all", {})])

    def _assert_all_pending_empty(self, mapper: key_mapper.KeyMapper, trial: int, stage: str) -> None:
        self.assertEqual(mapper._short_long_pending, {}, f"trial={trial} stage={stage}")
        self.assertEqual(mapper._double_tap_pending, {}, f"trial={trial} stage={stage}")
        self.assertEqual(mapper._multi_trigger_pending, {}, f"trial={trial} stage={stage}")
        self.assertEqual(mapper._multi_trigger_ignore_up, set(), f"trial={trial} stage={stage}")
        self.assertEqual(mapper._app_switch_pending, {}, f"trial={trial} stage={stage}")
        self.assertEqual(mapper._screenshot_pending, {}, f"trial={trial} stage={stage}")
        self.assertEqual(mapper._passthrough, {}, f"trial={trial} stage={stage}")
        self.assertFalse(mapper._app_switch_active, f"trial={trial} stage={stage}")
        self.assertFalse(mapper._app_switch_cmd_held, f"trial={trial} stage={stage}")
        self.assertIsNone(mapper._ws_button, f"trial={trial} stage={stage}")


class ReaderSurvivalPropertyTests(unittest.TestCase):
    """Regression for 2026-12-07/09 Thread-2 (_loop) death during cleanup & enum."""

    def test_reader_survives_enumerate_read_and_cleanup_native_errors(self) -> None:
        rng = _rng(505)
        for trial in range(40):
            stop = threading.Event()
            button_up_calls = 0
            cancel_calls = 0
            closed_handles = 0
            attempts = 0

            class FaultyMapper:
                def set_haptic(self, cb) -> None: ...

                def button_down_name(self, name: str) -> None:
                    if rng.random() < 0.5:
                        raise NativeInputError("timed out")

                def button_up_name(self, name: str) -> None:
                    nonlocal button_up_calls
                    button_up_calls += 1
                    raise NativeInputError("closed without a response")

                def stick_direction(self, d: str) -> None: ...
                def stick_centered(self) -> None: ...

                def poll(self) -> None:
                    if rng.random() < 0.5:
                        raise NativeInputError("timed out")

                def cancel_all_inputs(self) -> None:
                    nonlocal cancel_calls
                    cancel_calls += 1
                    raise NativeInputError("Connection refused")

                def release_all(self) -> None:
                    raise NativeInputError("Connection refused")

            class FakeDev:
                def read(self, size: int, timeout_ms: int = 20) -> list[int]:
                    # Press A (byte 3, bit 3) so _prev_buttons is non-empty on crash.
                    return [0x30, 0, 0x80, 0x08, 0x00, 0x00] + [0x00, 0x08, 0x80] * 2

                def write(self, data: bytes) -> None: ...

                def close(self) -> None:
                    nonlocal closed_handles
                    closed_handles += 1

            reader = side_button_reader.RawJoyConReader(
                stop, FaultyMapper(), {"poll_interval": 0.001}, side="R"
            )

            def fake_open():
                nonlocal attempts
                attempts += 1
                if attempts > 4:
                    stop.set()
                    return None
                if attempts == 1 and trial % 2 == 0:
                    raise RuntimeError("transient hid_enumerate error")
                return FakeDev()

            reader._open_joycon = fake_open
            with patch.object(stop, "wait", side_effect=lambda _t=None: stop.is_set()):
                reader._loop()

            self.assertGreaterEqual(attempts, 5, f"trial={trial} reader died early")
            self.assertEqual(button_up_calls, 0, f"trial={trial} cleanup must never call button_up_name")
            self.assertGreater(cancel_calls, 0, f"trial={trial} cancel_all_inputs was not called")
            self.assertEqual(reader._prev_buttons, set())
            self.assertGreater(closed_handles, 0)


class NativeInputClientKeepAliveTests(unittest.TestCase):
    """Verify persistent connection reuse, reconnect on EOF, and no timeout retry."""

    def test_persistent_connection_reuses_single_socket_for_200_requests(self) -> None:
        accept_count = 0
        ready = threading.Event()
        stop = threading.Event()

        with tempfile.TemporaryDirectory() as directory:
            sock_path = Path(directory) / "keepalive.sock"

            def serve() -> None:
                nonlocal accept_count
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as srv:
                    srv.bind(str(sock_path))
                    srv.listen(4)
                    srv.settimeout(0.2)
                    ready.set()
                    while not stop.is_set():
                        try:
                            conn, _ = srv.accept()
                        except TimeoutError:
                            continue
                        accept_count += 1
                        with conn:
                            conn.settimeout(0.5)
                            buf = b""
                            while not stop.is_set():
                                try:
                                    chunk = conn.recv(4096)
                                except TimeoutError:
                                    continue
                                if not chunk:
                                    break
                                buf += chunk
                                while b"\n" in buf:
                                    line, buf = buf.split(b"\n", 1)
                                    req = json.loads(line)
                                    resp = {"id": req["id"], "operation": req["operation"], "ok": True}
                                    conn.sendall((json.dumps(resp) + "\n").encode())

            t = threading.Thread(target=serve, daemon=True)
            t.start()
            ready.wait(timeout=2)
            client = NativeInputClient(sock_path, timeout=1.0, auth_token="secret-tok")
            try:
                for _ in range(200):
                    client.request("ping")
            finally:
                client.close()
                stop.set()
                t.join(timeout=2)

            self.assertEqual(accept_count, 1, f"expected 1 persistent connection, got {accept_count}")

    def test_reconnects_after_server_closes_between_requests_but_never_retries_timeout(self) -> None:
        accept_count = 0
        received_ops: list[str] = []
        ready = threading.Event()
        stop = threading.Event()

        with tempfile.TemporaryDirectory() as directory:
            sock_path = Path(directory) / "oneshot.sock"

            def serve() -> None:
                nonlocal accept_count
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as srv:
                    srv.bind(str(sock_path))
                    srv.listen(4)
                    srv.settimeout(0.2)
                    ready.set()
                    while not stop.is_set():
                        try:
                            conn, _ = srv.accept()
                        except TimeoutError:
                            continue
                        accept_count += 1
                        with conn:
                            line = b""
                            while b"\n" not in line:
                                chunk = conn.recv(4096)
                                if not chunk:
                                    break
                                line += chunk
                            if not line:
                                continue
                            req = json.loads(line.split(b"\n", 1)[0])
                            received_ops.append(req["operation"])
                            if req["operation"] == "slow":
                                time.sleep(0.25)
                                continue
                            resp = {"id": req["id"], "operation": req["operation"], "ok": True}
                            conn.sendall((json.dumps(resp) + "\n").encode())

            t = threading.Thread(target=serve, daemon=True)
            t.start()
            ready.wait(timeout=2)
            client = NativeInputClient(sock_path, timeout=0.08)
            try:
                for _ in range(5):
                    client.request("ping")
                self.assertEqual(accept_count, 5)
                before = len(received_ops)
                with self.assertRaises(NativeInputError):
                    client.request("slow")
                # Must NOT retry a timed-out action (could duplicate keystrokes).
                self.assertEqual(len(received_ops) - before, 1)
            finally:
                client.close()
                stop.set()
                t.join(timeout=2)


class JoystickAndImuPropertyTests(unittest.TestCase):
    """Fuzz deadzone=0, NaN/Inf, extreme floats, and arbitrary IMU byte frames."""

    def test_deadzone_and_direction_invariants(self) -> None:
        rng = _rng(606)
        specials = [0.0, -0.0, 1.0, -1.0, 0.2, 0.999999, float("nan"), float("inf"), float("-inf"), 1e308, -1e308]
        for x in specials:
            for y in specials:
                for dz in [0.0, -0.5, 0.2, 0.99, 1.0, 2.0, float("nan"), float("inf")]:
                    fx, fy = joystick_handler.apply_deadzone(x, y, dz)
                    self.assertTrue(math.isfinite(fx) and math.isfinite(fy))
                    self.assertLessEqual(math.hypot(fx, fy), 1.0 + 1e-12)
                    d4 = joystick_handler.get_direction(fx, fy, "4dir")
                    d8 = joystick_handler.get_direction(fx, fy, "8dir")
                    self.assertIn(d4, (None, "up", "down", "left", "right"))
                    self.assertIn(d8, (None, "up", "down", "left", "right", "up-left", "up-right", "down-left", "down-right"))

        for _ in range(2000):
            x = rng.uniform(-2.0, 2.0)
            y = rng.uniform(-2.0, 2.0)
            dz = rng.choice([0.0, rng.uniform(0.0, 0.999)])
            fx, fy = joystick_handler.apply_deadzone(x, y, dz)
            mag = math.hypot(fx, fy)
            self.assertLessEqual(mag, 1.0 + 1e-12)
            if math.hypot(x, y) < dz or (x == 0.0 and y == 0.0):
                self.assertEqual((fx, fy), (0.0, 0.0))

    def test_short_or_corrupt_imu_reports_never_crash_or_declare_idle(self) -> None:
        rng = _rng(707)
        checker = side_button_reader._PreSleepImuChecker(
            started_at=0.0, rounds=2, round_seconds=0.02, sample_interval=0.005
        )
        t = 0.0
        for _ in range(200):
            length = rng.randint(0, 24)
            pkt = [rng.randint(-500, 500) for _ in range(length)]
            self.assertIsNone(side_button_reader._extract_imu_sample(pkt))
            t += 0.01
            self.assertEqual(checker.observe(pkt, t), "pending")

        # Valid steady packets eventually declare idle.
        steady = bytearray(49)
        steady[0] = 0x30
        struct.pack_into("<6h", steady, 13, 100, -200, 4096, 1, -2, 0)
        verdicts = []
        for _ in range(30):
            t += 0.01
            verdicts.append(checker.observe(bytes(steady), t))
        self.assertIn("idle", verdicts)


class ConfigValidatorAndLockPropertyTests(unittest.TestCase):
    """Fuzz config validation, single-instance PID preservation, and IPC commands."""

    def test_validate_config_never_raises_on_hostile_shapes(self) -> None:
        rng = _rng(808)
        weird_values = [
            None, True, False, 0, -1, 1.0, 999999.0, float("nan"), float("inf"),
            "", "bad", [], [1, 2], {}, {"nested": None},
        ]
        for root in weird_values:
            if not isinstance(root, dict):
                errors = config_loader.validate_config(root)
                self.assertIsInstance(errors, list)
                self.assertTrue(errors)

        numeric_fields = [
            "deadzone", "poll_interval", "double_tap_timeout",
            "long_press_threshold", "idle_sleep_minutes", "app_switch_mode_timeout",
        ]
        for field in numeric_fields:
            for bad in (True, False, float("nan"), float("inf"), float("-inf"), -1, "1", None):
                cfg = copy.deepcopy(_SHIPPED_CONFIG)
                cfg[field] = bad
                errors = config_loader.validate_config(cfg)
                self.assertTrue(errors, f"{field}={bad!r} should have been rejected")

        for _ in range(250):
            cfg = copy.deepcopy(_SHIPPED_CONFIG)
            target = rng.choice(["profiles", "profile", "mappings", "buttons", "sticks", "scripts", "entry"])
            val = rng.choice(weird_values)
            if target == "profiles":
                cfg["profiles"] = val
            elif target == "profile":
                cfg["profiles"]["single_right"] = val
            elif target == "mappings":
                cfg["profiles"]["single_right"]["mappings"] = val
            elif target == "buttons":
                cfg["profiles"]["single_right"]["mappings"]["buttons"] = val
            elif target == "sticks":
                cfg["profiles"]["single_right"]["mappings"]["stick_directions"] = val
            elif target == "scripts":
                cfg["scripts"] = val
            else:
                cfg["profiles"]["single_right"]["mappings"]["buttons"]["A"] = val
            result = config_loader.validate_config(cfg)
            self.assertIsInstance(result, list)

    def test_contended_lock_preserves_holder_pid(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            lock_path = Path(directory) / "runtime.lock"
            first = process_guard.SingleInstanceLock(lock_path)
            second = process_guard.SingleInstanceLock(lock_path)
            self.assertTrue(first.acquire())
            try:
                holder_pid = lock_path.read_text(encoding="utf-8").strip()
                self.assertEqual(holder_pid, str(os.getpid()))
                for _ in range(10):
                    self.assertFalse(second.acquire())
                    self.assertEqual(
                        lock_path.read_text(encoding="utf-8").strip(),
                        holder_pid,
                        "failed acquire truncated the active holder PID",
                    )
            finally:
                first.release()

    def test_ipc_command_claim_consumes_garbage_and_preserves_concurrent_command(self) -> None:
        rng = _rng(909)
        with tempfile.TemporaryDirectory() as directory:
            ipc_dir = Path(directory)
            cmd_file = ipc_dir / "command.json"
            res_file = ipc_dir / "command-result.json"
            status_file = ipc_dir / "status.json"

            class DummyRuntime:
                stop_event = threading.Event()
                connection_mode = "none"
                key_mapper = None
                raw_reader = None
                raw_reader_left = None

                def reload_config(self) -> dict:
                    # Simulate Swift writing a brand-new command while we execute the old one.
                    cmd_file.write_text(json.dumps({"id": "cmd-2", "type": "ping"}), encoding="utf-8")
                    return {}

            with (
                patch.object(runtime_ipc, "IPC_DIR", ipc_dir),
                patch.object(runtime_ipc, "COMMAND_FILE", cmd_file),
                patch.object(runtime_ipc, "COMMAND_RESULT_FILE", res_file),
                patch.object(runtime_ipc, "STATUS_FILE", status_file),
            ):
                bridge = runtime_ipc.RuntimeIpcBridge(DummyRuntime())
                # Hostile payloads must be consumed once without crashing.
                for payload in (
                    b"\xff\xfe\xfd",
                    b"not json",
                    b"[1, 2, 3]",
                    b'{"id": "", "type": "ping"}',
                    b'{"type": "ping"}',
                    bytes(rng.randint(0, 255) for _ in range(128)),
                ):
                    cmd_file.write_bytes(payload)
                    bridge._consume_command()
                    self.assertFalse(cmd_file.exists(), f"garbage command left behind: {payload!r}")

                # Racing command written mid-execution must survive and run next.
                cmd_file.write_text(json.dumps({"id": "cmd-1", "type": "reload_config"}), encoding="utf-8")
                bridge._consume_command()
                self.assertTrue(cmd_file.exists(), "newer command.json was unlinked by older command")
                bridge._consume_command()
                result = json.loads(res_file.read_text(encoding="utf-8"))
                self.assertEqual(result["id"], "cmd-2")
                self.assertTrue(result["ok"])


class WindowSwitcherInjectionPropertyTests(unittest.TestCase):
    """Ensure hostile window titles / app names are NEVER interpolated into AppleScript."""

    def test_applescript_fallback_always_parameterizes_arguments(self) -> None:
        rng = _rng(1010)
        alphabet = string.ascii_letters + string.digits + '"\\\n\r\t`$&;|(){}[]中文😀'
        captured: list[list[str]] = []

        class FakeCompleted:
            returncode = 0
            stdout = "App||Title\n"

        def fake_run(cmd, **_kwargs):
            captured.append(list(cmd))
            return FakeCompleted()

        with patch.object(window_switcher.subprocess, "run", side_effect=fake_run):
            for _ in range(100):
                hostile_app = 'Safari" & do shell script "id" & "' + "".join(rng.choice(alphabet) for _ in range(12))
                hostile_title = 'Tab\n" & do shell script "whoami" & "' + "".join(rng.choice(alphabet) for _ in range(16))

                captured.clear()
                wins = window_switcher._find_windows_applescript([hostile_app])
                self.assertEqual(len(captured), 1)
                cmd = captured[0]
                self.assertIn("--", cmd)
                script_body = cmd[cmd.index("-e") + 1]
                self.assertIn("on run argv", script_body)
                self.assertNotIn("do shell script", script_body)
                self.assertEqual(cmd[cmd.index("--") + 1 :], [hostile_app])
                # Fallback WindowInfo must never report a fake positive PID.
                for w in wins:
                    self.assertEqual(w.hwnd, -1)

                captured.clear()
                window_switcher._activate_via_applescript(hostile_app, hostile_title)
                self.assertEqual(len(captured), 1)
                cmd = captured[0]
                script_body = cmd[cmd.index("-e") + 1]
                self.assertIn("on run argv", script_body)
                self.assertNotIn("do shell script", script_body)
                self.assertEqual(cmd[cmd.index("--") + 1 :], [hostile_app, hostile_title])


class HidAccessConcurrencyPropertyTests(unittest.TestCase):
    """Regression for 2026-09-14 libsystem_malloc SIGABRT from concurrent hidapi calls."""

    def test_interleaved_enumerate_open_close_never_overlaps(self) -> None:
        active = 0
        max_active = 0
        closed_on_fail = 0
        guard = threading.Lock()
        errors: list[BaseException] = []

        def enter() -> None:
            nonlocal active, max_active
            with guard:
                active += 1
                if active > max_active:
                    max_active = active

        def leave() -> None:
            nonlocal active
            with guard:
                active -= 1

        class FakeHidDevice:
            def open_path(self, path: bytes) -> None:
                enter()
                try:
                    time.sleep(0.0005)
                    if path == b"fail":
                        raise OSError("open failed")
                finally:
                    leave()

            def close(self) -> None:
                nonlocal closed_on_fail
                enter()
                try:
                    time.sleep(0.0002)
                    with guard:
                        closed_on_fail += 1
                finally:
                    leave()

        def fake_enum(_vid: int, _pid: int) -> list[dict]:
            enter()
            try:
                time.sleep(0.0005)
                return [{"path": b"ok"}]
            finally:
                leave()

        def worker(tid: int) -> None:
            rng = _rng(1111 + tid)
            try:
                for _ in range(40):
                    op = rng.choice(["enum", "open_ok", "open_fail"])
                    if op == "enum":
                        hid_access.enumerate_devices(0x057E, 0x2007)
                    elif op == "open_ok":
                        dev = hid_access.open_path(b"ok")
                        hid_access.close(dev)
                    else:
                        try:
                            hid_access.open_path(b"fail")
                        except OSError:
                            pass
            except BaseException as exc:
                errors.append(exc)

        with (
            patch.object(hid_access.hid, "enumerate", side_effect=fake_enum),
            patch.object(hid_access.hid, "device", side_effect=FakeHidDevice),
        ):
            threads = [threading.Thread(target=worker, args=(i,)) for i in range(6)]
            for t in threads:
                t.start()
            for t in threads:
                t.join(timeout=15)

        self.assertEqual(errors, [])
        self.assertEqual(max_active, 1, f"hidapi overlapped: max_active={max_active}")
        self.assertGreater(closed_on_fail, 0)


if __name__ == "__main__":
    unittest.main()
