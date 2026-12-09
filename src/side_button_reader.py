"""Raw HID readers for Joy-Con input.

pygame/SDL is unreliable for Joy-Con SL/SR on macOS. Holding a raw HID handle
can also make SDL re-enumerate the controller without axes, so macOS uses the
full raw reader below for all buttons and stick input.
"""

from __future__ import annotations

import logging
import struct
import threading
import time

from . import hid_access
from .battery_reader import battery_label
from .constants import POLL_INTERVAL, SNAPBACK_FRAMES
from .joystick_handler import apply_deadzone, get_direction

logger = logging.getLogger(__name__)

_VID = 0x057E
_PID_R = 0x2007
_PID_L = 0x2006

_STANDARD_INPUT_REPORT = 0x30

# Subcommand 0x06 sets the Joy-Con's HCI state; 0x00 tells it to disconnect
# and power down. Reading input requires standard report mode 0x30, which
# streams ~60 reports/sec and keeps the radio busy, so a connected Joy-Con
# never idles out on its own -- the only way it sleeps is if we ask it to.
_SUBCMD_SET_REPORT_MODE = 0x03
_SUBCMD_SET_HCI_STATE = 0x06
_HCI_STATE_SLEEP = 0x00

# Subcommand 0x40 switches the 6-axis IMU on (0x01) or off (0x00). The standard
# 0x30 report already reserves bytes 13..48 for three IMU frames, so turning it
# on only during the pre-sleep confirmation window costs zero extra radio traffic
# during normal use and verifies across multiple consecutive rounds whether the
# controller is still held in hand before putting it to sleep.
_SUBCMD_ENABLE_IMU = 0x40

# Vibration has to be switched on before any rumble packet does anything.
_SUBCMD_ENABLE_VIBRATION = 0x48

# Output report 0x10 carries rumble and nothing else.
_REPORT_RUMBLE_ONLY = 0x10

# A short, low buzz. Bytes are (high freq, high amp, low freq, low amp) per
# side; this raises amplitude over the neutral pattern without going loud
# enough to be startling in a quiet room.
_BUZZ = bytes([0x00, 0x01, 0x40, 0x60, 0x00, 0x01, 0x40, 0x60])
_SHORT_BUZZ_SECONDS = 0.05
_LONG_BUZZ_SECONDS = 0.28
_SLEEP_BUZZ_SETTLE_SECONDS = 0.12

# Pre-sleep multi-round IMU confirmation window. IMU stays off during normal
# use; in the final lead window before idle_sleep expires, we enable IMU and
# require `_IMU_CHECK_ROUNDS` consecutive quiet rounds before sleeping. Any
# round with sustained hand micro-motion cancels sleep and turns IMU back off.
_IMU_PRE_SLEEP_LEAD_SECONDS = 15.0
_IMU_CHECK_ROUNDS = 3
_IMU_SAMPLE_INTERVAL = 0.25
# LSM6DS3 raw LSB scales: gyro ~16.4 LSB/(deg/s), accel ~4096 LSB/g.
# Thresholds are chosen above flat-desk thermal noise (~3-12 LSB gyro, ~15-40 LSB
# accel) while catching natural hand micro-tremor and posture shifts.
_IMU_GYRO_DELTA_THRESHOLD = 45
_IMU_ACCEL_DELTA_THRESHOLD = 140
_IMU_HITS_PER_ROUND = 2


# How long to leave the device alone after asking it to sleep, so the retry
# loop does not immediately reopen and wake the controller it just put down.
_POST_SLEEP_GRACE = 20.0
_INPUT_REPORT_TIMEOUT = 4.0
# How long a stream that *was* healthy may go silent before we treat the
# handle as dead and reopen (a live Joy-Con streams ~60 reports/sec).
_STALE_REPORT_TIMEOUT = 3.0
_NEUTRAL_RUMBLE = bytes([0x00, 0x01, 0x40, 0x40, 0x00, 0x01, 0x40, 0x40])

