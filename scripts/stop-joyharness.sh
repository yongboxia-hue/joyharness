#!/bin/bash
set -euo pipefail

LABEL="com.yongboxia.joyharness"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
APP_DIR="$HOME/Applications/JoyHarness"

launchctl bootout "gui/$(id -u)" "$PLIST" 2>/dev/null || true
pkill -f "$APP_DIR/.venv/bin/python -m src( |$)" 2>/dev/null || true
pkill -f 'Python.app/.*/Python -m src( |$)' 2>/dev/null || true
IPC_DIR="${TMPDIR:-/tmp}/joyharness-runtime"
# Remove only runtime-owned IPC files; never delete input.sock, which belongs
# to a still-running Preview app, or paused/runtime.lock.
rm -f "$IPC_DIR/status.json" "$IPC_DIR"/status.*.tmp \
      "$IPC_DIR/command.json" "$IPC_DIR"/command.*.claimed \
      "$IPC_DIR/command-result.json" "$IPC_DIR"/.command-result.json*.tmp 2>/dev/null || true

echo "JoyHarness stopped. It will start again at next login unless you remove $PLIST."
