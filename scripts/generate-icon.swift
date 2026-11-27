import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count > 1 else {
    fputs("Usage: swift generate-icon.swift <output.iconset>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

/// 采用翻转坐标系 (左上角为原点，基准画布 120x120) 精确还原确认版「方案 B · 云白板夹」图标
func renderIconB(pixelSize: Int) -> Data? {
    let size = CGFloat(pixelSize)
    let scale = size / 120.0

    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let graphicsContext = NSGraphicsContext(bitmapImageRep: bitmap) else {
        return nil
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphicsContext
    let ctx = graphicsContext.cgContext

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)

    // 变换为左上角原点 120x120 逻辑坐标系，确保与设计稿逐像素一致
    ctx.translateBy(x: 0, y: size)
    ctx.scaleBy(x: scale, y: -scale)

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // 1. 云白微渐变圆角底座 (x:8, y:8, w:104, h:104, rx:24)
    let baseRect = CGRect(x: 8, y: 8, width: 104, height: 104)
    let basePath = CGPath(roundedRect: baseRect, cornerWidth: 24, cornerHeight: 24, transform: nil)

    ctx.saveGState()
    if pixelSize >= 64 {
        ctx.setShadow(
            offset: CGSize(width: 0, height: 3),
            blur: 7,
            color: CGColor(srgbRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.22)
        )
    }
    ctx.addPath(basePath)
    ctx.setFillColor(CGColor(srgbRed: 0.93, green: 0.95, blue: 0.98, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(basePath)
    ctx.clip()
    let bgColors = [
        CGColor(srgbRed: 0.973, green: 0.980, blue: 0.988, alpha: 1.0), // #F8FAFC
        CGColor(srgbRed: 0.867, green: 0.898, blue: 0.941, alpha: 1.0)  // #DDE5F0
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: 60, y: 8),
            end: CGPoint(x: 60, y: 112),
            options: []
        )
    }
    ctx.restoreGState()

    // 底座细微内描边
    let strokeRect = CGRect(x: 8.6, y: 8.6, width: 102.8, height: 102.8)
    let strokePath = CGPath(roundedRect: strokeRect, cornerWidth: 23.4, cornerHeight: 23.4, transform: nil)
    ctx.addPath(strokePath)
    ctx.setStrokeColor(CGColor(srgbRed: 0.059, green: 0.090, blue: 0.165, alpha: 0.11))
    ctx.setLineWidth(1.2)
    ctx.strokePath()

    // 2. 后层微倾浅蓝纸片 (仅中大尺寸绘制，小尺寸精简抗锯齿噪点)
    if pixelSize >= 64 {
        ctx.saveGState()
        ctx.translateBy(x: 60, y: 64)
        ctx.rotate(by: 5.0 * .pi / 180.0)
        ctx.translateBy(x: -60, y: -64)
        let backSheet = CGPath(
            roundedRect: CGRect(x: 31, y: 30, width: 58, height: 68),
            cornerWidth: 12,
            cornerHeight: 12,
            transform: nil
        )
        ctx.addPath(backSheet)
        ctx.setFillColor(CGColor(srgbRed: 0.576, green: 0.773, blue: 0.992, alpha: 0.68)) // #93C5FD
        ctx.fillPath()
        ctx.restoreGState()
    }

    // 3. 前层主蓝便签页
    let frontRect = pixelSize >= 64
        ? CGRect(x: 29, y: 28, width: 62, height: 68)
        : CGRect(x: 27, y: 27, width: 66, height: 70)
    let frontCorner: CGFloat = pixelSize >= 64 ? 13 : 14
    let frontPath = CGPath(roundedRect: frontRect, cornerWidth: frontCorner, cornerHeight: frontCorner, transform: nil)

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: 3),
        blur: 6,
        color: CGColor(srgbRed: 0.114, green: 0.306, blue: 0.847, alpha: 0.26)
    )
    ctx.addPath(frontPath)
    ctx.setFillColor(CGColor(srgbRed: 0.145, green: 0.388, blue: 0.922, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(frontPath)
    ctx.clip()
    let sheetColors = [
        CGColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1.0), // #3B82F6
        CGColor(srgbRed: 0.114, green: 0.306, blue: 0.847, alpha: 1.0)  // #1D4ED8
    ] as CFArray
    if let sheetGrad = CGGradient(colorsSpace: colorSpace, colors: sheetColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            sheetGrad,
            start: CGPoint(x: frontRect.minX, y: frontRect.minY),
            end: CGPoint(x: frontRect.maxX, y: frontRect.maxY),
            options: []
        )
    }
    ctx.restoreGState()

    // 4. 顶部金属胶囊夹头
    let clipRect = pixelSize >= 64
        ? CGRect(x: 44, y: 19, width: 32, height: 13)
        : CGRect(x: 43, y: 18, width: 34, height: 14)
    let clipPath = CGPath(
        roundedRect: clipRect,
        cornerWidth: clipRect.height / 2,
        cornerHeight: clipRect.height / 2,
        transform: nil
    )

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: 1.5),
        blur: 2.5,
        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.22)
    )
    ctx.addPath(clipPath)
    ctx.setFillColor(CGColor(srgbRed: 0.200, green: 0.255, blue: 0.333, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(clipPath)
    ctx.clip()
    let clipColors = [
        CGColor(srgbRed: 0.392, green: 0.455, blue: 0.545, alpha: 1.0), // #64748B
        CGColor(srgbRed: 0.200, green: 0.255, blue: 0.333, alpha: 1.0)  // #334155
    ] as CFArray
    if let clipGrad = CGGradient(colorsSpace: colorSpace, colors: clipColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            clipGrad,
            start: CGPoint(x: 60, y: clipRect.minY),
            end: CGPoint(x: 60, y: clipRect.maxY),
            options: []
        )
    }
    ctx.restoreGState()

    if pixelSize >= 64 {
        let slotPath = CGPath(
            roundedRect: CGRect(x: 52, y: 23.5, width: 16, height: 4),
            cornerWidth: 2,
            cornerHeight: 2,
            transform: nil
        )
        ctx.addPath(slotPath)
        ctx.setFillColor(CGColor(srgbRed: 0.886, green: 0.910, blue: 0.941, alpha: 1.0))
        ctx.fillPath()
    }

    // 5. 内容横条与 ⌥ V 胶囊徽标
    if pixelSize >= 64 {
        let line1 = CGPath(roundedRect: CGRect(x: 40, y: 45, width: 40, height: 5.5), cornerWidth: 2.75, cornerHeight: 2.75, transform: nil)
        ctx.addPath(line1)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.93))
        ctx.fillPath()

        let line2 = CGPath(roundedRect: CGRect(x: 40, y: 57, width: 28, height: 5.5), cornerWidth: 2.75, cornerHeight: 2.75, transform: nil)
        ctx.addPath(line2)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.68))
        ctx.fillPath()

        let pillRect = CGRect(x: 40, y: 71, width: 40, height: 15)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 7.5, cornerHeight: 7.5, transform: nil)
        ctx.addPath(pillPath)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
        ctx.fillPath()

        // 使用纯矢量路径绘制 ⌥ V 符号，避免位图上下文翻转导致字体基线或上下方向偏移
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // ⌥ 符号
        ctx.setLineWidth(1.65)
        ctx.move(to: CGPoint(x: 49.8, y: 75.3))
        ctx.addLine(to: CGPoint(x: 52.8, y: 75.3))
        ctx.addLine(to: CGPoint(x: 56.4, y: 81.7))
        ctx.addLine(to: CGPoint(x: 59.6, y: 81.7))
        ctx.move(to: CGPoint(x: 55.8, y: 75.3))
        ctx.addLine(to: CGPoint(x: 59.6, y: 75.3))
        ctx.strokePath()

        // V 符号
        ctx.setLineWidth(1.8)
        ctx.move(to: CGPoint(x: 63.6, y: 75.1))
        ctx.addLine(to: CGPoint(x: 66.9, y: 81.8))
        ctx.addLine(to: CGPoint(x: 70.2, y: 75.1))
        ctx.strokePath()
        ctx.restoreGState()
    } else {
        let line1 = CGPath(roundedRect: CGRect(x: 39, y: 47, width: 42, height: 8), cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(line1)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
        ctx.fillPath()

        let line2 = CGPath(roundedRect: CGRect(x: 39, y: 64, width: 30, height: 8), cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(line2)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.75))
        ctx.fillPath()
    }

    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])
}

let specs: [(name: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for spec in specs {
    guard let png = renderIconB(pixelSize: spec.pixels) else {
        fputs("Failed to render \(spec.name)\n", stderr)
        exit(1)
    }
    try png.write(to: iconsetURL.appendingPathComponent(spec.name))
}