# Standard report 0x30 button bytes (Nintendo's documented layout, mirrored
# across byte 3 for the right controller and byte 5 for the left one; byte 4
# is shared/system buttons regardless of which side is connected):
#   byte 3 (right): Y X B A SR SL R ZR
#   byte 4 (shared): Minus Plus RStick LStick Home Capture - ChargingGrip
#   byte 5 (left):   Down Up Right Left SR SL L ZL
_RIGHT_BUTTON_BITS: dict[str, tuple[int, int]] = {
    "Y": (3, 1 << 0),
    "X": (3, 1 << 1),
    "B": (3, 1 << 2),
    "A": (3, 1 << 3),
    "SR": (3, 1 << 4),
    "SL": (3, 1 << 5),
    "R": (3, 1 << 6),
    "ZR": (3, 1 << 7),
    "Plus": (4, 1 << 1),
    "RStick": (4, 1 << 2),
    "Home": (4, 1 << 4),
}

# Left Joy-Con's own d-pad reuses the right controller's A/B/X/Y names so a
# single mapping schema (and the native MappingEditor UI) works for both
# sides -- positionally aligned with the right controller's diamond layout
# (Up=X/top, Right=A/right, Down=B/bottom, Left=Y/left), per product
# decision: keep left-hand mappings a mirror of the right-hand defaults.
_LEFT_BUTTON_BITS: dict[str, tuple[int, int]] = {
    "B": (5, 1 << 0),   # Down  -> B (bottom), matching right's B
    "X": (5, 1 << 1),   # Up    -> X (top), matching right's X
    "A": (5, 1 << 2),   # Right -> A (right), matching right's A
    "Y": (5, 1 << 3),   # Left  -> Y (left), matching right's Y
    "SR": (5, 1 << 4),
    "SL": (5, 1 << 5),
    "L": (5, 1 << 6),
    "ZL": (5, 1 << 7),
    "Minus": (4, 1 << 0),
    "LStick": (4, 1 << 3),
    "Capture": (4, 1 << 5),
}


