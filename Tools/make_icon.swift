#!/usr/bin/env swift
// SwiftAltTab 图标生成器：渲染 1024×1024 图标（三张重叠窗口卡片，前置卡片为选中态高亮）
import AppKit

let N: CGFloat = 1024

/// macOS 图标模板：1024 画布里，圆角方块**本体只占 824×824**，四周各留 100 透明边距，
/// 边距用来容纳投影。铺满整张画布会让图标在 Launchpad / Dock 里比系统其他图标大一圈。
let bodySize: CGFloat = 824
let bodyInset = (N - bodySize) / 2     // 100
let bodyScale = bodySize / N           // 既有美术坐标全按 1024 设计，整体缩放进本体即可

func rounded(_ rect: CGRect, _ r: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
}

func draw(ctx: CGContext) {
    let body = CGRect(x: bodyInset, y: bodyInset, width: bodySize, height: bodySize)
    let bodyRadius = 228 * bodyScale   // 与下方美术里的圆角保持一致

    // 本体投影（模板自带的那层柔和阴影，正好落在留白里）
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -bodySize * 0.012),
                  blur: bodySize * 0.030,
                  color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.28))
    ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    ctx.addPath(rounded(body, bodyRadius))
    ctx.fillPath()
    ctx.restoreGState()

    // 以下美术仍在 1024 设计坐标系里绘制，由这个变换映射进本体
    ctx.saveGState()
    ctx.translateBy(x: bodyInset, y: bodyInset)
    ctx.scaleBy(x: bodyScale, y: bodyScale)
    drawArtwork(ctx: ctx)
    ctx.restoreGState()
}

func drawArtwork(ctx: CGContext) {
    // 1. 背景（圆角矩形 + 深蓝→靛蓝→亮紫渐变）
    let canvas = CGRect(x: 0, y: 0, width: N, height: N)
    ctx.addPath(rounded(canvas, 228))
    ctx.clip()

    let top    = CGColor(red: 0.11, green: 0.15, blue: 0.40, alpha: 1)
    let mid    = CGColor(red: 0.25, green: 0.27, blue: 0.72, alpha: 1)
    let bottom = CGColor(red: 0.42, green: 0.35, blue: 0.92, alpha: 1)
    let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                        colors: [top, mid, bottom] as CFArray,
                        locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: N), end: CGPoint(x: N, y: 0), options: [])

    // 背景左上角柔光
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.06))
    ctx.fillEllipse(in: CGRect(x: -160, y: 680, width: 620, height: 620))

    let accent = CGColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 1)
    let white  = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
    let shadow = CGColor(red: 0, green: 0, blue: 0, alpha: 0.32)

    // 2. 最下层卡片（左下，未选中）
    let small = CGRect(x: 44, y: 40, width: 470, height: 520)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 36, color: shadow)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.80))
    ctx.addPath(rounded(small, 42))
    ctx.fillPath()
    ctx.restoreGState()

    // 3. 后层卡片（右上，未选中）
    let back = CGRect(x: 250, y: 208, width: 590, height: 640)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 42, color: shadow)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
    ctx.addPath(rounded(back, 50))
    ctx.fillPath()
    ctx.restoreGState()
    // 后层卡片细描边
    ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.08))
    ctx.setLineWidth(4)
    ctx.addPath(rounded(back, 50))
    ctx.strokePath()

    // 4. 前层卡片（选中态：accent 边框 + 光晕）
    let front = CGRect(x: 168, y: 128, width: 610, height: 650)
    let frontPath = rounded(front, 56)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 64, color: CGColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 0.85))
    ctx.setFillColor(white)
    ctx.addPath(frontPath)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.setStrokeColor(accent)
    ctx.setLineWidth(14)
    ctx.addPath(frontPath)
    ctx.strokePath()

    // 5. 前卡片内部：窗口预览（标题栏 + 交通灯 + hero 内容 + 文字行）
    let inner = front.insetBy(dx: 40, dy: 40)   // (208,168,530,570)

    // 标题栏
    let barH: CGFloat = 78
    let barRect = CGRect(x: inner.minX, y: inner.maxY - barH, width: inner.width, height: barH)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: 22, cornerHeight: 22, transform: nil)
    ctx.setFillColor(CGColor(red: 0.93, green: 0.94, blue: 0.96, alpha: 1))
    ctx.addPath(barPath)
    ctx.fillPath()

    // 交通灯
    let dotColors: [CGColor] = [
        CGColor(red: 0.98, green: 0.55, blue: 0.50, alpha: 1),
        CGColor(red: 0.94, green: 0.78, blue: 0.36, alpha: 1),
        CGColor(red: 0.54, green: 0.83, blue: 0.47, alpha: 1),
    ]
    var dotX = inner.minX + 24
    for c in dotColors {
        ctx.setFillColor(c)
        ctx.fillEllipse(in: CGRect(x: dotX, y: inner.maxY - barH + (barH - 22) / 2, width: 22, height: 22))
        dotX += 34
    }

    // 标题栏中间药丸
    ctx.setFillColor(CGColor(red: 0.78, green: 0.80, blue: 0.85, alpha: 1))
    let pill = CGRect(x: inner.midX - 90, y: inner.maxY - barH + (barH - 20) / 2, width: 180, height: 20)
    ctx.addPath(rounded(pill, 10))
    ctx.fillPath()

    // 内容区 hero 渐变块
    let hero = CGRect(x: inner.minX + 14, y: inner.maxY - barH - 34 - 150, width: inner.width - 28, height: 150)
    let heroGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [CGColor(red: 0.36, green: 0.45, blue: 0.95, alpha: 1),
                                       CGColor(red: 0.58, green: 0.42, blue: 0.95, alpha: 1)] as CFArray,
                              locations: [0, 1])!
    ctx.saveGState()
    ctx.addPath(rounded(hero, 24))
    ctx.clip()
    ctx.drawLinearGradient(heroGrad, start: CGPoint(x: hero.minX, y: hero.maxY),
                           end: CGPoint(x: hero.maxX, y: hero.minY), options: [])
    ctx.restoreGState()

    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.85))
    ctx.addPath(rounded(CGRect(x: hero.minX + 24, y: hero.maxY - 52, width: 170, height: 20), 10))
    ctx.fillPath()
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.50))
    ctx.addPath(rounded(CGRect(x: hero.minX + 24, y: hero.minY + 24, width: 240, height: 16), 8))
    ctx.fillPath()

    // 内容区灰色文字行
    ctx.setFillColor(CGColor(red: 0.90, green: 0.91, blue: 0.94, alpha: 1))
    var lineY = inner.minY + 40
    for w: CGFloat in [380, 300, 340] {
        ctx.addPath(rounded(CGRect(x: inner.minX + 14, y: lineY, width: w, height: 24), 12))
        ctx.fillPath()
        lineY += 44
    }
}

func makeIcon() -> NSImage {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                     pixelsWide: 1024, pixelsHigh: 1024,
                                     bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else {
        fatalError("无法创建位图")
    }
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("无法创建绘图上下文")
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    draw(ctx: ctx.cgContext)
    NSGraphicsContext.restoreGraphicsState()

    let image = NSImage(size: NSSize(width: 1024, height: 1024))
    image.addRepresentation(rep)
    return image
}

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/swiftalttab_icon_1024.png"
let image = makeIcon()
guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    FileHandle.standardError.write("PNG 编码失败\n".data(using: .utf8)!)
    exit(1)
}
try! png.write(to: URL(fileURLWithPath: outPath))
print("已生成图标: \(outPath)")
