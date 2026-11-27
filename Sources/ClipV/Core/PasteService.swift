import AppKit
import ApplicationServices
import Carbon
import Foundation
import ImageIO

enum PasteOutcome {
    case pastedDirectly
    case copiedOnly
    case failed
}

@MainActor
enum PasteService {
    /// 原生富文本/IM 容器若同时检测到顶层 public.png，会把整次粘贴当成单张图片而丢弃文字，对这类应用保持原始多通道结构
    private static let nativeRichOnlyBundleIDs: Set<String> = [
        "com.alibaba.DingTalkMac",
        "com.tencent.xinWeChat",
        "com.apple.Notes",
        "com.apple.TextEdit",
        "com.apple.mail",
        "com.microsoft.Word",
        "com.apple.iWork.Pages"
    ]

    static func performPaste(
        item: HistoryItem,
        plainTextOnly: Bool,
        targetApp: NSRunningApplication?,
        historyStore: HistoryStore,
        monitor: ClipboardMonitor,
        dismissPanel: () -> Void
    ) -> PasteOutcome {
        let pasteboard = NSPasteboard.general
        let pbItems: [NSPasteboardItem]

        if plainTextOnly, let plain = item.plainText, !plain.isEmpty {
            let pbItem = NSPasteboardItem()
            pbItem.setString(plain, forType: .string)
            pbItem.setData(Data([1]), forType: NSPasteboard.PasteboardType(ClipboardMonitor.internalRestoreUTI))
            pbItems = [pbItem]
        } else {
            guard let payload = historyStore.loadPayload(for: item),
                  !payload.items.isEmpty
            else {
                return .failed
            }
            pbItems = buildPasteboardItems(
                from: payload,
                item: item,
                targetBundleID: targetApp?.bundleIdentifier,
                historyStore: historyStore
            )
        }

        guard !pbItems.isEmpty else { return .failed }

        pasteboard.clearContents()
        guard pasteboard.writeObjects(pbItems) else {
            return .failed
        }

        monitor.recordInternalWrite(changeCount: pasteboard.changeCount)
        historyStore.touch(id: item.id)

        dismissPanel()

        guard AXIsProcessTrusted() else {
            return .copiedOnly
        }

        // 即使 nonactivatingPanel 打开期间 targetApp.isActive 仍为 true，关闭面板后也需显式调用 activate() 让原窗口立即重获 Key Window 焦点
        if let targetApp, !targetApp.isTerminated {
            targetApp.activate()
        }

        // 留出 60ms 让 WindowServer 完成 Key Window 焦点回交后再注入 Cmd+V
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            postSyntheticCommandV()
        }