class RawJoyConReader:
    """Read a single Joy-Con's inputs directly from standard 0x30 HID reports.

    `side` selects which physical controller to open and how to interpret
    its button/stick bytes -- "R" (default, right Joy-Con) or "L" (left).
    The read loop, dedup/press-release tracking, and key_mapper dispatch are
    identical either way; only the device PID, the button bit table, and
    which half of the report holds the analog stick differ. Each side gets
    its own KeyMapper instance (see runtime.py) reading its own profile, so
    there's no shared button-name namespace to disambiguate here.
    """

    def __init__(
        self,
        stop_event: threading.Event,
        key_mapper,
        config: dict,
        on_input=None,
        side: str = "R",
    ) -> None:
        if side not in ("L", "R"):
            raise ValueError(f"side must be 'L' or 'R', got {side!r}")
        self._side = side
        self._pid = _PID_L if side == "L" else _PID_R
        self._button_bits = _LEFT_BUTTON_BITS if side == "L" else _RIGHT_BUTTON_BITS
        # Standard report 0x30 packs the left stick into bytes 6-8 and the
        # right stick into bytes 9-11, regardless of which single Joy-Con is
        # being read -- each side only ever populates its own half.
        self._stick_byte_offset = 6 if side == "L" else 9
        self._stop_event = stop_event
        self._key_mapper = key_mapper
        self._config = config
        self._on_input = on_input
        self._thread: threading.Thread | None = None
        self._prev_buttons: set[str] = set()
        self._prev_direction: str | None = None
        self._center_count = 0
        self._baseline: tuple[float, float] | None = None
        self._command_counter = 0
        self._connected = threading.Event()
        self._asleep = threading.Event()
        self._buzz_pending = threading.Event()
        self._buzz_long = False
        self._buzz_stop_at: float | None = None
        key_mapper.set_haptic(self.buzz)
        self._battery_lock = threading.Lock()
        self._battery_state: tuple[str, int] = ("unknown", -1)

    @property
    def side(self) -> str:
        return self._side

    @property
    def connected(self) -> bool:
        return self._connected.is_set()

    @property
    def asleep(self) -> bool:
        """True when this side was put to sleep for being idle.

        Distinct from simply disconnected: the controller is fine and will
        come back on the next button press, so the UI should say so rather
        than report it as missing.
        """
        return self._asleep.is_set()

    @property
    def battery_state(self) -> tuple[str, int]:
        with self._battery_lock:
            return self._battery_state

    def start(self) -> None:
        self._thread = threading.Thread(
            target=self._loop,
            name=f"JoyHarnessHidReader-{self._side}",
            daemon=True,
        )
        self._thread.start()

    def join(self, timeout: float = 2.0) -> None:
        if self._thread and self._thread.is_alive():
            self._thread.join(timeout=timeout)

    def _open_joycon(self):
        devices = hid_access.enumerate_devices(_VID, self._pid)
        if not devices:
            return None

        try:
            dev = hid_access.open_path(devices[0]["path"])
        except OSError as e:
            logger.debug("Raw Joy-Con HID open failed: %s", e)
            return None

        try:
            self._request_standard_input_report(dev)
            self._write_subcommand(dev, _SUBCMD_ENABLE_VIBRATION, bytes([0x01]))
            return dev
        except OSError as e:
            logger.debug("Raw Joy-Con HID setup failed: %s", e)
            hid_access.close(dev)
            return None

    def _write_subcommand(self, dev, subcommand: int, payload: bytes = b"") -> bool:
        try:
            report = bytes([0x01, self._command_counter & 0x0F]) + _NEUTRAL_RUMBLE \
                + bytes([subcommand]) + payload
            # Joy-Con output reports are a fixed 49 bytes. A short write is
            # accepted by hidapi but may be ignored by the controller.
            report = report.ljust(49, b"\x00")
            self._command_counter = (self._command_counter + 1) & 0x0F
            dev.write(report)
            logger.info("Joy-Con (%s) subcommand 0x%02X sent (%d bytes)",
                        self._side, subcommand, len(report))
            return True
        except OSError as e:
            logger.debug("Raw Joy-Con (%s) subcommand 0x%02X failed: %s", self._side, subcommand, e)
            return False

    def buzz(self, long: bool = False) -> None:
        """Ask for a pulse the next time the read loop comes round.

        Queued rather than sent here because the HID handle belongs to the
        reader thread; KeyMapper runs on it but must not write to the device
        behind the loop's back.

        `long` is the "this is the one that connected" pulse from the
        walkthrough. The long-press tick is deliberately tiny -- you feel it
        through a finger already on the button -- and at that length a
        controller lying in an open hand is easy to miss.
        """
        self._buzz_long = long
        self._buzz_pending.set()

    def _start_buzz_nonblocking(self, dev, *, long: bool | None = None) -> None:
        """Start rumble without blocking the HID read loop."""
        use_long = self._buzz_long if long is None else long
        duration = _LONG_BUZZ_SECONDS if use_long else _SHORT_BUZZ_SECONDS
        try:
            counter = self._command_counter & 0x0F
            self._command_counter = (self._command_counter + 1) & 0x0F
            dev.write(bytes([_REPORT_RUMBLE_ONLY, counter]) + _BUZZ)
            self._buzz_stop_at = time.monotonic() + duration
        except OSError as e:
            self._buzz_stop_at = None
            logger.debug("Raw Joy-Con (%s) rumble start failed: %s", self._side, e)

    def _stop_buzz_if_due(self, dev, now: float, *, force: bool = False) -> None:
        if self._buzz_stop_at is None:
            return
        if not force and now < self._buzz_stop_at:
            return
        self._buzz_stop_at = None
        try:
            counter = self._command_counter & 0x0F
            self._command_counter = (self._command_counter + 1) & 0x0F
            dev.write(bytes([_REPORT_RUMBLE_ONLY, counter]) + _NEUTRAL_RUMBLE)
        except OSError as e:
            logger.debug("Raw Joy-Con (%s) rumble stop failed: %s", self._side, e)

    def _emit_buzz(self, dev, *, long: bool | None = None) -> None:
        """Blocking pulse used immediately before putting the controller to sleep."""
        use_long = self._buzz_long if long is None else long
        duration = _LONG_BUZZ_SECONDS if use_long else _SHORT_BUZZ_SECONDS
        self._buzz_stop_at = None
        try:
            counter = self._command_counter & 0x0F
            self._command_counter = (self._command_counter + 1) & 0x0F
            dev.write(bytes([_REPORT_RUMBLE_ONLY, counter]) + _BUZZ)
            time.sleep(duration)
            counter = self._command_counter & 0x0F
            self._command_counter = (self._command_counter + 1) & 0x0F
            dev.write(bytes([_REPORT_RUMBLE_ONLY, counter]) + _NEUTRAL_RUMBLE)
        except OSError as e:
            logger.debug("Raw Joy-Con (%s) rumble failed: %s", self._side, e)

    def _set_imu_enabled(self, dev, enabled: bool) -> bool:
        return self._write_subcommand(dev, _SUBCMD_ENABLE_IMU, bytes([0x01 if enabled else 0x00]))

    def _request_sleep(self, dev) -> bool:
        return self._write_subcommand(dev, _SUBCMD_SET_HCI_STATE, bytes([_HCI_STATE_SLEEP]))

    def _request_standard_input_report(self, dev) -> None:
        """Ask Joy-Con to stream standard 0x30 input reports after reconnect."""
        if not self._write_subcommand(dev, _SUBCMD_SET_REPORT_MODE, bytes([_STANDARD_INPUT_REPORT])):
            logger.debug("Joy-Con report-mode request failed")

    def _loop(self) -> None:
        while not self._stop_event.is_set():
            self._connected.clear()
            dev = None
            try:
                dev = self._open_joycon()
                if dev is None:
                    if not self._asleep.is_set():
                        logger.info("Raw Joy-Con (%s) reader waiting for device", self._side)
                    self._stop_event.wait(2.0)
                    continue

                if self._asleep.is_set():
                    # It came back, so a button was pressed on it.
                    logger.info("Raw Joy-Con (%s) woke up", self._side)
                    self._asleep.clear()

                logger.info("Raw Joy-Con (%s) reader started", self._side)
                self._read_device(dev)
            except Exception:
                # Anything unexpected -- HID enumeration glitch, malformed
                # mapping, native gateway timeout/disconnect -- must stay inside
                # the reader recovery loop rather than killing the daemon thread.
                logger.exception("Raw Joy-Con (%s) reader failed; reopening", self._side)
                if dev is None:
                    self._stop_event.wait(1.0)
            finally:
                self._connected.clear()
                self._buzz_stop_at = None
                with self._battery_lock:
                    self._battery_state = ("asleep" if self._asleep.is_set() else "disconnected", -1)
                if dev is not None:
                    hid_access.close(dev)
                try:
                    self._release_all_inputs()
                except Exception:
                    logger.exception("Raw Joy-Con (%s) cleanup failed; continuing", self._side)
                self._baseline = None
                if self._asleep.is_set():
                    # Leave it alone for a moment: reopening right now would
                    # wake the controller we just put down.
                    self._stop_event.wait(_POST_SLEEP_GRACE)

    def _read_device(self, dev) -> None:
        last_report_at = time.monotonic()
        last_activity_at = last_report_at
        saw_standard_report = False
        imu_checker: _PreSleepImuChecker | None = None

        while not self._stop_event.is_set():
            # Read fresh so live config reloads take effect without reconnecting.
            poll_interval = max(float(self._config.get("poll_interval", POLL_INTERVAL) or POLL_INTERVAL), 0.001)
            deadzone = float(self._config.get("deadzone", 0.2) if self._config.get("deadzone") is not None else 0.2)
            stick_mode = str(self._config.get("stick_mode", "4dir") or "4dir")
            read_timeout_ms = max(5, min(20, int(poll_interval * 1000)))

            read_started = time.monotonic()
            try:
                data = dev.read(64, timeout_ms=read_timeout_ms)
            except OSError as e:
                logger.info("Raw Joy-Con (%s) read failed (%s); reopening", self._side, e)
                return

            now = time.monotonic()
            if data and len(data) >= 12 and data[0] == 0x30:
                if not saw_standard_report:
                    logger.info("Raw Joy-Con (%s) standard input reports active", self._side)
                    saw_standard_report = True
                    self._connected.set()
                last_report_at = now
                changed = self._handle_buttons(data) | self._handle_stick(data, deadzone, stick_mode)
                # Keep idle clock fresh while user actively holds a button or stick.
                if changed or self._prev_buttons or self._prev_direction is not None:
                    last_activity_at = last_report_at
                    if imu_checker is not None:
                        self._set_imu_enabled(dev, False)
                        imu_checker = None
                self._handle_battery(data)

                idle_sleep = max(float(self._config.get("idle_sleep_minutes", 0) or 0), 0.0) * 60.0
                imu_enabled = bool(self._config.get("idle_sleep_imu_enabled", True))
                buzz_enabled = bool(self._config.get("idle_sleep_buzz_enabled", True))

                if not idle_sleep or not imu_enabled:
                    if imu_checker is not None:
                        self._set_imu_enabled(dev, False)
                        imu_checker = None

                # Idle is measured from the last real input, not the last
                # report: in 0x30 mode reports never stop arriving.
                should_sleep = False
                if idle_sleep:
                    idle_elapsed = last_report_at - last_activity_at
                    if imu_enabled:
                        lead = min(_IMU_PRE_SLEEP_LEAD_SECONDS, idle_sleep * 0.4)
                        if imu_checker is None and idle_elapsed >= max(0.0, idle_sleep - lead):
                            round_seconds = max(0.03, (lead * 0.8) / _IMU_CHECK_ROUNDS)
                            sample_interval = min(_IMU_SAMPLE_INTERVAL, round_seconds / 4.0)
                            if self._set_imu_enabled(dev, True):
                                imu_checker = _PreSleepImuChecker(
                                    started_at=last_report_at,
                                    rounds=_IMU_CHECK_ROUNDS,
                                    round_seconds=round_seconds,
                                    sample_interval=sample_interval,
                                )
                                logger.info(
                                    "Raw Joy-Con (%s) starting %d-round pre-sleep IMU check (%.2fs/round)",
                                    self._side,
                                    _IMU_CHECK_ROUNDS,
                                    round_seconds,
                                )
                            elif idle_elapsed > idle_sleep:
                                should_sleep = True

                        if imu_checker is not None:
                            verdict = imu_checker.observe(data, last_report_at)
                            if verdict == "active":
                                self._set_imu_enabled(dev, False)
                                imu_checker = None
                                last_activity_at = last_report_at
                                logger.info(
                                    "Raw Joy-Con (%s) motion detected during pre-sleep check; staying awake",
                                    self._side,
                                )
                            elif verdict == "idle":
                                self._set_imu_enabled(dev, False)
                                imu_checker = None
                                should_sleep = True
                    elif idle_elapsed > idle_sleep:
                        should_sleep = True

                if should_sleep:
                    self._stop_buzz_if_due(dev, now, force=True)
                    logger.info(
                        "Raw Joy-Con (%s) idle for %s; asking it to sleep",
                        self._side,
                        f"{idle_sleep / 60.0:.0f} min" if idle_sleep >= 60 else f"{idle_sleep:.0f}s",
                    )
                    if buzz_enabled:
                        self._emit_buzz(dev, long=True)
                        time.sleep(_SLEEP_BUZZ_SETTLE_SECONDS)
                    if self._request_sleep(dev):
                        self._asleep.set()
                    return
            else:
                timeout = _STALE_REPORT_TIMEOUT if saw_standard_report else _INPUT_REPORT_TIMEOUT
                if now - last_report_at > timeout:
                    logger.info(
                        "Raw Joy-Con (%s) sent no input reports for %.0fs; closing and reopening",
                        self._side,
                        timeout,
                    )
                    return

            if self._buzz_pending.is_set():
                self._buzz_pending.clear()
                self._start_buzz_nonblocking(dev)
            self._stop_buzz_if_due(dev, now)

            self._key_mapper.poll()
            # Real hidapi.read(timeout_ms=...) already blocks waiting for the
            # 60Hz report; sleeping unconditionally after every report added up
            # to 10ms of extra latency and risked backlog queuing. Only sleep
            # briefly when a non-blocking/mock read returned empty immediately.
            if not data and (time.monotonic() - read_started) < 0.001:
                time.sleep(poll_interval)

    def _handle_battery(self, data: list[int]) -> None:
        power_nibble = (data[2] >> 4) & 0x0F
        state = battery_label(power_nibble)
        with self._battery_lock:
            self._battery_state = state

    def _handle_buttons(self, data: list[int]) -> bool:
        """Dispatch button changes; returns True if anything actually changed."""
        current = _extract_buttons(data, self._button_bits)
        pressed = current - self._prev_buttons
        released = self._prev_buttons - current
        # Commit tracked button state BEFORE invoking callbacks so an exception
        # mid-dispatch never leaves an already-released button stuck in
        # `_prev_buttons` for cleanup to re-process.
        self._prev_buttons = current

        for name in sorted(pressed):
            logger.debug("raw button DOWN: %s", name)
            self._emit_input(name, "down")
            self._key_mapper.button_down_name(name)

        for name in sorted(released):
            logger.debug("raw button UP: %s", name)
            self._emit_input(name, "up")
            self._key_mapper.button_up_name(name)

        return bool(pressed or released)

    def _emit_input(self, button: str, phase: str) -> None:
        if self._on_input is not None:
            try:
                self._on_input(button, phase)
            except Exception:
                logger.debug("Input event observer failed", exc_info=True)

    def _handle_stick(self, data: list[int], deadzone: float, stick_mode: str) -> bool:
        """Dispatch stick movement; returns True if the direction changed."""
        x, y = _extract_stick(data, self._stick_byte_offset)
        if self._baseline is None:
            self._baseline = (x, y)
            logger.info("Raw stick baseline: x=%.1f, y=%.1f", x, y)
            return False

        base_x, base_y = self._baseline
        raw_x = (x - base_x) / 2048.0
        raw_y = -(y - base_y) / 2048.0
        filt_x, filt_y = apply_deadzone(raw_x, raw_y, deadzone)
        direction = get_direction(filt_x, filt_y, stick_mode)

        if direction is not None:
            self._center_count = 0
        if direction != self._prev_direction:
            if direction is None:
                self._center_count += 1
                if self._center_count >= SNAPBACK_FRAMES:
                    self._prev_direction = None
                    self._key_mapper.stick_centered()
                    return True
            else:
                self._prev_direction = direction
                self._key_mapper.stick_direction(direction)
                return True
        return False

    def _release_all_inputs(self) -> None:
        # Cancel pending gestures and release held keys WITHOUT invoking
        # `button_up_name()`, which would falsely trigger short-press discrete
        # actions (e.g. Enter after a failed long-press Shift+Enter) during
        # disconnect or gateway timeout recovery.
        previous = sorted(self._prev_buttons)
        self._prev_buttons.clear()
        self._prev_direction = None
        self._center_count = 0
        for name in previous:
            self._emit_input(name, "up")
        try:
            cancel = getattr(self._key_mapper, "cancel_all_inputs", None)
            if callable(cancel):
                cancel()
            else:
                self._key_mapper.release_all()
        except Exception:
            logger.exception("Raw Joy-Con (%s) failed releasing inputs during cleanup", self._side)


