import Carbon.HIToolbox

/// Global hotkey via Carbon RegisterEventHotKey: needs no permission and works while
/// any app is frontmost. Default ⌃⌥M = "look at the last 60 s".
final class Hotkey {
    private var ref: EventHotKeyRef?
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var installed = false

    init?(keyCode: UInt32 = UInt32(kVK_ANSI_M), modifiers: UInt32 = UInt32(controlKey | optionKey), id: UInt32 = 1,
          action: @escaping () -> Void) {
        if !Self.installed {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                Hotkey.handlers[hk.id]?()
                return noErr
            }, 1, &spec, nil, nil)
            Self.installed = true
        }
        Self.handlers[id] = action
        let hkID = EventHotKeyID(signature: OSType(0x6D746764), id: id)   // 'mtgd'
        guard RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref) == noErr else {
            Log.line("kısayol kaydedilemedi (başka uygulama kullanıyor olabilir)")
            return nil
        }
    }
}
