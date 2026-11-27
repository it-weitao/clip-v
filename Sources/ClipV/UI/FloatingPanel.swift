import AppKit
import Combine
import SwiftUI

/// 不抢夺原窗口激活态的悬浮面板，确保全屏空间可用且原输入框焦点不闪烁
final class NonActivatingPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        // nonactivatingPanel 打开时宿主应用并非活跃态，必须关闭 hidesOnDeactivate 否则面板会立即自隐
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PanelViewModel: ObservableObject {
    @Published var searchQuery: String = "" {
        didSet {
            reconcileSelection()
        }
    }
    @Published var selectedID: String?
    @Published var hoveredID: String?
    @Published var focusTrigger: Int = 0
    @Published var confirmClearPending: Bool = false
    @Published var presentationDate: Date = .now

    let historyStore: HistoryStore
    let monitor: ClipboardMonitor
    let permissions: PermissionsManager

    var onPasteItem: ((HistoryItem, Bool) -> Void)?

    private var cancellables = Set<AnyCancellable>()
    private var resetConfirmTask: Task<Void, Never>?

    init(
        historyStore: HistoryStore,
        monitor: ClipboardMonitor,
        permissions: PermissionsManager
    ) {
        self.historyStore = historyStore
        self.monitor = monitor
        self.permissions = permissions

        historyStore.$items
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reconcileSelection()
            }
            .store(in: &cancellables)
    }

    var filteredItems: [HistoryItem] {
        historyStore.items.filter { $0.matches(query: searchQuery) }
    }

    var unpinnedCount: Int {
        historyStore.items.filter { !$0.isPinned }.count
    }

    func prepareForPresentation() {
        permissions.refresh()
        presentationDate = .now
        confirmClearPending = false
        hoveredID = nil
        searchQuery = ""
        selectedID = historyStore.items.first?.id
        focusTrigger &+= 1
    }

    func reconcileSelection() {
        let current = filteredItems
        guard !current.isEmpty else {
            selectedID = nil
            return
        }
        if let selectedID, current.contains(where: { $0.id == selectedID }) {
            return
        }
        selectedID = current.first?.id
    }

    func moveSelection(delta: Int) {
        let current = filteredItems
        guard !current.isEmpty else { return }
        guard let selectedID,
              let idx = current.firstIndex(where: { $0.id == selectedID })
        else {
            self.selectedID = current.first?.id
            return
        }
        let nextIndex = max(0, min(current.count - 1, idx + delta))
        self.selectedID = current[nextIndex].id
    }

    func pasteSelected(plainTextOnly: Bool) {
        let current = filteredItems
        guard !current.isEmpty else { return }
        let item = current.first { $0.id == selectedID } ?? current[0]
        onPasteItem?(item, plainTextOnly)
    }

    func pasteAtIndex(_ index: Int, plainTextOnly: Bool) {
        let current = filteredItems
        guard index >= 0, index < current.count else { return }
        onPasteItem?(current[index], plainTextOnly)
    }

    func togglePinSelected() {
        guard let selectedID else { return }
        historyStore.togglePin(id: selectedID)
    }

    func deleteSelected() {
        let current = filteredItems
        guard let selectedID,
              let idx = current.firstIndex(where: { $0.id == selectedID })
        else {
            return
        }
        // 删除前预先把高亮移到相邻项，避免连续按 Cmd+Delete 清理时焦点跳回列表顶部
        let nextSelection: String?
        if idx + 1 < current.count {
            nextSelection = current[idx + 1].id
        } else if idx > 0 {
            nextSelection = current[idx - 1].id
        } else {
            nextSelection = nil
        }
        self.selectedID = nextSelection
        historyStore.delete(id: selectedID)
    }

    func handleClearButtonTap() {
        if confirmClearPending {
            resetConfirmTask?.cancel()
            confirmClearPending = false
            historyStore.clearUnpinned()
            reconcileSelection()
        } else {
            confirmClearPending = true
            resetConfirmTask?.cancel()
            resetConfirmTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { return }
                self?.confirmClearPending = false
            }
        }
    }
}

@MainActor
final class FloatingPanelController {
    static let panelSize = NSSize(width: 440, height: 500)

    /// 主键盘数字键 1...9 的硬件键码映射（对应 Cmd + 1~9 快速粘贴）
    private static let numberKeyCodeToIndex: [UInt16: Int] = [
        18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7, 25: 8
    ]

