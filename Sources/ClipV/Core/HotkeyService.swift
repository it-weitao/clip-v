import Carbon
import Foundation

/// 使用 Carbon RegisterEventHotKey 在系统事件层拦截呼出热键：
/// 1) Option + V (Mac 自带键盘，拦截同时避免打出默认字符 "√")
/// 2) Control + V (兼容外接 Windows 键盘将物理 Win 键映射为 Control 时的 Win + V)
@MainActor
final class HotkeyService {
    private static let hotKeySignature: OSType = 0x434C5056 // 'CLPV'
    private static let optionVIdentifier: UInt32 = 1
    private static let controlVIdentifier: UInt32 = 2
    private static let controlVDefaultsKey = "enableControlVHotkey"

    private var optionVHotKeyRef: EventHotKeyRef?
    private var controlVHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let onTrigger: @MainActor () -> Void

    private(set) var isControlVEnabled: Bool

    init(onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
        if UserDefaults.standard.object(forKey: Self.controlVDefaultsKey) == nil {
            UserDefaults.standard.set(true, forKey: Self.controlVDefaultsKey)
        }
        self.isControlVEnabled = UserDefaults.standard.bool(forKey: Self.controlVDefaultsKey)

        installCarbonHandler()
        registerOptionV()
        if isControlVEnabled {
            registerControlV()
        }
    }

    deinit {
        if let optionVHotKeyRef {
            UnregisterEventHotKey(optionVHotKeyRef)
        }
        if let controlVHotKeyRef {
            UnregisterEventHotKey(controlVHotKeyRef)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    func toggleControlV() {
        setControlVEnabled(!isControlVEnabled)
    }

    func setControlVEnabled(_ enabled: Bool) {
        guard enabled != isControlVEnabled else { return }
        isControlVEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.controlVDefaultsKey)
        if enabled {
            registerControlV()
        } else if let controlVHotKeyRef {
            UnregisterEventHotKey(controlVHotKeyRef)
            self.controlVHotKeyRef = nil
        }
    }

    private func installCarbonHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr,
                  hotKeyID.signature == HotkeyService.hotKeySignature,
                  (hotKeyID.id == HotkeyService.optionVIdentifier || hotKeyID.id == HotkeyService.controlVIdentifier)
            else {
                return OSStatus(eventNotHandledErr)
            }

            let service = Unmanaged<HotkeyService>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in
                service.onTrigger()
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
    }

    private func registerOptionV() {
        guard optionVHotKeyRef == nil else { return }
        let hotKeyID = EventHotKeyID(
            signature: Self.hotKeySignature,
            id: Self.optionVIdentifier
        )
        RegisterEventHotKey(
            UInt32(kVK_ANSI_V),
            UInt32(optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &optionVHotKeyRef
        )
    }

    private func registerControlV() {
        guard controlVHotKeyRef == nil else { return }
        let hotKeyID = EventHotKeyID(
            signature: Self.hotKeySignature,
            id: Self.controlVIdentifier
        )
        RegisterEventHotKey(
            UInt32(kVK_ANSI_V),
            UInt32(controlKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &controlVHotKeyRef
        )
    }
}
