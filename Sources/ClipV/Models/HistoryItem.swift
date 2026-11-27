import Foundation

enum HistoryItemKind: String, Codable, Equatable, Sendable {
    case text
    case image
    case mixed
}

/// 单次复制的完整多通道快照，对应 NSPasteboard.general.pasteboardItems 的无损镜像
struct ClipVPayload: Codable, Sendable {
    struct ItemEntry: Codable, Sendable {
        /// 保持复制时的原始 UTI 顺序；回写时若打乱顺序，部分目标应用会优先匹配降级纯文本而丢失富媒体
        let representations: [Representation]
    }

    struct Representation: Codable, Sendable {
        let uti: String
        let data: Data
    }

    let items: [ItemEntry]

    var totalBytes: Int {
        items.reduce(0) { acc, item in
            acc + item.representations.reduce(0) { $0 + $1.data.count }
        }
    }
}

struct HistoryItem: Identifiable, Equatable, Sendable {
    let id: String
    let kind: HistoryItemKind
    let plainText: String?
    let imageWidth: Int?
    let imageHeight: Int?
    let thumbnailFile: String?
    let payloadFile: String
    let payloadSize: Int
    let sourceBundleID: String?
    let contentHash: String
    var isPinned: Bool
    var createdAt: TimeInterval

    /// 压缩首尾空行并折叠连续空行，避免多空行代码或网页复制文本在 3 行卡片中只看到空白
    var previewText: String {
        guard let raw = plainText else { return "" }
        let nonEmptyLines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) == "" ? "" : $0 }
        let trimmed = nonEmptyLines
            .drop(while: { $0.isEmpty })
            .reversed()
            .drop(while: { $0.isEmpty })
            .reversed()

        var collapsed: [String] = []
        var previousBlank = false
        for line in trimmed {
            if line.isEmpty {
                if !previousBlank {
                    collapsed.append("")
                }
                previousBlank = true
            } else {
                collapsed.append(line)
                previousBlank = false
            }
        }
        return collapsed.joined(separator: "\n")
    }

    var characterCount: Int {
        plainText?.count ?? 0
    }

    var imageDimensionsText: String? {
        guard let width = imageWidth, let height = imageHeight, width > 0, height > 0 else {
            return nil
        }
        return "\(width) × \(height)"
    }

    var canPastePlainText: Bool {
        guard let text = plainText else { return false }
        return !text.isEmpty
    }

    func matches(query: String) -> Bool {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return true }
        guard let plainText, !plainText.isEmpty else { return false }
        return plainText.localizedStandardContains(trimmedQuery)
    }
}

/// 准备入库的剪贴板捕获快照
struct CapturedClipboardEntry: Sendable {
    let kind: HistoryItemKind
    let plainText: String?
    let imageWidth: Int?
    let imageHeight: Int?
    let thumbnailPNGData: Data?
    let remoteImageURL: URL?
    let payload: ClipVPayload
    let sourceBundleID: String?
    let contentHash: String
}
