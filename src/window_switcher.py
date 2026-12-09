"""Window enumeration and switching on macOS.

PyObjC when it is available, AppleScript via subprocess when it is not.
"""

from __future__ import annotations

import logging
from typing import NamedTuple

logger = logging.getLogger(__name__)

# There is deliberately no module-level "known apps" table here. One used to
# exist, filled from config["known_apps"] at startup -- and never read by
# anything. Which windows get cycled is decided by WindowCycler.app_names, set
# from config["selected_apps"], and that is the only place it is decided.


class WindowInfo(NamedTuple):
    hwnd: int         # Owner PID (Quartz path) or index (AppleScript path)
    title: str
    app_name: str = ""  # Process/app name (used on macOS)


# ---------------------------------------------------------------------------
# Platform: macOS
# ---------------------------------------------------------------------------
import subprocess

# Fast path: PyObjC (Quartz + AppKit + ApplicationServices). No subprocess overhead.
# Fallback: AppleScript via osascript (slower, ~150ms/call subprocess startup).
try:
    from AppKit import NSWorkspace, NSRunningApplication  # type: ignore
    from Quartz import (  # type: ignore
        CGWindowListCopyWindowInfo,
        kCGWindowListOptionOnScreenOnly,
        kCGWindowListExcludeDesktopElements,
        kCGNullWindowID,
    )
    from ApplicationServices import (  # type: ignore
        AXUIElementCreateApplication,
        AXUIElementCopyAttributeValue,
        AXUIElementSetAttributeValue,
        AXUIElementPerformAction,
    )
    _PYOBJC_OK = True
except ImportError:
    _PYOBJC_OK = False
    logger.warning(
        "PyObjC not installed — falling back to AppleScript path. "
        "Install pyobjc-framework-Cocoa + pyobjc-framework-Quartz for faster window switching."
    )

# NSApplicationActivationOptions
_NSAPP_ACTIVATE_IGNORING_OTHER_APPS = 1 << 1  # = 2

# AX attribute / action names (CFString constants — string literals work fine)
_AX_WINDOWS = "AXWindows"
_AX_TITLE = "AXTitle"
_AX_MAIN = "AXMain"
_AX_RAISE = "AXRaise"

def get_foreground_process_name() -> str:
    """Return the name of the frontmost application on macOS (lowercase)."""
    if _PYOBJC_OK:
        try:
            front = NSWorkspace.sharedWorkspace().frontmostApplication()
            if front is not None:
                name = front.localizedName() or ""
                return str(name).lower()
            return ""
        except Exception:
            logger.debug("NSWorkspace frontmost lookup failed", exc_info=True)
            # fall through to AppleScript
    try:
        result = subprocess.run(
            ["osascript", "-e",
             'tell application "System Events" to get name of first process whose frontmost is true'],
            capture_output=True, text=True, timeout=3,
        )
        return result.stdout.strip().lower() if result.returncode == 0 else ""
    except Exception:
        return ""

def _find_windows_quartz(app_names: list[str] | None) -> list[WindowInfo]:
    """Enumerate on-screen windows via Quartz. WindowInfo.hwnd is the owner PID."""
    results: list[WindowInfo] = []
    opts = kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements
    windows = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) or []
    for w in windows:
        # Layer 0 = normal app windows; non-zero = menubar, dock, panels, etc.
        if w.get("kCGWindowLayer", 1) != 0:
            continue
        owner = w.get("kCGWindowOwnerName", "") or ""
        title = w.get("kCGWindowName", "") or ""
        pid = int(w.get("kCGWindowOwnerPID", 0) or 0)
        if not owner or not pid:
            continue
        if not title:
            # Some apps (e.g. Chrome incognito, certain Electron apps) hide titles
            # from CGWindowList for privacy. Fall back to the app name.
            title = owner
        if app_names is not None and owner not in app_names:
            continue
        results.append(WindowInfo(pid, str(title), str(owner)))
    return results

def _find_windows_applescript(app_names: list[str] | None) -> list[WindowInfo]:
    """Fallback AppleScript window enumeration (slow).

    Uses parameterized `on run argv` so app names are never interpolated into
    AppleScript source code. `hwnd` is stored as -1 because AppleScript entries
    carry no real PID (preventing list indices from being mistaken for PIDs).
    """
    results: list[WindowInfo] = []
    if app_names is None:
        script = '''
        tell application "System Events"
            set appList to every process whose visible is true
            set output to ""
            repeat with proc in appList
                set procName to name of proc
                try
                    set winNames to name of every window of proc
                    repeat with w in winNames
                        set output to output & procName & "||" & w & linefeed
                    end repeat
                end try
            end repeat
            return output
        end tell
        '''
        cmd = ["osascript", "-e", script]
    else:
        script = '''
        on run argv
            tell application "System Events"
                set output to ""
                repeat with appName in argv
                    set targetName to contents of appName
                    try
                        set proc to first process whose name is targetName
                        set winNames to name of every window of proc
                        repeat with w in winNames
                            set output to output & targetName & "||" & w & linefeed
                        end repeat
                    end try
                end repeat
                return output
            end tell
        end run
        '''
        cmd = ["osascript", "-e", script, "--", *[str(n) for n in app_names]]
    try:
        result = subprocess.run(
            cmd,
            capture_output=True, text=True, timeout=5,
        )
        if result.returncode == 0 and result.stdout.strip():
            for line in result.stdout.strip().split("\n"):
                parts = line.split("||", 1)
                if len(parts) == 2:
                    app_name, title = parts[0].strip(), parts[1].strip()
                    results.append(WindowInfo(-1, title, app_name))
    except Exception:
        logger.debug("AppleScript window enumeration failed", exc_info=True)
    return results

