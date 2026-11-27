import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

enum CaretLocator {
    private static let verticalGap: CGFloat = 8
    private static let screenMargin: CGFloat = 10

    private static let editableRoles: Set<String> = [
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXComboBoxRole as String,
        "AXSearchField"
    ]

    /// 提前预热 Chromium / Electron / CEF 应用的无障碍树，避免首次按快捷键时异步树尚未就绪而丢失光标坐标
    static func prewarmAccessibilityIfTrusted(for app: NSRunningApplication?) {
        guard AXIsProcessTrusted(),
              let app,
              !app.isTerminated,
              app.bundleIdentifier != Bundle.main.bundleIdentifier
        else {
            return
        }
        let pid = app.processIdentifier
        Task.detached(priority: .utility) {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(
                appElement,
                "AXManualAccessibility" as CFString,
                kCFBooleanTrue
            )
        }
    }

    /// 定位优先级：
    /// 1. 当前输入光标精确字符矩形 (Range Bounds / TextMarker Bounds)
    /// 2. 当前焦点输入框内边距锚点 (覆盖空聊天框、微信/钉钉/多行编辑器)
    /// 3. 同窗口回退：鼠标在当前活跃窗口内则跟鼠标，否则居中于当前活跃窗口，绝不跨显示器乱跳
    static func computePanelFrame(panelSize: NSSize, targetApp: NSRunningApplication?) -> NSRect {
        let activeWindowQuartz = queryActiveWindowQuartzRect(for: targetApp)
        let activeWindowAppKit = activeWindowQuartz.map(convertQuartzToAppKit)

        if let caretOrInputQuartz = queryCaretOrInputQuartzRect(
            targetApp: targetApp,
            activeWindowQuartz: activeWindowQuartz
        ) {
            let anchorAppKit = convertQuartzToAppKit(caretOrInputQuartz)
            return placePanelAroundAnchor(
                anchorRect: anchorAppKit,
                panelSize: panelSize,
                activeWindowAppKit: activeWindowAppKit
            )
        }

        // 回退策略：仅当鼠标位于当前活跃窗口内部时跟随鼠标；若鼠标停在其他屏幕或窗口外，则直接居中于活跃窗口
        let mouse = NSEvent.mouseLocation
        if let winRect = activeWindowAppKit {
            if winRect.insetBy(dx: -16, dy: -16).contains(mouse) {
                let mouseAnchor = NSRect(x: mouse.x, y: mouse.y - 12, width: 2, height: 18)
                return placePanelAroundAnchor(
                    anchorRect: mouseAnchor,
                    panelSize: panelSize,
                    activeWindowAppKit: winRect
                )
            } else {
                let screen = resolveTargetScreen(
                    forPoint: NSPoint(x: winRect.midX, y: winRect.midY),
                    activeWindowAppKit: winRect
                )
                let centeredOrigin = NSPoint(
                    x: winRect.midX - panelSize.width / 2,
                    y: winRect.midY - panelSize.height / 2
                )
                return clampFrame(
                    NSRect(origin: centeredOrigin, size: panelSize),
                    to: screen
                )
            }
        }

        let mouseAnchor = NSRect(x: mouse.x, y: mouse.y - 12, width: 2, height: 18)
        return placePanelAroundAnchor(
            anchorRect: mouseAnchor,
            panelSize: panelSize,
            activeWindowAppKit: nil
        )
    }

    // MARK: - Panel Placement & Multi-Screen Clamping

    private static func placePanelAroundAnchor(
        anchorRect: NSRect,
        panelSize: NSSize,
        activeWindowAppKit: NSRect?
    ) -> NSRect {
        let anchorCenter = NSPoint(x: anchorRect.midX, y: anchorRect.midY)
        let screen = resolveTargetScreen(
            forPoint: anchorCenter,
            activeWindowAppKit: activeWindowAppKit
        )

        guard let visibleFrame = screen?.visibleFrame.insetBy(dx: screenMargin, dy: screenMargin) else {
            return NSRect(origin: anchorRect.origin, size: panelSize)
        }

        // 默认在光标正下方 8pt 弹出；下方空间不足（如底部聊天输入框）时自动翻转到输入框/光标正上方
        var originY = anchorRect.minY - verticalGap - panelSize.height
        if originY < visibleFrame.minY {
            let flippedAbove = anchorRect.maxY + verticalGap
            if flippedAbove + panelSize.height <= visibleFrame.maxY {
                originY = flippedAbove
            } else {
                originY = max(visibleFrame.minY, min(flippedAbove, visibleFrame.maxY - panelSize.height))
            }
        }

        let originX = max(
            visibleFrame.minX,
            min(anchorRect.minX, visibleFrame.maxX - panelSize.width)
        )

        return NSRect(
            x: originX.rounded(),
            y: originY.rounded(),
            width: panelSize.width,
            height: panelSize.height
        )
    }