        return .pastedDirectly
    }

    private static func buildPasteboardItems(
        from payload: ClipVPayload,
        item: HistoryItem,
        targetBundleID: String?,
        historyStore: HistoryStore
    ) -> [NSPasteboardItem] {
        var result: [NSPasteboardItem] = []
        let shouldAttachMixedBitmapForWeb = (item.kind == .mixed)
            && !(targetBundleID.map { nativeRichOnlyBundleIDs.contains($0) } ?? false)

        for (index, entry) in payload.items.enumerated() {
            let pbItem = NSPasteboardItem()
            var writtenUTIs = Set<String>()
            var pngDataForTIFFSynthesis: Data?
            var internalExtractedPNG: Data?
            var existingHTMLData: Data?

            for rep in entry.representations {
                if rep.uti == ClipboardMonitor.internalExtractedPNGUTI {
                    internalExtractedPNG = rep.data
                    continue
                }
                if rep.uti == NSPasteboard.PasteboardType.html.rawValue {
                    existingHTMLData = rep.data
                    // 后面可能针对混合模式做文本完整性兜底，先跳过直接写入，统一在下方落入 pbItem
                    if shouldAttachMixedBitmapForWeb && index == 0 {
                        continue
                    }
                }

                pbItem.setData(rep.data, forType: NSPasteboard.PasteboardType(rep.uti))
                writtenUTIs.insert(rep.uti)
                if rep.uti == NSPasteboard.PasteboardType.png.rawValue {
                    pngDataForTIFFSynthesis = rep.data
                }
            }

            // T3 Code / Chromium 等附件型输入框需要同时拿到 text/plain + text/html(含 img 与非空文本) + image/png(Files)
            // 才能在单次粘贴中同时挂载图片附件并插入文字
            if shouldAttachMixedBitmapForWeb && index == 0 {
                let resolvedPNG = pngDataForTIFFSynthesis
                    ?? internalExtractedPNG
                    ?? existingHTMLData.flatMap(extractInlinePNGFromHTML)
                    ?? extractAttachmentPNG(from: entry)
                    ?? historyStore.thumbnailPNGData(for: item)

                let finalHTML = ensureImageAndTextHTML(
                    existingHTMLData: existingHTMLData,
                    plainText: item.plainText,
                    pngData: resolvedPNG,
                    preferCleanParagraphs: targetBundleID == "com.t3tools.t3code"
                )
                if let finalHTML {
                    pbItem.setData(finalHTML, forType: .html)
                    writtenUTIs.insert(NSPasteboard.PasteboardType.html.rawValue)
                }

                if let resolvedPNG, !writtenUTIs.contains(NSPasteboard.PasteboardType.png.rawValue) {
                    pbItem.setData(resolvedPNG, forType: .png)
                    writtenUTIs.insert(NSPasteboard.PasteboardType.png.rawValue)
                    pngDataForTIFFSynthesis = resolvedPNG
                }
            }

            // 落盘时省去了冗余的未压缩 TIFF；回写时动态补齐 public.tiff 以兼容仅读取 TIFF 的传统 Cocoa 应用
            if let pngData = pngDataForTIFFSynthesis,
               !writtenUTIs.contains(NSPasteboard.PasteboardType.tiff.rawValue),
               let image = NSImage(data: pngData),
               let tiffData = image.tiffRepresentation {
                pbItem.setData(tiffData, forType: .tiff)
            }

            if index == 0 {
                pbItem.setData(
                    Data([1]),
                    forType: NSPasteboard.PasteboardType(ClipboardMonitor.internalRestoreUTI)
                )
            }
            result.append(pbItem)
        }

        return result
    }

    private static func extractInlinePNGFromHTML(_ htmlData: Data) -> Data? {
        guard let html = String(data: htmlData, encoding: .utf8)
                ?? String(data: htmlData, encoding: .utf16),
              let range = html.range(
                of: #"data:image/[a-zA-Z0-9.+-]+;base64,[A-Za-z0-9+/=]+"#,
                options: .regularExpression
              )
        else {
            return nil
        }
        let dataURI = String(html[range])
        guard let comma = dataURI.firstIndex(of: ",") else { return nil }
        let b64 = String(dataURI[dataURI.index(after: comma)...])
        guard let raw = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
              let src = CGImageSourceCreateWithData(raw as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else {
            return nil
        }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }

    private static func extractAttachmentPNG(from entry: ClipVPayload.ItemEntry) -> Data? {
        guard let rtfdRep = entry.representations.first(where: { $0.uti == NSPasteboard.PasteboardType.rtfd.rawValue }),
              let attr = NSAttributedString(rtfd: rtfdRep.data, documentAttributes: nil)
        else {
            return nil
        }
        var foundPNG: Data?
        attr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attr.length), options: []) { value, _, stop in
            guard let attachment = value as? NSTextAttachment else { return }
            if let raw = attachment.fileWrapper?.regularFileContents,
               let src = CGImageSourceCreateWithData(raw as CFData, nil),
               let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                foundPNG = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
                stop.pointee = true
            }
        }
        return foundPNG
    }

    /// 确保 HTML 同时包含 <img> 与完整文本：
    /// 钉钉复制含 @提及 的图文混排时，原始 HTML 会漏掉 "@某人" 节点且多出空段落，导致 ProseMirror/TipTap 编辑器粘出残缺文字
    private static func ensureImageAndTextHTML(
        existingHTMLData: Data?,
        plainText: String?,
        pngData: Data?,
        preferCleanParagraphs: Bool
    ) -> Data? {
        let trimmedText = plainText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !preferCleanParagraphs,
           let existingHTMLData,
           let html = String(data: existingHTMLData, encoding: .utf8)
                ?? String(data: existingHTMLData, encoding: .utf16) {
            let hasImg = html.range(of: #"<img\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            let visibleText = decodeBasicHTMLEntities(
                html.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            )
            let normalizedVisible = visibleText.components(separatedBy: .whitespacesAndNewlines).joined()
            let normalizedPlain = trimmedText.components(separatedBy: .whitespacesAndNewlines).joined()

            // 仅当原 HTML 的可见文字未丢失纯文本内容时才直接复用原 HTML（保留网页富文本样式）
            if hasImg && !normalizedVisible.isEmpty && (normalizedPlain.isEmpty || normalizedVisible == normalizedPlain) {
                return existingHTMLData
            }
        }

        let imgTag: String
        if let pngData {
            imgTag = "<img src=\"data:image/png;base64,\(pngData.base64EncodedString())\">"
        } else if let existingHTMLData,
                  let html = String(data: existingHTMLData, encoding: .utf8)
                    ?? String(data: existingHTMLData, encoding: .utf16),
                  let range = html.range(of: #"<img\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
            imgTag = String(html[range])
        } else {
            return existingHTMLData
        }

        guard !trimmedText.isEmpty else {
            return existingHTMLData
        }

        let paragraphs = trimmedText
            .components(separatedBy: .newlines)
            .map { line -> String in
                let escaped = escapeHTML(line)
                return escaped.isEmpty ? "<p><br></p>" : "<p>\(escaped)</p>"
            }
            .joined()

        let synthesized = "<meta charset=\"utf-8\"><div>\(imgTag)\(paragraphs)</div>"
        return synthesized.data(using: .utf8)
    }

    private static func decodeBasicHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// 关键注意点：
    /// 1. 必须投递到 .cgSessionEventTap 而非 .cghidEventTap：cghidEventTap 位于硬件 HID 层，会被用户系统的「修饰键互换 (Command↔Control)」二次改写为 Ctrl+V；
    /// 2. 抑制合成窗口期内的物理键盘修饰键残留，避免用户按 Shift+Enter 或 Option/Win+V 未完全松手时污染虚拟按键。
    private static func postSyntheticCommandV() {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        source.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )

        let vKeyCode = CGKeyCode(kVK_ANSI_V)
        // 同时附带设备左 Command 掩码 (0x000008)，兼容严格校验硬件修饰位的原生与 Electron 应用
        let cmdFlags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x000008)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        else {
            return
        }

        keyDown.flags = cmdFlags
        keyUp.flags = cmdFlags

        keyDown.post(tap: .cgSessionEventTap)
        keyUp.post(tap: .cgSessionEventTap)
    }
}