def _extract_buttons(data: list[int], button_bits: dict[str, tuple[int, int]]) -> set[str]:
    result: set[str] = set()
    for name, (byte_idx, mask) in button_bits.items():
        if len(data) > byte_idx and data[byte_idx] & mask:
            result.add(name)
    return result


def _extract_stick(data: list[int], byte_offset: int) -> tuple[int, int]:
    """Unpack a 12-bit-per-axis analog stick starting at `byte_offset`
    (6 for the left stick, 9 for the right one) in a standard 0x30 report."""
    lo, mid, hi = data[byte_offset], data[byte_offset + 1], data[byte_offset + 2]
    x = lo | ((mid & 0x0F) << 8)
    y = (mid >> 4) | (hi << 4)
    return x, y


def _extract_imu_sample(data: list[int] | bytes) -> tuple[int, int, int, int, int, int] | None:
    """Unpack the first 6-axis IMU frame (ax, ay, az, gx, gy, gz) from a 49-byte 0x30 report."""
    if len(data) < 25:
        return None
    try:
        raw = data if isinstance(data, (bytes, bytearray)) else bytes(int(b) & 0xFF for b in data[:25])
    except (TypeError, ValueError):
        return None
    return struct.unpack_from("<6h", raw, 13)


class _PreSleepImuChecker:
    """Multi-round pre-sleep motion check using 6-axis IMU deltas.

    Runs `_rounds` consecutive check windows just before idle sleep. Each round
    requires at least `_hits_per_round` above-threshold samples to declare the
    controller held in hand (preventing a single stray desk bump from blocking
    sleep), and all `_rounds` must complete without motion before confirming
    the controller is resting still on a desk.
    """

    def __init__(
        self,
        started_at: float,
        rounds: int = _IMU_CHECK_ROUNDS,
        round_seconds: float = 4.0,
        sample_interval: float = _IMU_SAMPLE_INTERVAL,
        gyro_threshold: int = _IMU_GYRO_DELTA_THRESHOLD,
        accel_threshold: int = _IMU_ACCEL_DELTA_THRESHOLD,
        hits_per_round: int = _IMU_HITS_PER_ROUND,
    ) -> None:
        self._rounds = max(1, rounds)
        self._round_seconds = max(0.01, round_seconds)
        self._sample_interval = max(0.005, sample_interval)
        self._gyro_threshold = gyro_threshold
        self._accel_threshold = accel_threshold
        self._hits_per_round = max(1, hits_per_round)
        self._round_started_at = started_at
        self._last_sample_at = 0.0
        self._prev_sample: tuple[int, int, int, int, int, int] | None = None
        self._hits_in_round = 0
        self._samples_in_round = 0
        self._quiet_rounds = 0

    def observe(self, data: list[int] | bytes, now: float) -> str:
        """Feed a 0x30 report; returns 'pending', 'active', or 'idle'."""
        if self._last_sample_at == 0.0 or (now - self._last_sample_at) >= self._sample_interval:
            self._last_sample_at = now
            sample = _extract_imu_sample(data)
            if sample is not None:
                self._samples_in_round += 1
                if self._prev_sample is not None and self._is_motion(self._prev_sample, sample):
                    self._hits_in_round += 1
                    if self._hits_in_round >= self._hits_per_round:
                        return "active"
                self._prev_sample = sample

        if now - self._round_started_at >= self._round_seconds:
            if self._samples_in_round > 0:
                self._quiet_rounds += 1
                if self._quiet_rounds >= self._rounds:
                    return "idle"
            self._round_started_at = now
            self._hits_in_round = 0
            self._samples_in_round = 0

        return "pending"

    def _is_motion(
        self,
        prev: tuple[int, int, int, int, int, int],
        curr: tuple[int, int, int, int, int, int],
    ) -> bool:
        accel_delta = max(abs(curr[0] - prev[0]), abs(curr[1] - prev[1]), abs(curr[2] - prev[2]))
        gyro_delta = max(abs(curr[3] - prev[3]), abs(curr[4] - prev[4]), abs(curr[5] - prev[5]))
        return gyro_delta >= self._gyro_threshold or accel_delta >= self._accel_threshold


def _build_set_report_mode_command(counter: int, report_mode: int) -> bytes:
    """Build Joy-Con subcommand 0x03, which selects the input report mode."""
    report = bytes([0x01, counter & 0x0F]) + _NEUTRAL_RUMBLE + bytes([_SUBCMD_SET_REPORT_MODE, report_mode])
    return report.ljust(49, b"\x00")
