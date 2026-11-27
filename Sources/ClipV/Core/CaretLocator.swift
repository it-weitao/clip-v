import AppKit
import ApplicationServices
import Foundation

enum CaretLocator {
    private static let verticalGap: CGFloat = 8
    private static let screenMargin: CGFloat = 10

    /// 计算悬浮面板的目标坐标：优先跟随当前输入光标，无法读取时回退至鼠标指针，并做多显示器防溢出修正
    static func computePanelFrame(panelSize: NSSize, targetApp: NSRunningApplication?) -> NSRect {
        let anchorRect = queryCaretAnchorRect(targetApp: targetApp) ?? mouseAnchorRect()
        let anchorCenter = NSPoint(x: anchorRect.midX, y: anchorRect.midY)

        let screen = NSScreen.screens.first { NSMouseInRect(anchorCenter, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let visibleFrame = screen?.visibleFrame.insetBy(dx: screenMargin, dy: screenMargin) else {
            return NSRect(origin: anchorRect.origin, size: panelSize)
        }

        // 默认在光标正下方弹出；底部空间不足时翻转到光标上方，仍不足则钳制在屏幕可视区内
        var originY = anchorRect.minY - verticalGap - panelSize.height
        if originY < visibleFrame.minY {
            let flippedAbove = anchorRect.maxY + verticalGap
            if flippedAbove + panelSize.height <= visibleFrame.maxY {
                originY = flippedAbove
            } else {
                originY = max(visibleFrame.minY, min(originY, visibleFrame.maxY - panelSize.height))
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

    // MARK: - Accessibility Caret Query

    private static func queryCaretAnchorRect(targetApp: NSRunningApplication?) -> NSRect? {
        guard AXIsProcessTrusted() else { return nil }

        if let pid = targetApp?.processIdentifier {
            let appElement = AXUIElementCreateApplication(pid)
            // Chromium / Electron 应用默认懒加载无障碍树，开启 AXManualAccessibility 后才会返回输入光标坐标
            // 注意不使用 AXEnhancedUserInterface，避免干扰第三方分屏工具
            AXUIElementSetAttributeValue(
                appElement,
                "AXManualAccessibility" as CFString,
                kCFBooleanTrue
            )
        }

        guard let focusedElement = copyFocusedElement(targetApp: targetApp) else {
            return nil
        }

        if let quartzCaret = copySelectedRangeBounds(from: focusedElement) {
            return convertQuartzToAppKit(quartzCaret)
        }

        if let compactFieldBounds = copyCompactElementBounds(from: focusedElement) {
            return convertQuartzToAppKit(compactFieldBounds)
        }

        return nil
    }

    private static func copyFocusedElement(targetApp: NSRunningApplication?) -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        ) == .success, let focusedRef {
            return (focusedRef as! AXUIElement)
        }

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

        return nil
    }

    private static func copySelectedRangeBounds(from element: AXUIElement) -> CGRect? {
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

        let axValue = boundsRef as! AXValue
        var rect = CGRect.zero
        guard AXValueGetValue(axValue, .cgRect, &rect),
              isValidQuartzCaretRect(rect)
        else {
            return nil
        }
        return rect
    }

    /// 针对未实现 Range Bounds 的单行原生输入框（高度 <= 64pt），回退使用输入框自身坐标定位
    private static func copyCompactElementBounds(from element: AXUIElement) -> CGRect? {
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
              size.width > 0,
              size.height > 0,
              size.height <= 64,
              point != .zero
        else {
            return nil
        }

        return CGRect(origin: point, size: CGSize(width: min(size.width, 40), height: size.height))
    }

    private static func isValidQuartzCaretRect(_ rect: CGRect) -> Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite
        else {
            return false
        }
        if rect.origin == .zero && rect.size == .zero {
            return false
        }
        if rect.height < 0 || rect.height > 300 {
            return false
        }
        return true
    }

    /// AXUIElement 使用主屏左上角为原点的 Quartz 坐标系，AppKit 窗口使用主屏左下角为原点的坐标系
    private static func convertQuartzToAppKit(_ quartzRect: CGRect) -> NSRect {
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        let height = max(quartzRect.height, 16)
        let appKitY = primaryScreenHeight - quartzRect.origin.y - height
        return NSRect(
            x: quartzRect.origin.x,
            y: appKitY,
            width: max(quartzRect.width, 2),
            height: height
        )
    }

    private static func mouseAnchorRect() -> NSRect {
        let mouse = NSEvent.mouseLocation
        return NSRect(x: mouse.x, y: mouse.y - 12, width: 2, height: 16)
    }
}