    private static func clampFrame(_ frame: NSRect, to screen: NSScreen?) -> NSRect {
        guard let visible = screen?.visibleFrame.insetBy(dx: screenMargin, dy: screenMargin) else {
            return frame
        }
        let x = max(visible.minX, min(frame.origin.x, visible.maxX - frame.width)).rounded()
        let y = max(visible.minY, min(frame.origin.y, visible.maxY - frame.height)).rounded()
        return NSRect(x: x, y: y, width: frame.width, height: frame.height)
    }

    /// LSUIElement 应用的 NSScreen.main 可能停留在上次旧屏幕，必须按几何包含关系与窗口交集确定目标显示器
    private static func resolveTargetScreen(
        forPoint point: NSPoint,
        activeWindowAppKit: NSRect?
    ) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        if let direct = screens.first(where: { $0.frame.insetBy(dx: -2, dy: -2).contains(point) }) {
            return direct
        }

        if let winRect = activeWindowAppKit {
            let bestByOverlap = screens.max { a, b in
                let areaA = a.frame.intersection(winRect)
                let areaB = b.frame.intersection(winRect)
                let scoreA = areaA.isNull ? 0 : areaA.width * areaA.height
                let scoreB = areaB.isNull ? 0 : areaB.width * areaB.height
                return scoreA < scoreB
            }
            if let bestByOverlap, !bestByOverlap.frame.intersection(winRect).isNull {
                return bestByOverlap
            }
        }

