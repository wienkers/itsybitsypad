import Cocoa
import Carbon.HIToolbox

class HotkeyManager {
    static let shared = HotkeyManager()

    private var hotkeyRef: EventHotKeyRef?
    private static let hotkey = EventHotKeyID(signature: OSType(0x4E50_4144), id: 1) // "NPAD"

    // Multi-tap tracking (double-tap by default; see modifierTapCount)
    private var modifierPressTimestamps: [String: [Date]] = [:]
    private var localEventMonitor: Any?
    private var keyDownMonitor: Any?

    private init() {
        installCarbonHandler()
        installTripleTapMonitor()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsChanged),
            name: .settingsChanged,
            object: nil
        )
    }

    @objc private func settingsChanged() {
        register()
    }

    // MARK: - Carbon hotkeys

    private func installCarbonHandler() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))

        InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, event, _) -> OSStatus in
                var hotkeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotkeyID
                )
                guard status == noErr else { return status }
                guard hotkeyID.signature == HotkeyManager.hotkey.signature,
                      hotkeyID.id == HotkeyManager.hotkey.id else { return OSStatus(eventNotHandledErr) }

                DispatchQueue.main.async {
                    (NSApp.delegate as? AppDelegate)?.toggleWindow()
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            nil
        )
    }

    func register() {
        unregister()
        guard let keys = SettingsStore.shared.shortcutKeys, !keys.isTripleTap else { return }

        var ref: EventHotKeyRef?

        let modifiers = carbonModifiers(from: NSEvent.ModifierFlags(rawValue: keys.modifiers))

        let status = RegisterEventHotKey(
            UInt32(keys.keyCode),
            modifiers,
            Self.hotkey,
            GetApplicationEventTarget(),
            0,
            &ref
        )

        if status == noErr {
            hotkeyRef = ref
        }
    }

    private func unregister() {
        if let ref = hotkeyRef {
            UnregisterEventHotKey(ref)
            hotkeyRef = nil
        }
    }

    private func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var modifiers: UInt32 = 0
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        return modifiers
    }

    // MARK: - Triple-tap monitor

    private func installTripleTapMonitor() {
        NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }

        // Clean-tap detection: pressing any non-modifier key cancels in-progress taps, so a
        // modifier used as part of a shortcut (e.g. ⌘C then ⌘V) is never read as a double-tap.
        // This is what makes a double-tap of Command safe despite Command being a hot key.
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            self?.modifierPressTimestamps.removeAll()
        }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.modifierPressTimestamps.removeAll()
            return event
        }
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        guard let modifier = ModifierKeyDetection.modifierName(for: event.keyCode, flags: flags) else { return }

        let now = Date()
        var timestamps = modifierPressTimestamps[modifier] ?? []
        timestamps.append(now)
        timestamps = timestamps.filter { now.timeIntervalSince($0) < modifierTapWindow }
        modifierPressTimestamps[modifier] = timestamps

        if timestamps.count >= modifierTapCount {
            modifierPressTimestamps[modifier] = []

            let baseModifier = modifier.replacingOccurrences(of: "left-", with: "").replacingOccurrences(of: "right-", with: "")
            let settings = SettingsStore.shared

            // Check main shortcut
            if let keys = settings.shortcutKeys,
               keys.isTripleTap,
               let tap = keys.tapModifier,
               modifier == tap || baseModifier == tap {
                DispatchQueue.main.async {
                    if let delegate = NSApp.delegate as? AppDelegate {
                        delegate.toggleWindow()
                    }
                }
                return
            }

            // Double-tap Command (hardcoded, after the user-configured shortcuts so those
            // win): focus toggle – if Notepad is focused, hand the keyboard back to the
            // previously-active app while keeping Notepad visible; otherwise refocus Notepad.
            if baseModifier == "command" {
                DispatchQueue.main.async {
                    if let delegate = NSApp.delegate as? AppDelegate {
                        delegate.commandTapAction()
                    }
                }
                return
            }
        }
    }

    deinit {
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = keyDownMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}
