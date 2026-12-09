#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SWIFTC="$ROOT_DIR/build/swift-shadow-toolchain/usr/bin/swiftc"
if [ ! -x "$SWIFTC" ]; then
  SWIFTC="$(xcrun --find swiftc)"
fi
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/joyharness-native-engine-test.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

"$SWIFTC" \
  -O \
  -parse-as-library \
  -target "$(uname -m)-apple-macos13.0" \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  "$ROOT_DIR/macos/JoyHarnessNative/ControllerStatus.swift" \
  "$ROOT_DIR/macos/JoyHarnessNative/KeyboardShortcut.swift" \
  "$ROOT_DIR/macos/JoyHarnessNative/ConfigMerge.swift" \
  "$ROOT_DIR/macos/JoyHarnessNative/ScriptRunner.swift" \
  "$ROOT_DIR/macos/JoyHarnessNative/InputFocus.swift" \
  "$ROOT_DIR/macos/JoyHarnessNative/InputGateway.swift" \
  "$ROOT_DIR/macos/JoyHarnessNative/JoyConProtocol.swift" \
  "$ROOT_DIR/macos/JoyHarnessNative/NativeKeyOutput.swift" \
  "$ROOT_DIR/macos/JoyHarnessNative/NativeKeyMapper.swift" \
  "$ROOT_DIR/macos/JoyHarnessNative/NativeJoyConHIDManager.swift" \
  "$ROOT_DIR/macos/JoyHarnessNative/NativeRuntimeEngine.swift" \
  "$ROOT_DIR/tests/NativeRuntimeEngineTests.swift" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework IOKit \
  -o "$WORK_DIR/NativeRuntimeEngineTests"

"$WORK_DIR/NativeRuntimeEngineTests" "$ROOT_DIR"
