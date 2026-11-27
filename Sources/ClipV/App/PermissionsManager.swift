import AppKit
import ApplicationServices
import Combine
import Foundation
import ServiceManagement

@MainActor
final class PermissionsManager: ObservableObject {
    @Published private(set) var isAccessibilityTrusted: Bool
    @Published private(set) var launchAtLoginEnabled: Bool

    private var pollTimer: Timer?

    init() {
        self.isAccessibilityTrusted = AXIsProcessTrusted()
        self.launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
        if !isAccessibilityTrusted {
            startPollingPermissionState()
        }
    }

    deinit {
        pollTimer?.invalidate()
    }

    func refresh() {
        let trusted = AXIsProcessTrusted()
        if trusted != isAccessibilityTrusted {
            isAccessibilityTrusted = trusted
        }
        if trusted {
            pollTimer?.invalidate()
            pollTimer = nil
        } else if pollTimer == nil {
            startPollingPermissionState()
        }

        let loginEnabled = (SMAppService.mainApp.status == .enabled)
        if loginEnabled != launchAtLoginEnabled {
            launchAtLoginEnabled = loginEnabled
        }
    }

    /// 触发系统辅助功能授权弹窗并打开对应设置页，用户勾选后无需重启应用即可自动生效
    func requestAccessibilityPermission() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        if let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(settingsURL)
        }
    }

    func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            // 未安装在 /Applications 或签名变更时系统可能拒绝注册，回刷真实状态保持界面一致
        }
        refresh()
    }

    private func startPollingPermissionState() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }
}