def find_windows(app_names: list[str] | None = None) -> list[WindowInfo]:
    """List windows for specified applications.

    Uses Quartz (CGWindowListCopyWindowInfo) when PyObjC is available — typically
    a few milliseconds. Falls back to AppleScript otherwise (~200–500ms).
    """
    if _PYOBJC_OK:
        try:
            results = _find_windows_quartz(app_names)
        except Exception:
            logger.debug("Quartz enumeration failed, using AppleScript", exc_info=True)
            results = _find_windows_applescript(app_names)
    else:
        results = _find_windows_applescript(app_names)
    results.sort(key=lambda w: (w.app_name, w.title))
    return results

def _activate_via_pyobjc(pid: int, window_title: str) -> bool:
    """Activate app and raise a specific window using AppKit + AX. Returns True on success."""
    try:
        app = NSRunningApplication.runningApplicationWithProcessIdentifier_(pid)
        if app is None:
            return False
        # Bring app to front. activateWithOptions_ is deprecated in macOS 14+ but
        # still functional and is the only way to reliably steal focus across all
        # supported macOS versions.
        app.activateWithOptions_(_NSAPP_ACTIVATE_IGNORING_OTHER_APPS)
    except Exception:
        logger.debug("NSRunningApplication.activate failed for pid=%d", pid, exc_info=True)
        return False

    # Try to raise the specific window via Accessibility API.
    # If AX permission isn't granted, this silently no-ops — the app is still
    # activated, which is the most important step.
    try:
        ax_app = AXUIElementCreateApplication(pid)
        err, windows = AXUIElementCopyAttributeValue(ax_app, _AX_WINDOWS, None)
        if err == 0 and windows:
            for win in windows:
                err2, title = AXUIElementCopyAttributeValue(win, _AX_TITLE, None)
                if err2 == 0 and title == window_title:
                    AXUIElementSetAttributeValue(win, _AX_MAIN, True)
                    AXUIElementPerformAction(win, _AX_RAISE)
                    break
    except Exception:
        logger.debug("AX raise failed for pid=%d title=%s", pid, window_title, exc_info=True)
    return True

def _activate_via_applescript(app_name: str, window_title: str) -> None:
    """Fallback activation using parameterized `on run argv` (no injection)."""
    script = '''
    on run argv
        set targetApp to item 1 of argv
        set targetTitle to item 2 of argv
        tell application "System Events"
            try
                set proc to first process whose name is targetApp
                set frontmost of proc to true
                repeat with w in windows of proc
                    try
                        if name of w is targetTitle then
                            perform action "AXRaise" of w
                            exit repeat
                        end if
                    end try
                end repeat
            end try
        end tell
    end run
    '''
    try:
        subprocess.run(
            ["osascript", "-e", script, "--", str(app_name), str(window_title)],
            capture_output=True, text=True, timeout=3,
        )
    except Exception:
        logger.debug("Failed to switch to %s", app_name, exc_info=True)

def switch_to_window(hwnd_or_info) -> None:
    """Activate an application and raise a specific window on macOS."""
    if not isinstance(hwnd_or_info, WindowInfo):
        logger.warning("switch_to_window: macOS requires WindowInfo, got %s", type(hwnd_or_info))
        return

    pid = hwnd_or_info.hwnd  # On macOS (Quartz path), hwnd field stores the owner PID.
    title = hwnd_or_info.title
    app_name = hwnd_or_info.app_name

    if _PYOBJC_OK and pid > 0:
        if _activate_via_pyobjc(pid, title):
            return
    # Fallback (PyObjC missing, or pid==0 from AppleScript-enumerated WindowInfo)
    _activate_via_applescript(app_name, title)


# ---------------------------------------------------------------------------
# WindowCycler
# ---------------------------------------------------------------------------

class WindowCycler:
    """Cycle through application windows in order on each call."""

    def __init__(self, app_names: list[str] | None = None) -> None:
        self._app_names: list[str] = app_names or ["Code"]
        self._windows: list[WindowInfo] = []
        self._current_index: int = -1

    @property
    def app_names(self) -> list[str]:
        return self._app_names

    @app_names.setter
    def app_names(self, names: list[str]) -> None:
        self._app_names = names
        self._windows.clear()
        self._current_index = -1

    def refresh(self) -> int:
        """Re-scan windows. Returns count found."""
        self._windows = find_windows(self._app_names)

        if self._current_index >= len(self._windows):
            self._current_index = 0

        logger.info("Found %d windows for %s", len(self._windows), self._app_names)
        for i, w in enumerate(self._windows):
            logger.debug("  [%d] %s (hwnd=%d)", i, w.title, w.hwnd)

        return len(self._windows)

    def next(self) -> WindowInfo | None:
        """Switch to the next window in the list."""
        self.refresh()

        if not self._windows:
            logger.warning("No windows found for %s", self._app_names)
            return None

        self._current_index = (self._current_index + 1) % len(self._windows)
        target = self._windows[self._current_index]
        logger.info("Switching to [%d/%d]: %s",
                    self._current_index + 1, len(self._windows), target.title)
        switch_to_window(target)
        return target
