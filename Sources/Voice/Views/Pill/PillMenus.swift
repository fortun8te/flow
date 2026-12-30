import SwiftUI
import AppKit

// MARK: - Menus the pill opens (native menus at the pointer)

/// The wand's polish levels, in menu order.
enum IdleWandMenu {
    struct Item: Equatable {
        let level: String
        let label: String
    }

    static let items: [Item] = [
        Item(level: "light", label: "Spell"),
        Item(level: "medium", label: "Grammar"),
        Item(level: "heavy", label: "Rewrite")
    ]
}

/// "Select microphone": the inputs as a native menu at the pointer.
@MainActor
enum FlowMicrophoneMenu {
    private final class Target: NSObject {
        @objc func choose(_ sender: NSMenuItem) {
            let uid = sender.representedObject as? String ?? ""
            if uid.isEmpty { UserDefaults.standard.removeObject(forKey: MicrophonePreference.key) }
            else { UserDefaults.standard.set(uid, forKey: MicrophonePreference.key) }
        }
    }
    private static let target = Target()
    static func show() {
        let menu = NSMenu()
        let chosen = UserDefaults.standard.string(forKey: MicrophonePreference.key) ?? ""
        let all = MicrophonePreference.inputs()
        let automatic = MicrophonePreference.resolve(preferredUID: "", priorityUIDs: MicrophonePreference.savedPriorityUIDs(),
            inputs: all, defaultDeviceID: MicrophonePreference.defaultDeviceID())
        menu.addItem(.sectionHeader(title: "Microphone"))
        let using = all.first { $0.deviceID == automatic }.map { " (\($0.name))" } ?? ""
        let auto = NSMenuItem(title: "Automatic" + using, action: #selector(Target.choose(_:)), keyEquivalent: "")
        auto.target = target; auto.representedObject = ""; auto.state = chosen.isEmpty ? .on : .off
        menu.addItem(auto)
        menu.addItem(.separator())
        for input in MicrophonePreference.choices(all, chosen: chosen) {
            let item = NSMenuItem(title: input.name, action: #selector(Target.choose(_:)), keyEquivalent: "")
            item.target = target; item.representedObject = input.uid; item.state = input.uid == chosen ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

/// The wand's levels as a native menu at the pointer.
@MainActor
enum FlowPolishMenu {
    private final class Target: NSObject {
        let pick: (String) -> Void
        init(pick: @escaping (String) -> Void) { self.pick = pick }
        @objc func choose(_ sender: NSMenuItem) {
            if let level = sender.representedObject as? String { pick(level) }
        }
    }
    private static var live: Target?

    static func show(current: String, pick: @escaping (String) -> Void) {
        let target = Target(pick: pick)
        live = target
        let menu = NSMenu()
        for item in IdleWandMenu.items {
            let entry = NSMenuItem(title: item.label, action: #selector(Target.choose(_:)), keyEquivalent: "")
            entry.target = target
            entry.representedObject = item.level
            entry.state = item.level == current ? .on : .off
            menu.addItem(entry)
        }
        PillMenuState.whileOpen { menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }
    }
}

/// While a menu from the bar is open, the bar stays open and its tooltips stay hidden.
@MainActor
enum PillMenuState {
    static func whileOpen(_ run: () -> Void) {
        NotificationCenter.default.post(name: Notification.Name("flow.pillMenu"), object: nil, userInfo: ["open": true])
        run()
        NotificationCenter.default.post(name: Notification.Name("flow.pillMenu"), object: nil, userInfo: ["open": false])
    }
}
