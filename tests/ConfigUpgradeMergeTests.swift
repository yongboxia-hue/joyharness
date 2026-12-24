import Foundation

// What an upgrade is allowed to do to a config someone has edited.
//
// Until 0.2.0 it replaced the whole file, so a remapped button went to a
// timestamped backup nobody had a reason to look for. These cases pin the rule
// that replaced it: a value the user still shares with the defaults they were
// given moves to the new default; a value they changed stays.

@main
enum ConfigUpgradeMergeTests {
    static var failures: [String] = []
    static var checks = 0

    static func check(_ ok: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
        checks += 1
        if ok {
            print("  ok   \(label)")
        } else {
            let extra = detail()
            print("  FAIL \(label)" + (extra.isEmpty ? "" : "\n       \(extra)"))
            failures.append(label)
        }
    }

    static func json(_ text: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    }

    static func describe(_ value: Any?) -> String {
        guard let value,
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "nil" }
        return text
    }

    static func buttons(_ merged: [String: Any]) -> [String: Any] {
        let profiles = merged["profiles"] as! [String: Any]
        let profile = profiles["single_right"] as! [String: Any]
        let mappings = profile["mappings"] as! [String: Any]
        return mappings["buttons"] as! [String: Any]
    }

    static func withButton(_ config: [String: Any], _ name: String, _ value: Any) -> [String: Any] {
        var config = config
        var profiles = config["profiles"] as! [String: Any]
        var profile = profiles["single_right"] as! [String: Any]
        var mappings = profile["mappings"] as! [String: Any]
        var mapped = mappings["buttons"] as! [String: Any]
        mapped[name] = value
        mappings["buttons"] = mapped
        profile["mappings"] = mappings
        profiles["single_right"] = profile
        config["profiles"] = profiles
        return config
    }

    static func main() {
        let baseline = json("""
        {
          "config_version": 8,
          "idle_sleep_minutes": 10,
          "profiles": { "single_right": { "mappings": { "buttons": {
            "ZR": { "action": "passthrough", "keys": ["fn"] },
            "RStick": { "action": "passthrough", "keys": ["space"] },
            "B": { "action": "passthrough", "keys": ["backspace"] }
          } } } }
        }
        """)

        let incoming = json("""
        {
          "config_version": 9,
          "idle_sleep_minutes": 10,
          "profiles": { "single_right": { "mappings": { "buttons": {
            "ZR": { "action": "passthrough", "keys": ["fn"] },
            "RStick": { "action": "passthrough", "keys": ["ctrl", "x"] },
            "B": { "action": "passthrough", "keys": ["backspace"] },
            "Home": { "action": "passthrough", "keys": ["cmd", "space"] }
          } } } }
        }
        """)

        // Someone who remapped ZR and changed one setting, and left the rest.
        var installed = withButton(baseline, "ZR", ["action": "passthrough", "keys": ["cmd", "shift", "7"]])
        installed["idle_sleep_minutes"] = 30

        let merged = ConfigMerge.merge(installed: installed, incoming: incoming, baseline: baseline)
        let mergedButtons = buttons(merged)

        check(describe(mergedButtons["ZR"]) == describe(["action": "passthrough", "keys": ["cmd", "shift", "7"]]),
              "a button the user remapped is left alone", describe(mergedButtons["ZR"]))
        check(describe(mergedButtons["RStick"]) == describe(["action": "passthrough", "keys": ["ctrl", "x"]]),
              "a button the user never touched takes the new default", describe(mergedButtons["RStick"]))
        check(mergedButtons["Home"] != nil, "a button the new defaults add is added")
        check((merged["idle_sleep_minutes"] as? Int) == 30,
              "a setting the user changed is left alone", describe(merged["idle_sleep_minutes"]))
        check((merged["config_version"] as? Int) == 9,
              "config_version always takes the new value", describe(merged["config_version"]))

        // An install from before any baseline was recorded. Nothing can be
        // shown to be untouched, so nothing may be overwritten.
        let blind = buttons(ConfigMerge.merge(installed: installed, incoming: incoming, baseline: incoming))
        check(describe(blind["ZR"]) == describe(["action": "passthrough", "keys": ["cmd", "shift", "7"]]),
              "without a baseline, the user's mapping still survives", describe(blind["ZR"]))
        check(describe(blind["RStick"]) == describe(["action": "passthrough", "keys": ["space"]]),
              "without a baseline, even an untouched-looking mapping is kept", describe(blind["RStick"]))
        check(blind["Home"] != nil, "without a baseline, new buttons are still added")

        // A mapping this build no longer ships belongs to whoever still uses it.
        let dropped = withButton(baseline, "Capture", ["action": "passthrough", "keys": ["cmd", "5"]])
        let kept = buttons(ConfigMerge.merge(installed: dropped, incoming: incoming, baseline: baseline))
        check(kept["Capture"] != nil, "a button the new defaults do not mention is kept")

        // User-created custom scripts survive upgrades to newer config versions.
        var withScripts = installed
        withScripts["scripts"] = [
            "pick_elem": ["name": "选元素", "kind": "applescript", "content": "return 1", "timeout_seconds": 5]
        ]
        var incomingWithScripts = incoming
        incomingWithScripts["scripts"] = [:]
        incomingWithScripts["idle_sleep_imu_enabled"] = true
        incomingWithScripts["idle_sleep_buzz_enabled"] = true
        incomingWithScripts["keep_alive_enabled"] = true
        let mergedScripts = ConfigMerge.merge(installed: withScripts, incoming: incomingWithScripts, baseline: baseline)
        let savedScripts = mergedScripts["scripts"] as? [String: Any]
        check(savedScripts?["pick_elem"] != nil, "user custom scripts survive a config upgrade")
        check((mergedScripts["idle_sleep_imu_enabled"] as? Bool) == true, "new sleep IMU default is added on upgrade")
        check((mergedScripts["idle_sleep_buzz_enabled"] as? Bool) == true, "new sleep buzz default is added on upgrade")
        check((mergedScripts["keep_alive_enabled"] as? Bool) == true, "new keep_alive_enabled default is added on upgrade")

        // Switching a button's action type (e.g. short_long -> passthrough) must
        // stay atomic instead of producing a hybrid dict with stray short/long keys.
        let splitBaseline = withButton(baseline, "A", [
            "action": "short_long",
            "short": ["keys": ["enter"]],
            "long": ["keys": ["shift", "enter"]]
        ])
        let splitIncoming = withButton(incoming, "A", [
            "action": "short_long",
            "short": ["keys": ["enter"]],
            "long": ["keys": ["cmd", "enter"]]
        ])
        let userSimplifiedA = withButton(splitBaseline, "A", ["action": "passthrough", "keys": ["space"]])
        let mergedA = buttons(ConfigMerge.merge(installed: userSimplifiedA, incoming: splitIncoming, baseline: splitBaseline))["A"] as? [String: Any]
        check(mergedA?["action"] as? String == "passthrough" && mergedA?["short"] == nil && mergedA?["long"] == nil,
              "changing action type stays atomic with no stray gesture slots", describe(mergedA))

        // Removing an optional slot from multi_trigger must not resurrect on upgrade.
        let mtBaseline = withButton(baseline, "SL", [
            "action": "multi_trigger",
            "tap": ["keys": ["cmd", "l"]],
            "double": ["keys": ["cmd", "shift", "l"]],
            "hold": ["keys": ["cmd", "k"]]
        ])
        let mtIncoming = withButton(incoming, "SL", [
            "action": "multi_trigger",
            "tap": ["keys": ["cmd", "l"]],
            "double": ["keys": ["cmd", "shift", "l"]],
            "hold": ["keys": ["cmd", "p"]]
        ])
        let userDroppedDouble = withButton(mtBaseline, "SL", [
            "action": "multi_trigger",
            "tap": ["keys": ["cmd", "l"]],
            "hold": ["keys": ["cmd", "k"]]
        ])
        let mergedSL = buttons(ConfigMerge.merge(installed: userDroppedDouble, incoming: mtIncoming, baseline: mtBaseline))["SL"] as? [String: Any]
        check(mergedSL?["double"] == nil, "deleted optional multi_trigger slot is not resurrected", describe(mergedSL))

        // Seeded property checks: 100 random user edit sets preserve every edit and are idempotent.
        var rng: UInt64 = 0x2026120955AA1122
        func nextBit() -> Bool {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return ((rng >> 40) & 1) == 1
        }
        let keysToFuzz = ["ZR", "RStick", "B"]
        var propOK = true
        for round in 0..<100 {
            var inst = baseline
            var edited: [String: [String: Any]] = [:]
            for name in keysToFuzz where nextBit() {
                let custom: [String: Any] = nextBit()
                    ? ["action": "passthrough", "keys": ["f\((round % 12) + 1)"]]
                    : ["action": "disabled"]
                inst = withButton(inst, name, custom)
                edited[name] = custom
            }
            let first = ConfigMerge.merge(installed: inst, incoming: incoming, baseline: baseline)
            let second = ConfigMerge.merge(installed: first, incoming: incoming, baseline: incoming)
            if describe(first) != describe(second) { propOK = false; break }
            let outBtns = buttons(first)
            for (name, val) in edited {
                if describe(outBtns[name]) != describe(val) { propOK = false; break }
            }
            for name in keysToFuzz where edited[name] == nil {
                if describe(outBtns[name]) != describe(buttons(incoming)[name]) { propOK = false; break }
            }
            if !propOK { break }
        }
        check(propOK, "100 randomized three-way merges preserve user edits, upgrade untouched keys, and are idempotent")

        print("")
        if failures.isEmpty {
            print("Config upgrade merge tests passed (\(checks) checks).")
            exit(0)
        }
        print("Config upgrade merge FAILED (\(failures.count) of \(checks)).")
        exit(1)
    }
}
