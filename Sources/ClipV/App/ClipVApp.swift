import AppKit
import Combine
import Foundation

@main
@MainActor
enum ClipVMain {
    /// NSApplication.delegate 为 weak 引用，Release (-O) 优化下局部变量会在 app.run() 期间被提前释放，必须静态强持有
    private static var retainedDelegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var historyStore: HistoryStore!
    private var monitor: ClipboardMonitor!
    private var permissions: PermissionsManager!
    private var panelController: FloatingPanelController!
    private var hotkeyService: HotkeyService!
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        historyStore = HistoryStore()
        monitor = ClipboardMonitor()
        permissions = PermissionsManager()

        monitor.onCapture = { [weak self] captured in
            guard let self else { return }
            if let saved = self.historyStore.save(captured),
               saved.thumbnailFile == nil,
               let remoteURL = captured.remoteImageURL {
                ClipboardMonitor.resolveRemoteThumbnailAsync(
                    for: saved.id,
                    url: remoteURL,
                    in: self.historyStore
                )
            }
        }
        ClipboardMonitor.backfillMissingThumbnails(in: historyStore)
        let knownHashes = Set(historyStore.items.map(\.contentHash))
        monitor.start(captureCurrentIfNew: true, existingHashes: knownHashes)

        panelController = FloatingPanelController(
            historyStore: historyStore,
            monitor: monitor,
            permissions: permissions
        )

        hotkeyService = HotkeyService { [weak self] in
            self?.panelController.toggle()
        }

        setupStatusBarItem()
        installAccessibilityPrewarmer()
    }

    private func installAccessibilityPrewarmer() {
        CaretLocator.prewarmAccessibilityIfTrusted(for: NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            CaretLocator.prewarmAccessibilityIfTrusted(for: activated)
        }
    }

    private func setupStatusBarItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateStatusBarIcon(isPaused: monitor.isPaused)

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        monitor.$isPaused
            .receive(on: RunLoop.main)
            .sink { [weak self] paused in
                self?.updateStatusBarIcon(isPaused: paused)
            }
            .store(in: &cancellables)
    }

    private func updateStatusBarIcon(isPaused: Bool) {
        guard let button = statusItem.button else { return }
        button.image = Self.makeMenuBarIcon(isPaused: isPaused)
        button.toolTip = isPaused ? "ClipV（已暂停记录）" : "ClipV 剪贴板历史 (⌥V)"
    }

    /// 自绘「方案 B」极简圆角板夹矢量模板图标，自动适配 macOS 深浅色状态栏与 Retina 屏幕
    private static func makeMenuBarIcon(isPaused: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.setStroke()

            let board = NSBezierPath(
                roundedRect: NSRect(x: 3.5, y: 3.8, width: 11.0, height: 11.6),
                xRadius: 2.6,
                yRadius: 2.6
            )
            board.lineWidth = 1.55
            board.stroke()

            let clipTop = NSBezierPath()
            clipTop.move(to: NSPoint(x: 6.6, y: 2.3))
            clipTop.line(to: NSPoint(x: 11.4, y: 2.3))
            clipTop.lineWidth = 1.9
            clipTop.lineCapStyle = .round
            clipTop.stroke()

            if isPaused {
                let pauseBars = NSBezierPath()
                pauseBars.move(to: NSPoint(x: 7.6, y: 7.6))
                pauseBars.line(to: NSPoint(x: 7.6, y: 11.6))
                pauseBars.move(to: NSPoint(x: 10.4, y: 7.6))
                pauseBars.line(to: NSPoint(x: 10.4, y: 11.6))
                pauseBars.lineWidth = 1.5
                pauseBars.lineCapStyle = .round
                pauseBars.stroke()
            } else {
                let lines = NSBezierPath()
                lines.move(to: NSPoint(x: 6.3, y: 8.2))
                lines.line(to: NSPoint(x: 11.7, y: 8.2))
                lines.move(to: NSPoint(x: 6.3, y: 11.4))
                lines.line(to: NSPoint(x: 9.9, y: 11.4))
                lines.lineWidth = 1.45
                lines.lineCapStyle = .round
                lines.stroke()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        permissions.refresh()
        menu.removeAllItems()

        let openItem = NSMenuItem(
            title: "打开剪贴板面板",
            action: #selector(handleTogglePanel),
            keyEquivalent: "v"
        )
        openItem.keyEquivalentModifierMask = [.option]
        openItem.target = self
        menu.addItem(openItem)

        let winVItem = NSMenuItem(
            title: "兼容外接键盘 Win+V 呼出 (^V)",
            action: #selector(handleToggleControlV),
            keyEquivalent: ""
        )
        winVItem.state = hotkeyService.isControlVEnabled ? .on : .off
        winVItem.target = self
        menu.addItem(winVItem)

        menu.addItem(.separator())

        let pauseTitle = monitor.isPaused ? "恢复记录剪贴板" : "暂停记录剪贴板"
        let pauseItem = NSMenuItem(
            title: pauseTitle,
            action: #selector(handleTogglePause),
            keyEquivalent: ""
        )
        pauseItem.state = monitor.isPaused ? .on : .off
        pauseItem.target = self
        menu.addItem(pauseItem)

        let unpinnedCount = historyStore.items.filter { !$0.isPinned }.count
        let clearItem = NSMenuItem(
            title: "清空未置顶历史（\(unpinnedCount) 条）",
            action: unpinnedCount > 0 ? #selector(handleClearUnpinned) : nil,
            keyEquivalent: ""
        )
        clearItem.target = self
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let axTitle = permissions.isAccessibilityTrusted
            ? "辅助功能权限：已开启"
            : "开启辅助功能权限（支持光标跟随与直接粘贴）…"
        let axItem = NSMenuItem(
            title: axTitle,
            action: permissions.isAccessibilityTrusted ? nil : #selector(handleRequestAccessibility),
            keyEquivalent: ""
        )
        axItem.state = permissions.isAccessibilityTrusted ? .on : .off
        axItem.target = self
        menu.addItem(axItem)

        let loginItem = NSMenuItem(
            title: "开机自动启动",
            action: #selector(handleToggleLaunchAtLogin),
            keyEquivalent: ""
        )
        loginItem.state = permissions.launchAtLoginEnabled ? .on : .off
        loginItem.target = self
        menu.addItem(loginItem)

        menu.addItem(.separator())

        let infoItem = NSMenuItem(
            title: "保留策略：最多 50 条 · 7 天自动清理（置顶永久保留）",
            action: nil,
            keyEquivalent: ""
        )
        infoItem.isEnabled = false
        menu.addItem(infoItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "退出 ClipV",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleTogglePanel() {
        panelController.toggle()
    }

    @objc private func handleToggleControlV() {
        hotkeyService.toggleControlV()
    }

    @objc private func handleTogglePause() {
        monitor.isPaused.toggle()
    }

    @objc private func handleClearUnpinned() {
        historyStore.clearUnpinned()
    }

    @objc private func handleRequestAccessibility() {
        permissions.requestAccessibilityPermission()
    }

    @objc private func handleToggleLaunchAtLogin() {
        permissions.toggleLaunchAtLogin()
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
