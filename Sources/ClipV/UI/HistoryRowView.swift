import AppKit
import SwiftUI

struct HistoryRowView: View {
    let item: HistoryItem
    let shortcutIndex: Int?
    let isSelected: Bool
    let isHovered: Bool
    let thumbnail: NSImage?
    let now: Date
    let onHoverChange: (_ hovering: Bool) -> Void
    let onSelectAndPaste: (_ plainTextOnly: Bool) -> Void
    let onTogglePin: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            contentSection
                .frame(maxWidth: .infinity, alignment: .leading)

            if item.kind == .mixed {
                mixedThumbnailBadge
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(cardBackground)
        .overlay(cardBorder)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onHover { hovering in
            onHoverChange(hovering)
        }
        .onTapGesture {
            let shiftPressed = NSEvent.modifierFlags.contains(.shift)
            onSelectAndPaste(shiftPressed)
        }
    }

    @ViewBuilder
    private var contentSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch item.kind {
            case .text:
                Text(item.previewText)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

            case .image:
                imageContent

            case .mixed:
                Text(item.previewText)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            metadataFooter
        }
    }

    @ViewBuilder
    private var imageContent: some View {
        if let thumbnail {
            Image(nsImage: thumbnail)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 88, alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        } else {
            HStack(spacing: 6) {
                Image(systemName: "photo")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                Text("图片内容")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private var mixedThumbnailBadge: some View {
        if let thumbnail {
            Image(nsImage: thumbnail)
                .resizable()
                .scaledToFill()
                .frame(width: 68, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.primary.opacity(0.1), lineWidth: 0.5)
                )
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 68, height: 50)
        }
    }

    private var metadataFooter: some View {
        HStack(spacing: 6) {
            if item.isPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.orange)
            }

            if item.kind == .mixed {
                Text("图文")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.blue.opacity(0.12), in: Capsule())
            }

            Text(metaDescription)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            if isHovered || isSelected {
                actionButtons
            } else if let shortcutIndex, shortcutIndex < 9 {
                Text("⌘\(shortcutIndex + 1)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 4) {
            if item.canPastePlainText && item.kind == .mixed {
                rowIconButton(
                    systemName: "text.alignleft",
                    help: "仅粘贴纯文本 (⇧↩)",
                    tint: .secondary
                ) {
                    onSelectAndPaste(true)
                }
            }

            rowIconButton(
                systemName: item.isPinned ? "pin.slash.fill" : "pin",
                help: item.isPinned ? "取消置顶 (⌘P)" : "置顶该条 (⌘P)",
                tint: item.isPinned ? .orange : .secondary
            ) {
                onTogglePin()
            }

            rowIconButton(
                systemName: "trash",
                help: "删除 (⌘⌫)",
                tint: .secondary
            ) {
                onDelete()
            }
        }
    }

    private func rowIconButton(
        systemName: String,
        help: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 20, height: 18)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var metaDescription: String {
        let timeStr = Self.relativeTimeString(from: item.createdAt, now: now)
        switch item.kind {
        case .text:
            return "\(item.characterCount) 字符 · \(timeStr)"
        case .image:
            if let dims = item.imageDimensionsText {
                return "图片 \(dims) · \(timeStr)"
            }
            return "图片 · \(timeStr)"
        case .mixed:
            return "\(item.characterCount) 字符 · \(timeStr)"
        }
    }

    private var cardBackground: some View {
        Group {
            if isSelected {
                Color.accentColor.opacity(0.16)
            } else if isHovered {
                Color.primary.opacity(0.065)
            } else {
                Color.primary.opacity(0.035)
            }
        }
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .stroke(
                isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.06),
                lineWidth: isSelected ? 1.2 : 0.6
            )
    }

    private static func relativeTimeString(from timestamp: TimeInterval, now: Date) -> String {
        let delta = max(0, Int(now.timeIntervalSince1970 - timestamp))
        if delta < 15 {
            return "刚刚"
        } else if delta < 60 {
            return "\(delta)秒前"
        } else if delta < 3600 {
            return "\(delta / 60)分钟前"
        } else if delta < 86_400 {
            return "\(delta / 3600)小时前"
        } else {
            return "\(delta / 86_400)天前"
        }
    }
}