    private let panel: NonActivatingPanel
    private let viewModel: PanelViewModel
    private let historyStore: HistoryStore
    private let monitor: ClipboardMonitor

    private weak var targetApp: NSRunningApplication?
    private var lastShownUptime: TimeInterval = 0
    private var localKeyMonitor: Any?
    private var globalMouseMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?

    init(
        historyStore: HistoryStore,
        monitor: ClipboardMonitor,
        permissions: PermissionsManager
    ) {
        self.historyStore = historyStore
        self.monitor = monitor
        let vm = PanelViewModel(
            historyStore: historyStore,
            monitor: monitor,
            permissions: permissions
        )
        self.viewModel = vm

        let rect = NSRect(origin: .zero, size: Self.panelSize)
        let panel = NonActivatingPanel(contentRect: rect)
        self.panel = panel

        vm.onPasteItem = { [weak self] item, plainTextOnly in
            self?.executePaste(item: item, plainTextOnly: plainTextOnly)
        }

        let rootView = HistoryPanelView(
            viewModel: vm,
            onClose: { [weak self] in self?.dismiss() }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = rect
        panel.contentView = hostingView

        installEventMonitors()
    }

    deinit {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    var isVisible: Bool {
        panel.isVisible
    }

    func toggle() {
        if panel.isVisible {
            dismiss()
        } else {
            show()
        }
    }

    func show() {
        lastShownUptime = ProcessInfo.processInfo.systemUptime
        let currentFrontmost = NSWorkspace.shared.frontmostApplication
        if currentFrontmost?.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetApp = currentFrontmost
        }

        viewModel.prepareForPresentation()
        let frame = CaretLocator.computePanelFrame(
            panelSize: Self.panelSize,
            targetApp: targetApp
        )
        panel.setFrame(frame, display: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
    }

    private func executePaste(item: HistoryItem, plainTextOnly: Bool) {
        _ = PasteService.performPaste(
            item: item,
            plainTextOnly: plainTextOnly,
            targetApp: targetApp,
            historyStore: historyStore,
            monitor: monitor,
            dismissPanel: { [weak self] in
                self?.dismiss()
            }
        )
    }

    private func installEventMonitors() {
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.panel.isVisible else { return }
                let mouseLocation = NSEvent.mouseLocation
                if !NSMouseInRect(mouseLocation, self.panel.frame, false) {
                    self.dismiss()
                }
            }
        }

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                guard let self, self.panel.isVisible else { return }
                guard activated?.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
                // 从状态栏菜单点击打开面板时，菜单收起会延后触发原窗口重新激活通知，需忽略该瞬态事件并补齐 targetApp
                if ProcessInfo.processInfo.systemUptime - self.lastShownUptime < 0.25 {
                    self.targetApp = activated
                    return
                }
                self.dismiss()
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            if self.handleKeyDown(event) {
                return nil
            }
            return event
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        // 中文拼音等输入法处于候选词组合态（markedText）时，必须放行回车/方向键/数字键给输入法选词
        if let textView = panel.firstResponder as? NSTextView, textView.hasMarkedText() {
            return false
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCommand = flags.contains(.command)
        let hasShift = flags.contains(.shift)

        if hasCommand {
            if let index = Self.numberKeyCodeToIndex[event.keyCode] {
                viewModel.pasteAtIndex(index, plainTextOnly: hasShift)
                return true
            }
            // Cmd + P 置顶/取消置顶
            if event.keyCode == 35 {
                viewModel.togglePinSelected()
                return true
            }
            // Cmd + Delete / ForwardDelete 删除单条
            if event.keyCode == 51 || event.keyCode == 117 {
                viewModel.deleteSelected()
                return true
            }
            // 无主菜单栏的 LSUIElement 面板需显式转发搜索框常用编辑快捷键（全选/复制/粘贴/剪切/撤销）
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a":
                return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            case "c":
                return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
            case "v":
                return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
            case "x":
                return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
            case "z":
                if hasShift {
                    return NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
                }
                return NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
            default:
                return false
            }
        }

        switch event.keyCode {
        case 53: // Esc
            dismiss()
            return true
        case 126: // Up Arrow
            viewModel.moveSelection(delta: -1)
            return true
        case 125: // Down Arrow
            viewModel.moveSelection(delta: 1)
            return true
        case 36, 76: // Return / Keypad Enter
            viewModel.pasteSelected(plainTextOnly: hasShift)
            return true
        default:
            return false
        }
    }
}
