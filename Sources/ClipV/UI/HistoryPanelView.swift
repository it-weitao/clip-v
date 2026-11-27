import AppKit
import SwiftUI

/// 显式锁定 .active 状态的毛玻璃背景，防止 nonactivatingPanel 因宿主应用未激活而退化为灰底
struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.state = .active
    }
}

/// 原生 NSTextField 封装，解决 SwiftUI @FocusState 在无激活态面板中偶发无法自动聚焦的问题
struct PanelSearchTextField: NSViewRepresentable {
    @Binding var text: String
    let focusTrigger: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = "搜索剪贴板历史..."
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13.5)
        field.delegate = context.coordinator
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            DispatchQueue.main.async {
                guard let window = nsView.window else { return }
                window.makeFirstResponder(nsView)
                nsView.currentEditor()?.selectedRange = NSRange(location: nsView.stringValue.count, length: 0)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        @Binding var text: String
        var lastFocusTrigger: Int = -1

        init(text: Binding<String>) {
            _text = text
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            text = field.stringValue
        }
    }
}

struct HistoryPanelView: View {
    @ObservedObject var viewModel: PanelViewModel
    @ObservedObject private var historyStore: HistoryStore
    @ObservedObject private var monitor: ClipboardMonitor
    @ObservedObject private var permissions: PermissionsManager
    let onClose: () -> Void

    init(viewModel: PanelViewModel, onClose: @escaping () -> Void) {
        self.viewModel = viewModel
        self.historyStore = viewModel.historyStore
        self.monitor = viewModel.monitor
        self.permissions = viewModel.permissions
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
            searchHeader
            Divider().opacity(0.5)

            if !permissions.isAccessibilityTrusted {
                accessibilityBanner
                Divider().opacity(0.5)
            }

            if monitor.isPaused {
                pausedBanner
                Divider().opacity(0.5)
            }

            listBody(now: viewModel.presentationDate)

            Divider().opacity(0.5)
            footerBar
        }
        .frame(width: FloatingPanelController.panelSize.width, height: FloatingPanelController.panelSize.height)
        .background(VisualEffectBackground())
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(Color.primary.opacity(0.14), lineWidth: 0.8)
        )
    }

    private var searchHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.secondary)

            PanelSearchTextField(
                text: $viewModel.searchQuery,
                focusTrigger: viewModel.focusTrigger
            )
            .frame(height: 22)

            if !viewModel.searchQuery.isEmpty {
                Button {
                    viewModel.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Text("\(viewModel.filteredItems.count)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.07), in: Capsule())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var accessibilityBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.tap.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)

            Text("未开启辅助功能：选中后需手动按 ⌘V")
                .font(.system(size: 11.5))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                permissions.requestAccessibilityPermission()
            } label: {
                Text("开启直接粘贴")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.09))
    }

    private var pausedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.yellow)
            Text("剪贴板记录已暂停")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
            Button("恢复记录") {
                monitor.isPaused = false
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.accentColor)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.yellow.opacity(0.08))
    }

    @ViewBuilder
    private func listBody(now: Date) -> some View {
        let items = viewModel.filteredItems
        if items.isEmpty {
            emptyStateView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 6) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            HistoryRowView(
                                item: item,
                                shortcutIndex: index < 9 ? index : nil,
                                isSelected: viewModel.selectedID == item.id,
                                isHovered: viewModel.hoveredID == item.id,
                                thumbnail: historyStore.thumbnailImage(for: item),
                                now: now,
                                onHoverChange: { hovering in
                                    if hovering {
                                        viewModel.hoveredID = item.id
                                    } else if viewModel.hoveredID == item.id {
                                        viewModel.hoveredID = nil
                                    }
                                },
                                onSelectAndPaste: { plainOnly in
                                    viewModel.selectedID = item.id
                                    viewModel.onPasteItem?(item, plainOnly)
                                },
                                onTogglePin: {
                                    historyStore.togglePin(id: item.id)
                                },
                                onDelete: {
                                    viewModel.selectedID = item.id
                                    viewModel.deleteSelected()
                                }
                            )
                            .id(item.id)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .onChange(of: viewModel.selectedID) { _, newID in
                    guard let newID else { return }
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(newID, anchor: nil)
                    }
                }
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Image(systemName: viewModel.searchQuery.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)

            if viewModel.searchQuery.isEmpty {
                Text("暂无剪贴板历史")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("复制文字、图片或图文混排内容后按 ⌥V 快速粘贴")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
            } else {
                Text("未找到匹配的剪贴板内容")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                shortcutHint(key: "↩", label: "粘贴")
                shortcutHint(key: "⇧↩", label: "纯文本")
                shortcutHint(key: "⌘P", label: "置顶")
                shortcutHint(key: "⌘⌫", label: "删除")
            }

            Spacer(minLength: 4)

            if viewModel.unpinnedCount > 0 {
                Button {
                    viewModel.handleClearButtonTap()
                } label: {
                    Text(viewModel.confirmClearPending ? "确认清空?" : "清空")
                        .font(.system(size: 11, weight: viewModel.confirmClearPending ? .semibold : .regular))
                        .foregroundStyle(viewModel.confirmClearPending ? .red : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            viewModel.confirmClearPending
                                ? Color.red.opacity(0.12)
                                : Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func shortcutHint(key: String, label: String) -> some View {
        HStack(spacing: 3) {
            Text(key)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        }
    }
}
