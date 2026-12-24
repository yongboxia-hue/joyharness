#!/usr/bin/env python3
"""Assert that every fact in this product has one authority, and that every
restatement of it still agrees.

Six of v0.1's eight defects were the same shape: one fact written down in two
or more places, drifting apart afterwards. They all presented identically --
the feature worked, the button responded, and only the label was lying -- so
clicking through the UI found none of them. What finds them is naming the
authority for each fact and checking the copies against it.

Sections 1-7 below follow the project's fact/authority table. Section 8
keeps the older "this affordance still exists" checks, which are cheap and
occasionally catch a deletion; section 9 guards the fixes whose failure mode is
to quietly come back.

A check here must fail when the *behaviour* regresses, not merely when a line
of code is renamed. `let maxColumnCount = max(...)` was asserted by name for
months as the "uniform column spacing" contract while the value it named was
computed and never read.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
NATIVE = ROOT / "macos" / "JoyHarnessNative"
sys.path.insert(0, str(ROOT))

FAILURES: list[str] = []
CHECKS = 0


def check(ok: bool, label: str, detail: str = "") -> None:
    global CHECKS
    CHECKS += 1
    if not ok:
        FAILURES.append(f"{label}\n      {detail}" if detail else label)


def require(source: str, token: str, label: str) -> None:
    check(token in source, f"Missing native UI contract: {label}")


def forbid(source: str, token: str, label: str) -> None:
    check(token not in source, label)


def read(*parts: str) -> str:
    return ROOT.joinpath(*parts).read_text(encoding="utf-8")


app_model = read("macos", "JoyHarnessNative", "AppModel.swift")
root_view = read("macos", "JoyHarnessNative", "RootView.swift")
mapping_view = read("macos", "JoyHarnessNative", "MappingView.swift")
connection_view = read("macos", "JoyHarnessNative", "ConnectionView.swift")
mapping_config = read("macos", "JoyHarnessNative", "MappingConfig.swift")
mapping_editor = read("macos", "JoyHarnessNative", "MappingEditor.swift")
action_catalog = read("macos", "JoyHarnessNative", "ActionCatalog.swift")
design = read("macos", "JoyHarnessNative", "DesignSystem.swift")
about_view = read("macos", "JoyHarnessNative", "AboutView.swift")
settings_view = read("macos", "JoyHarnessNative", "SettingsView.swift")
onboarding_view = read("macos", "JoyHarnessNative", "OnboardingView.swift")
runtime_manager = read("macos", "JoyHarnessNative", "RuntimeManager.swift")
status_bar = read("macos", "JoyHarnessNative", "StatusBarController.swift")
menu_bar_icon = read("macos", "JoyHarnessNative", "MenuBarIcon.swift")
config_store = read("macos", "JoyHarnessNative", "ConfigStore.swift")
build_script = read("scripts", "build-swiftui-macos-app.sh")
runtime_build_script = read("scripts", "build-python-runtime.sh")
key_mapper_src = read("src", "key_mapper.py")
main_src = read("src", "main.py")
window_switcher_src = read("src", "window_switcher.py")
readme = read("README.md")
changelog = read("CHANGELOG.md")

config = json.loads(read("config", "user.json"))
hotspots = json.loads(read("assets", "controller", "hotspots.json"))

# Imported, not grepped: comparing the actual bit table and the actual
# resolved threshold is the whole point. That means this script needs the
# runtime's dependencies -- run it from the project venv.
try:
    from src.config_loader import BUILT_IN_ACTIONS, GESTURE_SLOTS  # noqa: E402
    from src.constants import BUTTON_NAMES_BY_MODE, DEFAULT_LONG_PRESS_THRESHOLD  # noqa: E402
    from src.side_button_reader import _LEFT_BUTTON_BITS, _RIGHT_BUTTON_BITS  # noqa: E402
except ModuleNotFoundError as missing:
    raise SystemExit(
        f"verify-native-ui-contract needs the runtime's dependencies ({missing.name} is missing).\n"
        "Run it from the project venv:\n"
        "  .venv/bin/pip install -r requirements.txt\n"
        "  .venv/bin/python scripts/verify-native-ui-contract.py"
    ) from None


def button_specs(side: str) -> list[tuple[str, str, str]]:
    """MappingConfigReader.buttonSpecs, as data."""
    body = mapping_config.split("if side == .right {")[1]
    right, rest = body.split("}", 1)
    raw = right if side == "right" else rest.split("return [")[-1].split("]")[0]
    return re.findall(r'\("([^"]+)", "([^"]+)", "([^"]+)"\)', raw)


SPECS = {side: button_specs(side) for side in ("left", "right")}

# --------------------------------------------------------------------------
# 1. Which buttons a side has.
#    Authority: src/constants.py BUTTON_NAMES_BY_MODE.
#    Restated by: the HID bit tables, MappingConfig.buttonSpecs, hotspots.json,
#    config/user.json.
# --------------------------------------------------------------------------
for side, mode in (("left", "single_left"), ("right", "single_right")):
    authority = set(BUTTON_NAMES_BY_MODE[mode].values())
    bits = set(_LEFT_BUTTON_BITS if side == "left" else _RIGHT_BUTTON_BITS)
    swift = {button for button, _, _ in SPECS[side]}
    configured = set(config["profiles"][mode]["mappings"]["buttons"])
    hotspot_keys = set(hotspots["points"][side])
    swift_hotspots = {hotspot for _, _, hotspot in SPECS[side]}

    check(bits == authority, f"[{side}] side_button_reader bit table != constants", f"{bits ^ authority}")
    check(swift == authority, f"[{side}] MappingConfig.buttonSpecs != constants", f"{swift ^ authority}")
    check(configured == authority, f"[{side}] config/user.json buttons != constants", f"{configured ^ authority}")
    check(hotspot_keys == swift_hotspots, f"[{side}] hotspots.json keys != buttonSpecs", f"{hotspot_keys ^ swift_hotspots}")
    check(len(hotspot_keys) == 11, f"[{side}] expected 11 hotspots, found {len(hotspot_keys)}")

# --------------------------------------------------------------------------
# 2. Where a button physically is, and how the two sides mirror.
#    Authority: assets/controller/hotspots.json.
#
#    The left controller's rail was drawn mirrored on x alone, which put SR on
#    the upper rail button; on a left Joy-Con the upper one is SL. And the left
#    d-pad's X/B were swapped against the HID bit table, so pressing Up fired
#    the mapping the UI had drawn at Down.
# --------------------------------------------------------------------------
LEFT, RIGHT = hotspots["points"]["left"], hotspots["points"]["right"]
check(LEFT["SL"]["y"] < LEFT["SR"]["y"], "left rail: SL must be drawn above SR")
check(RIGHT["SR"]["y"] < RIGHT["SL"]["y"], "right rail: SR must be drawn above SL")

DPAD = {"X": "↑", "A": "→", "B": "↓", "Y": "←"}
for button, glyph in DPAD.items():
    check((button, glyph, glyph) in SPECS["left"],
          f"left {button} must be drawn as {glyph}",
          f"{[spec for spec in SPECS['left'] if spec[0] == button]}")
check(LEFT["↑"]["y"] == min(LEFT[g]["y"] for g in DPAD.values()), "left ↑ must be the topmost d-pad hotspot")
check(LEFT["↓"]["y"] == max(LEFT[g]["y"] for g in DPAD.values()), "left ↓ must be the lowest d-pad hotspot")
check(LEFT["←"]["x"] < LEFT["→"]["x"], "left ← must be left of →")
check(RIGHT["X"]["y"] == min(RIGHT[b]["y"] for b in DPAD), "right X must be the topmost face hotspot")
check(RIGHT["B"]["y"] == max(RIGHT[b]["y"] for b in DPAD), "right B must be the lowest face hotspot")
check(RIGHT["Y"]["x"] < RIGHT["A"]["x"], "right Y must be left of A")

# Same physical position, same mapping. The rails cross: the left controller's
# lower rail button is SR, the right controller's lower one is SL.
MIRROR = [("X", "X"), ("Y", "Y"), ("A", "A"), ("B", "B"), ("L", "R"), ("ZL", "ZR"),
          ("Minus", "Plus"), ("Capture", "Home"), ("LStick", "RStick"),
          ("SL", "SR"), ("SR", "SL")]
left_buttons = config["profiles"]["single_left"]["mappings"]["buttons"]
right_buttons = config["profiles"]["single_right"]["mappings"]["buttons"]
for left_name, right_name in MIRROR:
    check(left_buttons[left_name] == right_buttons[right_name],
          f"mirror broken: left {left_name} != right {right_name}",
          f"{left_buttons[left_name]} vs {right_buttons[right_name]}")

# --------------------------------------------------------------------------
# 3. The default mappings.
#    Authority: config/user.json (and the copy of it bundled as DefaultConfig).
#    Restated by: the 连接 page's preview order and the onboarding button test.
# --------------------------------------------------------------------------
check('cp "$ROOT_DIR/config/user.json" "$RESOURCE_DIR/DefaultConfig.json"' in build_script,
      "恢复推荐 reads DefaultConfig.json from the bundle; the build must put it there")
check('forResource: "DefaultConfig"' in app_model,
      "恢复推荐 must read the shipped config, not a second table written in Swift")

for side in ("left", "right"):
    listed = re.search(rf"\.{side}: \[([^\]]*)\]", connection_view)
    buttons = re.findall(r'"([^"]+)"', listed.group(1)) if listed else []
    mode = f"single_{side}"
    check(buttons and set(buttons) <= set(config["profiles"][mode]["mappings"]["buttons"]),
          f"ConnectionView.previewOrder[{side}] names a button that does not exist", f"{buttons}")

check("state.currentOnboardingCheck" in onboarding_view and "OnboardingCheck(" not in onboarding_view,
      "the walkthrough key steps must read the installed mappings, not their own table",
      "it once hardcoded ZR=fn / +=⌘V and went on teaching that after a remap")
for literal in ('"fn", "按一下"', '"⌘V"', '"⌥A"', '"↩", "按一下"', '"⌫"', '"↩"'):
    forbid(onboarding_view, literal,
           f"OnboardingView hardcodes the shortcut {literal} again")

# --------------------------------------------------------------------------
# 4. What action types exist.
#    Authority: config_loader (BUILT_IN_ACTIONS + GESTURE_SLOTS + passthrough).
#    Restated by: key_mapper's dispatch, MappingActionDraft, ActionCatalog.
# --------------------------------------------------------------------------
ACTIONS = set(BUILT_IN_ACTIONS) | set(GESTURE_SLOTS) | {"passthrough", "script", "disabled"}
dispatched = set(re.findall(r'action == "(\w+)"', key_mapper_src))
catalogued = set(re.findall(r'"(\w+)": (?:String\(localized: )?"', action_catalog))
drafted = set(re.findall(r'case "(\w+)": return \.', mapping_editor))

check(ACTIONS <= dispatched | {"disabled"}, "key_mapper does not dispatch every valid action",
      f"undispatched: {sorted(ACTIONS - dispatched - {'disabled'})}")
check(ACTIONS <= catalogued | set(GESTURE_SLOTS) | {"passthrough"},
      "ActionCatalog has no name for every valid action",
      f"unnamed: {sorted(ACTIONS - catalogued - set(GESTURE_SLOTS) - {'passthrough'})}")
check(set(re.findall(r'"([a-z_]+)"', re.search(r"editableActions: \[String\] = \[([^\]]*)\]", action_catalog).group(1))) <= ACTIONS,
      "the editor's ⋯ menu offers an action config_loader would reject")

# A second, stale list of action types is exactly how this drifted before:
# constants.VALID_ACTIONS still named tap/hold/auto/combination/sequence and
# had never heard of passthrough or focus_input.
forbid(read("src", "constants.py"), "VALID_ACTIONS",
       "constants.py carries a second list of action types again")

# The CLI summary is the only surface outside the app that describes mappings,
# and it is what the runtime build runs as its smoke test. It once printed "?"
# for fifteen of the sixteen shipped mappings.
for shape in ('if action == "passthrough"', 'if action == "script"', 'if action in GESTURE_SLOTS'):
    require(main_src, shape, f"--list-controls no longer understands {shape}")
_summarised = set(re.findall(r'"(\w+)": "', main_src.split("_BUILT_IN_SUMMARIES = {")[1].split("}")[0]))
check(set(BUILT_IN_ACTIONS) <= _summarised, "--list-controls cannot describe every built-in",
      f"undescribed: {sorted(set(BUILT_IN_ACTIONS) - _summarised)}")

# --------------------------------------------------------------------------
# 5. What an action is called, in Chinese.
#    Authority: ActionCatalog. This row had no single source at all.
# --------------------------------------------------------------------------
check((NATIVE / "ActionCatalog.swift").exists(), "ActionCatalog.swift is gone")
for view, what in ((mapping_config, "MappingConfigReader"),
                   (mapping_editor, "MappingActionDraft"),
                   (connection_view, "ConnectionView")):
    check("ActionCatalog" in view, f"{what} names actions without going through ActionCatalog")

# Every name the catalog can show must also be explainable, or the 连接 page
# silently falls back to "常用操作".
names = dict(re.findall(r'"([a-z_]+)": "([^"]+)"', action_catalog.split("static let names")[1].split("]")[0]))
meanings = action_catalog.split("actionMeanings")[1]
for action, label in names.items():
    if action == "disabled":
        continue
    check(f'"{action}"' in meanings, f"ActionCatalog can show 「{label}」 but cannot explain it")

# --------------------------------------------------------------------------
# 6. Thresholds and timing.
#    Authority: config/user.json + the system keyboard settings.
#
#    "长按" used to be 250ms on a built-in and 350ms on a gesture split, while
#    the UI called both 长按 -- and the number itself existed in six places.
# --------------------------------------------------------------------------
threshold = config.get("long_press_threshold")
check(threshold is not None, "config/user.json must declare long_press_threshold")
check(threshold == DEFAULT_LONG_PRESS_THRESHOLD,
      "the shipped long_press_threshold disagrees with the compiled-in fallback",
      f"config={threshold} constants={DEFAULT_LONG_PRESS_THRESHOLD}")
per_button = [name for profile in config["profiles"].values()
              for name, mapping in profile["mappings"]["buttons"].items() if "threshold" in mapping]
check(not per_button, "the shipped config stamps a per-button threshold again",
      f"{per_button} -- absent means 'use long_press_threshold', which is the point")
forbid(app_model, '"threshold": 0.35',
       "the mapping editor writes its own copy of the long-press threshold again")
check("duration < longPressThreshold" in app_model,
      "the walkthrough hardcodes a long-press duration again")
check("long_press_threshold" in app_model,
      "AppState must read the threshold from the config the runtime reads")
# Checked by construction rather than by reading the source: what matters is
# that a built-in and a gesture split resolve to the SAME number, which is the
# thing that was wrong (0.25 vs 0.35 under one word, "长按").
_mapper = __import__("src.key_mapper", fromlist=["KeyMapper"]).KeyMapper(config, mode="single_right")
_gesture = config["profiles"]["single_right"]["mappings"]["buttons"]["A"]
check(_mapper._long_threshold == threshold,
      "the runtime's long-press threshold is not the one in the config",
      f"KeyMapper={_mapper._long_threshold} config={threshold}")
check(_gesture.get("threshold", _mapper._long_threshold) == _mapper._long_threshold,
      "a gesture split and a built-in resolve to different long-press thresholds",
      "both are called 长按 in the UI, so both must be the same duration")

# Key repeat belongs to System Settings, so a per-key value would be ignored.
require(read("src", "config_loader.py"), '"repeat" in mapping', "per-key repeat is still rejected")

# --------------------------------------------------------------------------
# 7. Bundle id, data directories, version.
#    Authority: the build script (which writes Info.plist).
# --------------------------------------------------------------------------
# The data and IPC paths live in Info.plist and nowhere else -- the build
# script writes them, the app reads them back by key. So what has to agree is
# the key names: a rename on one side leaves the app silently falling back to
# a different directory from the one the installer and the runtime use.
app_model_paths = read("macos", "JoyHarnessNative", "AppModel.swift")
for value in ("com.yongboxia.joyharness", "~/Library/Application Support/JoyHarness"):
    check(value in build_script, f"the build script no longer sets {value}")
for key in ("JoyHarnessRuntimePath", "JoyHarnessIPCPath"):
    check(key in build_script and key in app_model_paths,
          f"the Info.plist key {key} is not written and read by the same name",
          "the app would fall back to a different directory than the installer uses")

version = re.search(r'VERSION="\$\{JOYHARNESS_VERSION:-([^}]+)\}"', build_script).group(1)
newest = re.search(r"## \[([\d.]+)\]", changelog).group(1)
check(version == newest, "the version the build stamps is not the newest CHANGELOG version",
      f"build={version} CHANGELOG={newest}")
# The README deliberately carries NO version number. It links to
# releases/latest instead, which is right by construction -- a number written
# here would be one more copy to remember on every release, and forgetting it
# is exactly how the 关于 page ended up claiming 0.2.0 on a 0.1.0 tree.
check(not re.search(r"v\d+\.\d+", readme),
      "README hardcodes a version again; link to releases/latest instead",
      f"{re.findall(chr(114)+'v.d+.d+', readme)}")
check("releases/latest" in readme, "README no longer points at the latest release")
check(re.search(r'__version__ = "([\d.]+)"', read("src", "constants.py")).group(1) == newest,
      "--version prints a different number than the app shows")
forbid(about_view, '?? "0.2.0"', "AboutView invents a fallback version number again")

# --------------------------------------------------------------------------
# 8. Affordances that must not quietly disappear.
# --------------------------------------------------------------------------
for symbol in ('return "link"', 'return "keyboard"', 'return "info.circle"'):
    require(app_model, symbol, f"sidebar symbol {symbol}")
require(root_view, ".contentShape(Rectangle())", "full-row sidebar hit target")
require(root_view, '.accessibilityIdentifier("sidebar-', "stable sidebar accessibility identifiers")
require(root_view, ".accessibilityValue(state.selectedPage == page", "sidebar selected accessibility state")
require(mapping_view, "Button {", "mapping cards use semantic buttons")
require(mapping_view, ".contentShape(RoundedRectangle", "full-card mapping hit target")
require(mapping_view, '.accessibilityIdentifier("mapping-card-', "stable mapping-card accessibility identifiers")
require(mapping_view, "Canvas {", "hotspot connector canvas")
require(mapping_view, "ControllerHotspotReader.load()", "calibrated hotspot input")
require(mapping_view, "static func height(for card: MappingCardModel)", "content-sized mapping cards")
require(mapping_view, "min((usableHeight - stacked) / CGFloat(columnCards.count - 1), LayoutItem.gap)",
        "both columns cap their card gap at the same LayoutItem.gap")
require(design, ".contentShape(Rectangle())", "custom button hit targets")
require(design, "struct RefreshButton", "refresh button feedback")
require(design, "struct IconButtonStyle", "icon button hover and press feedback")
# The page carried a status badge beside its title until the banner and the
# 按键响应 card between them covered all five states; the badge was then the
# same fact a fourth time (the sidebar says it too), and it is gone. What has
# to keep holding is that the banner still covers every state this page cannot
# act on from the sections below -- that is what the badge was really there to
# guarantee.
for _state in (".permissionRequired", ".serviceStopped", ".disconnected"):
    check(f"state.availability == {_state}" in connection_view,
          f"the 连接 banner no longer covers {_state}",
          "the page states it but offers no way out of it")
require(connection_view, "state.refreshStatusWithFeedback()", "connection page refresh feedback")
require(app_model, "func refreshStatusWithFeedback()", "status refresh feedback state")
require(app_model, "enum AppAppearance", "three-state appearance model")
require(app_model, "SMAppService.mainApp.register()", "native login-item registration")
require(app_model, "SMAppService.mainApp.unregister()", "native login-item removal")
require(app_model, "UserDefaults.standard.set(value.rawValue", "appearance persistence")
require(settings_view, '.accessibilityIdentifier("appearance-picker")', "appearance picker accessibility contract")
require(settings_view, '.accessibilityIdentifier("launch-at-login-toggle")', "login-item toggle accessibility contract")
require(about_view, '.accessibilityIdentifier("export-diagnostics")', "diagnostic export action")
require(settings_view, "辅助功能授权", "accessibility grant row")
require(about_view, "重启服务", "service restart action")
require(root_view, "state.isShowingOnboarding", "first-run onboarding presentation")
require(app_model, "var currentOnboardingCheck: OnboardingCheck?", "one key per walkthrough step")
# The key steps let only the key being taught through. A hold with no allow
# list silences that key too, and the step turns back into a picture.
check("holdOutput(wanted != nil, allowing: wanted)" in app_model,
      "the walkthrough holds every key again, so the key it teaches does nothing")
require(onboarding_view, "state.leftController.connected || state.rightController.connected",
        "either controller satisfies onboarding")
# Two boundaries the walkthrough has to state, asserted by meaning rather
# than by one literal sentence -- the wording is allowed to improve.
#
# 1. Speech recognition is not part of this product: the walkthrough sends
#    the user to *their* voice tool, not to one of ours.
check(any(t in onboarding_view for t in ("语音识别由你", "不含这一段", "由你自己选", "你的语音输入法")),
      "the walkthrough no longer says speech recognition is someone else's job")
# 2. fn is the voice-input trigger, and it only does something once the
#    user's own tool is listening for it. Without this, a first press of ZR
#    does nothing visible and the product looks broken -- which is exactly
#    what it looks like when it is working correctly.
check("fn" in onboarding_view and "启动快捷键设成" in onboarding_view,
      "the walkthrough no longer tells the user to bind fn in their voice tool")
# 3. A brand may be recommended, never required: name one only alongside
#    "any other works too".
#    Comments are left out: they credit Typeless for ideas, which is not
#    telling the user to install it.
onboarding_code = "\n".join(line for line in onboarding_view.splitlines()
                            if not line.strip().startswith("//"))
check("Typeless" not in onboarding_code or "换成别的也可以" in onboarding_code,
      "the walkthrough presents a specific voice tool as mandatory")
require(app_model, "processOnboardingInputEvents", "runtime input event monitoring")
require(mapping_editor, "ShortcutRecorderControl", "keyboard shortcut recording control")
require(mapping_editor, "Command+V", "manual shortcut entry")
require(mapping_config, 'gesture: nil', "single-action buttons carry no gesture label")
# An upgrade must not take the user's own mappings with it. Before 0.2.0 a
# newer config_version replaced the whole file, and a remapped button went to a
# backup nobody had a reason to look for.
require(runtime_manager, "ConfigMerge.merge(", "an upgrade merges the shipped defaults")
require(runtime_manager, "shipped-default.json",
        "the defaults this build ships are recorded, so the next upgrade can tell "
        "a chosen mapping from an untouched one")
forbid(runtime_manager, "try manager.moveItem(at: destination, to: backup)",
       "an upgrade moves the user's config aside again instead of merging into it")
require(runtime_manager, 'environment["JOYHARNESS_INPUT_BACKEND"] = "native"', "native-only production input backend")
require(runtime_manager, '"--native-client"', "headless bundled runtime mode")
require(status_bar, "MenuBarIconRenderer.image", "custom menu-bar icon")
require(status_bar, "button.contentTintColor = nil", "system-controlled template tint")
require(status_bar, "button.appearsDisabled", "dimmed menu-bar icon when disconnected or asleep")
require(menu_bar_icon, "image.isTemplate = true", "native template image")
require(menu_bar_icon, "case paused", "paused menu-bar badge")
require(menu_bar_icon, "case warning", "warning menu-bar badge")
require(menu_bar_icon, "case asleep", "asleep menu-bar badge")
require(settings_view, '.accessibilityIdentifier("manage-scripts-button")', "custom scripts manager button")
require(settings_view, '.accessibilityIdentifier("idle-sleep-picker")', "idle sleep duration picker")
require(settings_view, '.accessibilityIdentifier("idle-sleep-imu-toggle")', "pre-sleep IMU toggle")
require(settings_view, '.accessibilityIdentifier("idle-sleep-buzz-toggle")', "pre-sleep long buzz toggle")
require(about_view, '.accessibilityIdentifier("send-feedback-button")', "email feedback entry")
require(read("macos", "JoyHarnessNative", "DiagnosticsExporter.swift"), '"<redacted>"', "diagnostics redacts custom script content")
require(read("scripts", "mirror-watch.sh"), "last_mirrored", "mirror-watch skips COS poll when already mirrored")

forbid(settings_view, '.disabled(state.buildFlavor == "preview")', "Preview still disables the login-item control")
all_swift = "\n".join(path.read_text(encoding="utf-8") for path in NATIVE.glob("*.swift"))
forbid(all_swift, "onTapGesture", "Native client still contains gesture-only click targets")
forbid(all_swift, "inputMonitoring", "Native client still requires Input Monitoring")
check(not (NATIVE / "PermissionsView.swift").exists(),
      "PermissionsView is back; authorization belongs in SettingsView")
check((NATIVE / "SettingsView.swift").exists(), "SettingsView.swift is gone")
for _control in ("appearance-picker", "launch-at-login-toggle",
                 "idle-sleep-toggle", "idle-sleep-picker", "idle-sleep-imu-toggle",
                 "idle-sleep-buzz-toggle", "auto-update-toggle"):
    forbid(about_view, _control,
           f"关于 carries the {_control} control again; preferences belong on 设置")
check("case settings" in app_model and "case .settings: SettingsView()" in root_view,
      "the 设置 page is no longer reachable from the sidebar")
# Every route to the grant points at the page the grant is on. (关于
# JoyHarness still opens 关于, which is what that menu item is for.)
for _source, _where in ((connection_view, "连接"), (mapping_view, "按键")):
    check("selectedPage = .about" not in _source,
          f"{_where} still sends the user to 关于 to authorize; the grant lives on 设置")
check("openPermissions" in status_bar
      and "selectedPage = .settings" in status_bar.split("func openPermissions")[1][:200],
      "the menu bar's authorize item no longer opens 设置")
for _page, _name in ((about_view, "关于"), (settings_view, "设置")):
    forbid(_page, "后台服务", f"{_name} exposes the runtime process; users get one 重启服务 action instead")

# --------------------------------------------------------------------------
# 9. Fixes whose failure mode is to come back quietly.
# --------------------------------------------------------------------------
# The status row on the 连接 page must reflect every reason a press can do
# nothing, not just the user's own pause.
# Anchored on the section header, not on the bare words: splitting the file at
# every occurrence of 按键响应 meant a sentence about the row in a comment moved
# the window this reads, and the check failed on prose rather than on
# behaviour -- which is exactly what the docstring above forbids.
check("state.availability" in connection_view.split('JoySectionHeader(String(localized: "按键响应"))')[1].split("private var recoveryCard")[0],
      "the 按键响应 row reads only `paused` again",
      "it said 按键正在发出快捷键 on the same screen as the 还需要完成系统授权 banner")

# The menu bar must not re-derive connection wording; a sleeping controller
# reads 未连接 the moment it does.
check("status.statusText" in status_bar,
      "StatusBarController derives its own connection text again, losing 已休眠")

# .notFound is what a never-registered login item reads as -- the state every
# new install starts in.
check("case .notRegistered, .notFound:" in app_model,
      "the login-item row treats .notFound as a failure again",
      "it told every new user to move an app that was already in /Applications")
forbid(app_model, "请将 App 放入", "the unactionable login-item instruction is back")

# Dismissing the walkthrough has to record something, or it reopens at every
# launch -- and its last step cannot be reached without a grant and a
# controller, so "finish it to stop it" is not a way out.
check("func dismissOnboarding(markCompleted: Bool = true)" in app_model,
      "稍后设置 stops recording that the walkthrough was shown")

# Every Chinese string the interface shows goes through the string table, or
# an English Mac shows it in Chinese -- and nothing else would notice, because
# the translation check only sees strings that were marked for translation.
# The exceptions are data that happens to be Chinese: hotspot keys (compared,
# and the keys of hotspots.json) and InputFocus's notes for the runtime log.
def swift_literals(src):
    i, n = 0, len(src)
    while i < n:
        if src.startswith("//", i):
            j = src.find("\n", i)
            i = n if j < 0 else j
            continue
        if src.startswith("/*", i):
            j = src.find("*/", i)
            i = n if j < 0 else j + 2
            continue
        if src[i] == '"':
            start = i
            i += 1
            while i < n:
                if src[i] == "\\" and src[i + 1:i + 2] == "(":
                    depth, i = 1, i + 2
                    while i < n and depth:
                        if src[i] == '"':
                            i = src.find('"', i + 1) + 1
                            continue
                        depth += {"(": 1, ")": -1}.get(src[i], 0)
                        i += 1
                    continue
                if src[i] == "\\":
                    i += 2
                    continue
                if src[i] == '"':
                    i += 1
                    break
                i += 1
            yield start, i
            continue
        i += 1

CHINESE = re.compile(r"[\u4e00-\u9fff]")
unmarked = []
for swift_file in sorted(NATIVE.glob("*.swift")):
    if swift_file.name == "InputFocus.swift":
        continue
    src = swift_file.read_text(encoding="utf-8")
    for start, end in swift_literals(src):
        if not CHINESE.search(src[start:end]):
            continue
        before = src[max(0, start - 40):start]
        line = src[src.rfind("\n", 0, start) + 1:src.find("\n", end)]
        if re.search(r"(String\(localized:\s*|Text\(|Button\(|case\s+|button\s*==\s*)$", before):
            continue
        if re.search(r'\("(RStick|LStick|Capture)"', line):
            continue
        # A language is named in itself in the language picker, so that
        # someone who cannot read the current interface can find their own.
        if src[start:end] == '"简体中文"':
            continue
        unmarked.append(f"{swift_file.name}:{src.count(chr(10), 0, start) + 1} {src[start:end][:40]}")
check(not unmarked, "Chinese interface text that is not marked for translation (wrap it in String(localized:))",
      "; ".join(unmarked[:8]))

# Focusing a field in JoyHarness's own window from the gateway's socket queue
# runs makeFirstResponder off the main thread, which traps. Pressing X over
# the walkthrough's practice field killed the app every time.
input_focus = read("macos", "JoyHarnessNative", "InputFocus.swift")
check("app.processIdentifier == ProcessInfo.processInfo.processIdentifier" in input_focus
      and "DispatchQueue.main.sync" in input_focus,
      "InputFocus focuses the app's own window off the main thread again")

# The runtime numbers its input events from one again after a restart.
check("highest < latestInputSequence" in app_model,
      "the onboarding button test cannot recover from a runtime restart")

# Rollback means the file went back. Telling the runtime is best effort.
check("try? await runtimeClient.reloadConfig()" in config_store,
      "ConfigStore counts a failed notify as a failed rollback again",
      "that reported 自动恢复失败 on top of a rollback that had succeeded")
check("completion: @escaping (String?) -> Void" in app_model,
      "a failed mapping save no longer reports back to the sheet",
      "the root alert cannot appear over an open sheet, so it looked like nothing happened")

# The bundled runtime is built without tkinter, so nothing it ships may need
# it. The window-picker overlay did, and so never once opened.
if "--exclude-module tkinter" in runtime_build_script:
    _tk = [path.name for path in (ROOT / "src").glob("*.py")
           if re.search(r"^\s*(import tkinter|from tkinter)", path.read_text(encoding="utf-8"), re.M)]
    check(not _tk, "the runtime imports tkinter, which the bundled Python leaves out", f"{_tk}")

# window_switch has one level: it cycles on release. Nothing may promise a 长按.
check('"window_switch"' not in re.search(r"editableActions: \[String\] = \[([^\]]*)\]", action_catalog).group(1),
      "聚焦窗口 is offered in the editor again, but it only ever cycles VS Code's windows")
check('"选择窗口"' not in mapping_config,
      "the card promises 长按 → 选择窗口 again for a long press that does nothing")

# Colour literals live in one file. Six in DesignSystem (four status colours
# plus the two key-cap tones); anywhere else means a second palette starting.
_literals = {path.name: len(re.findall(r"Color\(red:", path.read_text(encoding="utf-8")))
             for path in NATIVE.glob("*.swift")}
_stray = {name: count for name, count in _literals.items()
          if count and name != "DesignSystem.swift"}
check(not _stray, "colour literals outside DesignSystem.swift", f"{_stray}")

# A DMG is installed on real machines, so it must never be ad-hoc signed by
# accident -- that re-books the Accessibility grant on every install.
dmg_script = read("scripts", "build-dmg-installer.sh")
check("JOYHARNESS_CODESIGN_IDENTITY" in dmg_script,
      "the DMG can be built unsigned again",
      "an ad-hoc signature changes every build, so macOS forgets the Accessibility grant each install")

# A write-only config field is a field that will be wrong and never noticed.
check("set_known_apps" not in window_switcher_src and "known_apps" not in json.dumps(config),
      "known_apps is back; nothing reads it, and it shipped the author's own app list")

# PyObjC's three modules are imported together, so they must be required
# together -- ApplicationServices missing silently disabled the whole fast path.
runtime_requirements = read("requirements-macos-runtime.txt")
for package in ("pyobjc-framework-Cocoa", "pyobjc-framework-Quartz", "pyobjc-framework-ApplicationServices"):
    check(package in runtime_requirements, f"the bundled runtime no longer requires {package}",
          "window_switcher imports all three in one try block; one missing disables the PyObjC path")

# The runtime's "already running" exit code is restated in Swift so the app can
# tell a duplicate launch from a crash. A drift is silent and user-visible: the
# app would tell the user to restart a service that is already running.
from src import process_guard  # noqa: E402

runtime_manager_src = read("macos", "JoyHarnessNative", "RuntimeManager.swift")
check(f"runtimeAlreadyRunningExitCode: Int32 = {process_guard.EXIT_ALREADY_RUNNING}"
      in runtime_manager_src,
      "Swift and Python disagree about the 'already running' exit code",
      f"src/process_guard.py says {process_guard.EXIT_ALREADY_RUNNING}; "
      "RuntimeManager.swift must say the same")

# Every hidapi call goes through hid_access, which serialises them. Calling the
# library directly puts a second thread inside its C code with the GIL
# released, which is what aborted the runtime out of malloc on 2026-09-14.
for module in ("side_button_reader", "runtime", "joycon_reader"):
    source = read("src", f"{module}.py")
    check("import hid\n" not in source and "hid.enumerate" not in source
          and "hid.device()" not in source,
          f"src/{module}.py calls hidapi directly instead of through hid_access",
          "unsynchronised hidapi access corrupts its global state; see src/hid_access.py")

# The status scratch file must be per-process. A shared name is what produced
# 823 FileNotFoundError in the 2026-09-14 log when two runtimes overlapped.
check("getpid()" in read("src", "runtime_ipc.py"),
      "the status scratch file is no longer per-process",
      "two runtimes sharing one .tmp name lose status writes to each other")

# Idle sleep ships on. The minute count is stated twice -- in the default
# config, and in Swift as the value the toggle writes when it is switched back
# on -- so a drift would make turning the setting off and on again change how
# long the controller waits.
app_model_src = read("macos", "JoyHarnessNative", "AppModel.swift")
default_idle_minutes = config.get("idle_sleep_minutes")
check(default_idle_minutes == 10,
      f"the default config no longer sleeps an idle controller (idle_sleep_minutes={default_idle_minutes})",
      "it ships enabled so an unattended controller does not stay awake overnight")
check(f"defaultIdleSleepMinutes: Double = {default_idle_minutes}" in app_model_src,
      "Swift and the default config disagree about the idle-sleep delay",
      f"config/user.json says {default_idle_minutes}; AppModel.defaultIdleSleepMinutes must match")

# Sparkle compares CFBundleVersion to decide whether a release is an upgrade.
# A constant there is the quiet failure mode for auto-update: the feed parses,
# the check runs on schedule, and no update is ever offered to anyone.
check("<key>CFBundleVersion</key>\n  <string>$VERSION</string>" in build_script,
      "CFBundleVersion is not the release version",
      "Sparkle compares it to decide what is newer; a fixed value offers nothing, silently")

# An update the app cannot verify is an update anyone could have written. Both
# halves have to be present: a feed with no key, or a key with no feed, and
# Sparkle either checks nothing or trusts anything.
for key in ("SUFeedURL", "SUPublicEDKey"):
    check(key in build_script, f"the Info.plist no longer carries {key}",
          "without both, updates are either never found or never verified")

# Presence was the whole check, which left the feed address the one string in
# the bundle that nothing read. It is compiled into every copy we ship and
# cannot be corrected for one already installed, so a typo here publishes a
# build whose updater talks to nothing -- every check green, every install
# frozen on the version it arrived with. The feed and the packages it
# announces are published together by release.yml; change one address without
# the other and the feed parses while every download in it 404s. So read the
# value, and check it against the workflow that does the publishing.
release_workflow = read(".github", "workflows", "release.yml")
feed_match = re.search(r"<key>SUFeedURL</key>\s*\n\s*<string>([^<]*)</string>", build_script)
check(feed_match is not None,
      "SUFeedURL is no longer a literal string in the Info.plist",
      "its value cannot be checked, and a feed that resolves to nothing fails silently")
if feed_match:
    feed_url = feed_match.group(1)
    check(feed_url.startswith("https://"),
          f"SUFeedURL is not HTTPS ({feed_url})",
          "Sparkle refuses a plaintext feed, so no update is ever offered")
    feed_prefix = feed_url.rsplit("/", 1)[0] + "/"
    check(feed_prefix in release_workflow,
          f"SUFeedURL points at {feed_prefix}, which release.yml never publishes to",
          "the feed and the packages it announces have to land on the same host")

# Upgrades leave the previous version's runtime running: replacing the app
# bundle never runs applicationWillTerminate, and a runtime from before the
# single-instance lock existed never takes that lock, so no later runtime can
# see it. Only the app can, and only by looking at the process list -- so the
# start path has to do that before launching its own.
check("terminateRuntimesNotOwnedByUs(configPath: configURL.path)" in runtime_manager_src,
      "the app no longer clears leftover runtimes before starting its own",
      "an old version's runtime keeps the controller and keeps rewriting status.json")

# A status file that is fresh but unparseable is not a stopped service.
# Reporting it as one sent the user to restart a runtime that was alive.
check("hasReportedUnreadableStatus = true" in app_model_paths,
      "an unreadable status.json reads as 'service not running' again",
      "that sends the user to the restart button for a service that is running")

# A runtime that dies during startup has to leave a reason behind.
main_src = read("src", "main.py")
check("record_lifecycle()" in main_src,
      "the runtime no longer records its pid, parent and exit",
      "a killed startup then leaves one log line and no way to tell why it stopped")

# Regression guards for the 2026-10-16 & 2026-12-07/09 SIGPIPE silent exits:
# a peer closing the Unix socket after a timeout must return EPIPE, never kill
# JoyHarness.app silently with signal 13, and macOS App Nap must stay disabled.
app_entry_src = read("macos", "JoyHarnessNative", "JoyHarnessApp.swift")
gateway_src = read("macos", "JoyHarnessNative", "InputGateway.swift")
script_runner_src = read("macos", "JoyHarnessNative", "ScriptRunner.swift")
reader_src = read("src", "side_button_reader.py")

check("signal(SIGPIPE, SIG_IGN)" in app_entry_src,
      "JoyHarnessApp no longer ignores SIGPIPE at startup",
      "writing to a timed-out Unix socket or pipe then silently terminates the app with no .ips crash report")
check("SO_NOSIGPIPE" in gateway_src and "setsockopt(" in gateway_src,
      "InputGateway no longer sets SO_NOSIGPIPE on accepted client sockets",
      "a client timing out and closing input.sock kills the native app with SIGPIPE")
check("beginActivity(" in app_entry_src and ".latencyCritical" in app_entry_src,
      "JoyHarnessApp no longer disables macOS App Nap via ProcessInfo.beginActivity",
      "an LSUIElement menu-bar app gets throttled after hours in the background")
check("<key>NSAppSleepDisabled</key>" in build_script,
      "Info.plist no longer declares NSAppSleepDisabled",
      "keep macOS App Nap disabled for the real-time input gateway")
check("POSIX_SPAWN_SETPGROUP" in script_runner_src and "kill(-pid" in script_runner_src,
      "ScriptRunner no longer isolates and terminates the full process group on timeout",
      "background children spawned by timed-out shell scripts survive and pin pipe readers")
release_fn_match = re.search(r"def _release_all_inputs\(self\).*?(?=\n(?:def |class |\Z))", reader_src, re.S)
release_fn_code = "\n".join(
    line for line in (release_fn_match.group(0).splitlines() if release_fn_match else [])
    if not line.lstrip().startswith("#")
)
check(release_fn_match is not None
      and "cancel_all_inputs" in release_fn_code
      and "button_up_name(" not in release_fn_code,
      "RawJoyConReader._release_all_inputs must call cancel_all_inputs, never button_up_name",
      "calling button_up_name during timeout/disconnect cleanup misfires short-press Enter after a failed long-press")
check("on run argv" in window_switcher_src,
      "window_switcher AppleScript fallback no longer parameterizes arguments via on run argv",
      "interpolating window titles or app names into AppleScript allows command injection")

# Plan B (v0.3.0): ensure Swift JoyConProtocol button bit tables match Python's
# authoritative 0x30 mapping tables bit-for-bit.
swift_proto = read("macos", "JoyHarnessNative", "JoyConProtocol.swift")
from src import side_button_reader as _sbr  # noqa: E402
for side_label, array_name, py_table in (
    ("right", "rightButtons", _sbr._RIGHT_BUTTON_BITS),
    ("left", "leftButtons", _sbr._LEFT_BUTTON_BITS),
):
    block = re.search(rf"static let {array_name}: \[ButtonSpec\] = \[(.*?)\]", swift_proto, re.S)
    check(block is not None, f"JoyConProtocol.swift missing {array_name}")
    if block:
        found = {
            m.group(1): (int(m.group(2)), 1 << int(m.group(3)))
            for m in re.finditer(r'name:\s*"([^"]+)",\s*byteIndex:\s*(\d+),\s*mask:\s*1\s*<<\s*(\d+)', block.group(1))
        }
        check(found == py_table,
              f"JoyConProtocol.{array_name} drifted from Python {side_label} button bit table",
              f"swift={found} python={py_table}")

swift_hid = read("macos", "JoyHarnessNative", "NativeJoyConHIDManager.swift")
check("forEachIMUSample" in swift_proto and "warningSettling" in swift_hid and "warningRescue" in swift_hid,
      "v0.3.0 handheld IMU guard lost 180Hz 3-frame sampling or post-buzz settle/rescue window")

# JH-01 regression guard: unregistering IOHIDDeviceRegisterInputReportCallback
# with context=nil leaves the original (callback, context) registered in IOKit's
# CFSet and crashes with EXC_BAD_ACCESS 100ms after sleep.
forbid(swift_hid, "nil, nil)",
       "NativeJoyConHIDManager passes context=nil when unregistering an IOKit callback (JH-01 UAF)")
check("HIDInputCallbackBridge" in swift_hid and "unregisterInputReportCallback(" in swift_hid,
      "NativeJoyConHIDManager lost permanent HIDInputCallbackBridge / centralized unregister guard (JH-01)")
check("AXManualAccessibility" in input_focus and "kAXSearchFieldSubrole" in input_focus,
      "InputFocus lost Electron AXManualAccessibility activation or AXSearchField filtering (JH-02)")

# JH-05 regression guards: never enable 0x48 vibration permanently at init, never
# resend 0x30 player lights in periodic keep-alive or IMU awake refresh, and keep
# `keep_alive_enabled` wired into both config/user.json and NativeHIDSettings.
check(isinstance(config.get("keep_alive_enabled"), bool),
      "config/user.json must define boolean keep_alive_enabled (JH-05)")
check('config["keep_alive_enabled"]' in swift_hid and "keepAliveEnabled" in swift_hid,
      "NativeHIDSettings no longer reads keep_alive_enabled from user.json (JH-05)")
init_fn_match = re.search(r"private func sendInitSubcommands\(.*?\n    \}", swift_hid, re.S)
check(init_fn_match is not None
      and "subcmdEnableVibration, payload: [0x01]" not in init_fn_match.group(0)
      and "subcmdEnableVibration, payload: [0x00]" in init_fn_match.group(0),
      "sendInitSubcommands must keep 0x48 vibration disabled by default (JH-05)",
      "leaving 0x48 enabled causes third-party ERM controllers to vibrate on neutral subcommand packets")
ka_fn_match = re.search(r"private func sendKeepAliveIfDue\(.*?\n    \}", swift_hid, re.S)
check(ka_fn_match is not None
      and "subcmdSetPlayerLights" not in ka_fn_match.group(0)
      and "settings.keepAliveEnabled" in ka_fn_match.group(0),
      "sendKeepAliveIfDue must respect keepAliveEnabled and never resend 0x30 player lights (JH-05)")
refresh_fn_match = re.search(r"private func refreshAwakeHostSession\(.*?\n    \}", swift_hid, re.S)
check(refresh_fn_match is not None
      and "subcmdSetPlayerLights" not in refresh_fn_match.group(0)
      and "settings.keepAliveEnabled" in refresh_fn_match.group(0),
      "refreshAwakeHostSession must respect keepAliveEnabled and never resend 0x30 player lights (JH-05)")
check("enableVibrationIfNeeded(" in swift_hid and "disableVibrationIfNeeded(" in swift_hid,
      "JoyConDeviceProcessor lost paired on-demand 0x48 vibration enable/disable guards (JH-05)")

# --------------------------------------------------------------------------
if FAILURES:
    print(f"Native UI contract verification FAILED ({len(FAILURES)} of {CHECKS} checks):")
    for failure in FAILURES:
        print(f"  - {failure}")
    raise SystemExit(1)

print(f"Native UI contract verification passed ({CHECKS} checks).")