        return screens.min { a, b in
            squaredDistance(from: point, to: a.frame) < squaredDistance(from: point, to: b.frame)
        }
    }

    private static func squaredDistance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }

    // MARK: - Accessibility Caret & Input Box Queries

    private static func queryCaretOrInputQuartzRect(
        targetApp: NSRunningApplication?,
        activeWindowQuartz: CGRect?
    ) -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }

        if let pid = targetApp?.processIdentifier {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(
                appElement,
                "AXManualAccessibility" as CFString,
                kCFBooleanTrue
            )
        }

        guard let focusedElement = copyFocusedElement(targetApp: targetApp) else {
            return nil
        }

        if let caret = copySelectedRangeBounds(from: focusedElement, activeWindowQuartz: activeWindowQuartz) {
            return caret
        }

        if let markerCaret = copyTextMarkerRangeBounds(from: focusedElement, activeWindowQuartz: activeWindowQuartz) {
            return markerCaret
        }

        if let inputAnchor = copyEditableInputBoxAnchor(from: focusedElement, activeWindowQuartz: activeWindowQuartz) {
            return inputAnchor
        }

        return nil
    }

    private static func copyFocusedElement(targetApp: NSRunningApplication?) -> AXUIElement? {
        if let pid = targetApp?.processIdentifier {
            let appElement = AXUIElementCreateApplication(pid)
            var appFocusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(
                appElement,
                kAXFocusedUIElementAttribute as CFString,
                &appFocusedRef
            ) == .success, let appFocusedRef {
                return (appFocusedRef as! AXUIElement)
            }
        }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        ) == .success, let focusedRef {
            return (focusedRef as! AXUIElement)
        }

        return nil
    }

    private static func copySelectedRangeBounds(
        from element: AXUIElement,
        activeWindowQuartz: CGRect?
    ) -> CGRect? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        ) == .success, let rangeRef else {
            return nil
        }

        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeRef,
            &boundsRef
        ) == .success,
        let boundsRef,
        CFGetTypeID(boundsRef) == AXValueGetTypeID() else {
            return nil
        }

        var rect = CGRect.zero
        guard AXValueGetValue(boundsRef as! AXValue, .cgRect, &rect),
              isValidQuartzCaretRect(rect, activeWindowQuartz: activeWindowQuartz)
        else {
            return nil
        }
        return rect
    }

    /// WebKit / Chromium 富文本编辑器 (contenteditable / ProseMirror) 在空段落时常需通过 TextMarkerRange 才能取到真实光标坐标
    private static func copyTextMarkerRangeBounds(
        from element: AXUIElement,
        activeWindowQuartz: CGRect?
    ) -> CGRect? {
        var markerRangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            "AXSelectedTextMarkerRange" as CFString,
            &markerRangeRef
        ) == .success, let markerRangeRef else {
            return nil
        }

        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            "AXBoundsForTextMarkerRange" as CFString,
            markerRangeRef,
            &boundsRef
        ) == .success,
        let boundsRef,
        CFGetTypeID(boundsRef) == AXValueGetTypeID() else {
            return nil
        }

        var rect = CGRect.zero
        guard AXValueGetValue(boundsRef as! AXValue, .cgRect, &rect),
              isValidQuartzCaretRect(rect, activeWindowQuartz: activeWindowQuartz)
        else {
            return nil
        }
        return rect
    }

    /// 当输入框为空或为自绘多行聊天框（微信、钉钉、T3 Code 等）导致字符级 Range 返回 0x0 时，
    /// 向上最多回溯 2 层定位输入框容器本身，将锚点设在其文本起始内边距处
    private static func copyEditableInputBoxAnchor(
        from element: AXUIElement,
        activeWindowQuartz: CGRect?
    ) -> CGRect? {
        var current: AXUIElement? = element
        for _ in 0..<3 {
            guard let candidate = current else { break }
            if isLikelyEditableInput(candidate),
               let box = copyElementQuartzBounds(candidate),
               isReasonableInputBox(box, activeWindowQuartz: activeWindowQuartz) {
                let insetX = min(14.0, box.width * 0.2)
                let insetY = min(10.0, box.height * 0.25)
                let anchorHeight = min(max(box.height - insetY * 2, 18.0), 28.0)
                return CGRect(
                    x: box.minX + insetX,
                    y: box.minY + insetY,
                    width: 4.0,
                    height: anchorHeight
                )
            }
            current = copyParentElement(of: candidate)
        }
        return nil
    }

    private static func isLikelyEditableInput(_ element: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           editableRoles.contains(role) {
            return true
        }

        var editableRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editableRef) == .success,
           let editable = editableRef as? Bool,
           editable {
            return true
        }

        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           rangeRef != nil {
            return true
        }

        return false
    }

    private static func isReasonableInputBox(_ box: CGRect, activeWindowQuartz: CGRect?) -> Bool {
        guard box.width >= 36, box.height >= 14, box.height <= 420 else {
            return false
        }
        if let win = activeWindowQuartz {
            // 排除占满整窗的代码编辑大画布（如整页 WebArea），仅匹配真实输入栏与多行聊天框
            if box.height > win.height * 0.68 && box.width > win.width * 0.75 {
                return false
            }
            if !win.insetBy(dx: -48, dy: -48).intersects(box) {
                return false
            }
        }
        return true
    }

    private static func copyParentElement(of element: AXUIElement) -> AXUIElement? {
        var parentRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef) == .success,
              let parentRef
        else {
            return nil
        }
        return (parentRef as! AXUIElement)
    }

    private static func copyElementQuartzBounds(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID()
        else {
            return nil
        }

        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size),
              point.x.isFinite, point.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0
        else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    private static func isValidQuartzCaretRect(_ rect: CGRect, activeWindowQuartz: CGRect?) -> Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite
        else {
            return false
        }
        // 真实文本行光标高度至少 6pt；空输入框常返回 height == 0 的无效零矩形，必须过滤以触发输入框级兜底
        guard rect.size.height >= 6, rect.size.height <= 240 else {
            return false
        }
        if rect.origin == .zero && rect.size.width == 0 {
            return false
        }
        if let win = activeWindowQuartz {
            if abs(rect.minX - win.minX) < 2 && abs(rect.minY - win.minY) < 2 && rect.width == 0 {
                return false
            }
            if !win.insetBy(dx: -48, dy: -48).intersects(CGRect(
                x: rect.origin.x,
                y: rect.origin.y,
                width: max(rect.width, 2),
                height: rect.height
            )) {
                return false
            }
        }
        return true
    }

    // MARK: - Active Window Lookup (AX + CGWindow Fallback)

    private static func queryActiveWindowQuartzRect(for targetApp: NSRunningApplication?) -> CGRect? {
        guard let pid = targetApp?.processIdentifier else { return nil }

        if AXIsProcessTrusted() {
            let appElement = AXUIElementCreateApplication(pid)
            var winRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
               let winRef,
               let bounds = copyElementQuartzBounds(winRef as! AXUIElement),
               bounds.width >= 100, bounds.height >= 60 {
                return bounds
            }
        }

        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        for info in windowList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == pid,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 120,
                  rect.height >= 80
            else {
                continue
            }
            return rect
        }

        return nil
    }

    /// Quartz 全局坐标以主显示器 (origin == .zero) 左上角为原点，AppKit 全局坐标以主显示器左下角为原点
    private static func convertQuartzToAppKit(_ quartzRect: CGRect) -> NSRect {
        let primaryScreen = NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.screens.first
        let primaryHeight = primaryScreen?.frame.height ?? 0
        let height = max(quartzRect.height, 16)
        let appKitY = primaryHeight - quartzRect.origin.y - height
        return NSRect(
            x: quartzRect.origin.x,
            y: appKitY,
            width: max(quartzRect.width, 2),
            height: height
        )
    }
}
