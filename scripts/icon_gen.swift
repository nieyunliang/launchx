// LaunchX 液态玻璃图标生成器（纯 CoreGraphics，无窗口依赖）
// 设计：纯黑液态玻璃超椭圆底板 + 宝石质感 3×3 应用瓦片网格 + 日落橙矢量火箭焦点瓦
// 与 Sources/LaunchXCore/App/IconRenderer.swift（rocket 默认主题）完全同源
// 用法: swift icon_gen.swift <输出.png> <边长px>
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 3,
      let size = Double(CommandLine.arguments[2]), size > 0 else {
    FileHandle.standardError.write("用法: icon_gen.swift <输出.png> <边长px>\n".data(using: .utf8)!)
    exit(64)
}
let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])
let s = CGFloat(size)

// ---- 基础画布 ----
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(
    data: nil,
    width: Int(s),
    height: Int(s),
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: space,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
)!
ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)

func cg(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: r, green: g, blue: b, alpha: a)
}

func squirclePath(in rect: CGRect, exponent n: CGFloat = 4.8, steps: Int = 180) -> CGPath {
    let path = CGMutablePath()
    let cx = rect.midX
    let cy = rect.midY
    let rx = rect.width / 2
    let ry = rect.height / 2
    let power = 2.0 / n

    for i in 0..<steps {
        let theta = (CGFloat(i) / CGFloat(steps)) * 2.0 * .pi
        let ct = cos(theta)
        let st = sin(theta)
        let x = cx + rx * (ct >= 0 ? 1 : -1) * pow(abs(ct), power)
        let y = cy + ry * (st >= 0 ? 1 : -1) * pow(abs(st), power)
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

struct TileStyle {
    var topLeft: CGColor
    var mid: CGColor
    var bottomRight: CGColor
    var causticGlow: CGColor
    var isFrostedGlass: Bool = false
}

// ---- 苹果 macOS 图标网格：1024 画布中底板 824×824，四周各留 100 透明边 ----
let inset = s * 100.0 / 1024.0
let content = s - 2 * inset
let shadowScale = content / s
let k = s / 512.0

ctx.saveGState()
ctx.setShadow(
    offset: CGSize(width: 0, height: -s * 10 / 1024),
    blur: s * 22 / 1024,
    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.34)
)
ctx.beginTransparencyLayer(auxiliaryInfo: nil)
ctx.translateBy(x: inset, y: inset)
ctx.scaleBy(x: content / s, y: content / s)

let boardPath = squirclePath(in: CGRect(x: 0, y: 0, width: s, height: s), exponent: 5.5, steps: 240)

// ---- 1. 纯黑液态玻璃底板 ----
ctx.saveGState()
ctx.addPath(boardPath)
ctx.clip()

let bgGrad = CGGradient(
    colorsSpace: space,
    colors: [cg(0.11, 0.11, 0.12), cg(0.14, 0.14, 0.15), cg(0.07, 0.07, 0.08)] as CFArray,
    locations: [0.0, 0.52, 1.0]
)!
ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])

// 中性冷白玻璃漫反射光斑（无彩色底色干扰）
let tlGlow = CGGradient(
    colorsSpace: space,
    colors: [cg(1.00, 1.00, 1.00, 0.10), cg(1.00, 1.00, 1.00, 0.0)] as CFArray,
    locations: [0.0, 1.0]
)!
ctx.drawRadialGradient(
    tlGlow,
    startCenter: CGPoint(x: 110 * k, y: 410 * k), startRadius: 0,
    endCenter: CGPoint(x: 110 * k, y: 410 * k), endRadius: 360 * k,
    options: []
)

let brGlow = CGGradient(
    colorsSpace: space,
    colors: [cg(1.00, 1.00, 1.00, 0.06), cg(1.00, 1.00, 1.00, 0.0)] as CFArray,
    locations: [0.0, 1.0]
)!
ctx.drawRadialGradient(
    brGlow,
    startCenter: CGPoint(x: 410 * k, y: 100 * k), startRadius: 0,
    endCenter: CGPoint(x: 410 * k, y: 100 * k), endRadius: 380 * k,
    options: []
)

// 顶部液态玻璃柔和漫反射高光（无硬切边，平滑自然消隐）
let topSheen = CGGradient(
    colorsSpace: space,
    colors: [cg(1, 1, 1, 0.15), cg(1, 1, 1, 0.042), cg(1, 1, 1, 0.0)] as CFArray,
    locations: [0.0, 0.38, 1.0]
)!
ctx.drawLinearGradient(topSheen, start: CGPoint(x: 0, y: s), end: CGPoint(x: 0, y: s * 0.46), options: [])

// 底部柔和回光
let bottomBounce = CGGradient(
    colorsSpace: space,
    colors: [cg(1, 1, 1, 0.08), cg(1, 1, 1, 0.0)] as CFArray,
    locations: [0.0, 1.0]
)!
ctx.drawLinearGradient(bottomBounce, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: 110 * k), options: [])

ctx.restoreGState()

// ---- 2. 宝石质感 3×3 液态玻璃瓦片网格 ----
let margin: CGFloat = 84
let gap: CGFloat = 24
let tile = (512 - 2 * margin - 2 * gap) / 3
let ga: CGFloat = 0.32

let tiles: [[TileStyle]] = [
    [
        TileStyle(topLeft: cg(1.00, 0.52, 0.36), mid: cg(1.00, 0.35, 0.30), bottomRight: cg(0.88, 0.20, 0.30),
                  causticGlow: cg(1.00, 0.38, 0.30, ga)),
        TileStyle(topLeft: cg(1.00, 0.82, 0.26), mid: cg(1.00, 0.64, 0.14), bottomRight: cg(0.92, 0.46, 0.08),
                  causticGlow: cg(1.00, 0.68, 0.16, ga)),
        TileStyle(topLeft: cg(0.36, 0.90, 0.46), mid: cg(0.18, 0.76, 0.38), bottomRight: cg(0.08, 0.58, 0.32),
                  causticGlow: cg(0.22, 0.82, 0.42, ga)),
    ],
    [
        TileStyle(topLeft: cg(0.24, 0.78, 1.00), mid: cg(0.08, 0.56, 0.96), bottomRight: cg(0.04, 0.38, 0.84),
                  causticGlow: cg(0.12, 0.62, 1.00, ga)),
        TileStyle(topLeft: cg(1.00, 0.64, 0.20), mid: cg(1.00, 0.40, 0.16), bottomRight: cg(0.90, 0.18, 0.22),
                  causticGlow: cg(1.00, 0.44, 0.18, 0.44)),
        TileStyle(topLeft: cg(0.78, 0.44, 1.00), mid: cg(0.58, 0.26, 0.94), bottomRight: cg(0.42, 0.16, 0.80),
                  causticGlow: cg(0.64, 0.32, 1.00, ga)),
    ],
    [
        TileStyle(topLeft: cg(1.00, 0.46, 0.66), mid: cg(0.94, 0.26, 0.52), bottomRight: cg(0.76, 0.14, 0.42),
                  causticGlow: cg(0.96, 0.30, 0.54, ga)),
        TileStyle(topLeft: cg(0.22, 0.88, 0.84), mid: cg(0.08, 0.70, 0.70), bottomRight: cg(0.04, 0.50, 0.58),
                  causticGlow: cg(0.14, 0.78, 0.76, ga)),
        TileStyle(topLeft: cg(0.46, 0.58, 1.00), mid: cg(0.28, 0.40, 0.96), bottomRight: cg(0.18, 0.26, 0.80),
                  causticGlow: cg(0.34, 0.46, 1.00, ga)),
    ],
]

// 瓦片下方彩色焦散漫反射（裁剪在底板内）
ctx.saveGState()
ctx.addPath(boardPath)
ctx.clip()
for (r, row) in tiles.enumerated() {
    for (c, style) in row.enumerated() {
        let x = margin + CGFloat(c) * (tile + gap)
        let y = margin + CGFloat(r) * (tile + gap)
        let cx = (x + tile / 2) * k
        let cy = (512 - y - tile / 2 - 6) * k
        let caustic = CGGradient(
            colorsSpace: space,
            colors: [style.causticGlow, style.causticGlow.copy(alpha: 0)!] as CFArray,
            locations: [0.0, 1.0]
        )!
        ctx.drawRadialGradient(
            caustic,
            startCenter: CGPoint(x: cx, y: cy), startRadius: 0,
            endCenter: CGPoint(x: cx, y: cy), endRadius: tile * 0.82 * k,
            options: []
        )
    }
}
ctx.restoreGState()

// 绘制每颗液态玻璃瓦片
for (r, row) in tiles.enumerated() {
    for (c, style) in row.enumerated() {
        let x = margin + CGFloat(c) * (tile + gap)
        let y = margin + CGFloat(r) * (tile + gap)
        let rect = CGRect(x: x * k, y: (512 - y - tile) * k, width: tile * k, height: tile * k)
        let path = squirclePath(in: rect, exponent: 4.8, steps: 96)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -7.5 * k * shadowScale),
            blur: 14 * k * shadowScale,
            color: cg(0.01, 0.02, 0.08, 0.56)
        )
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        let fillGrad = CGGradient(
            colorsSpace: space,
            colors: [style.topLeft, style.mid, style.bottomRight] as CFArray,
            locations: [0.0, 0.48, 1.0]
        )!
        ctx.drawLinearGradient(
            fillGrad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )

        // 顶部柔和玻璃镜面高光（平滑消隐，杜绝硬弧线断层）
        let sheenAlpha: CGFloat = style.isFrostedGlass ? 0.46 : 0.34
        let sheenGrad = CGGradient(
            colorsSpace: space,
            colors: [cg(1, 1, 1, sheenAlpha), cg(1, 1, 1, sheenAlpha * 0.22), cg(1, 1, 1, 0.0)] as CFArray,
            locations: [0.0, 0.42, 1.0]
        )!
        ctx.drawLinearGradient(
            sheenGrad,
            start: CGPoint(x: rect.midX, y: rect.maxY),
            end: CGPoint(x: rect.midX, y: rect.maxY - rect.height * 0.56),
            options: []
        )

        // 底部玻璃内折射回光
        let bounceAlpha: CGFloat = style.isFrostedGlass ? 0.32 : 0.24
        let bounceGrad = CGGradient(
            colorsSpace: space,
            colors: [cg(1, 1, 1, bounceAlpha), cg(1, 1, 1, 0.0)] as CFArray,
            locations: [0.0, 1.0]
        )!
        ctx.drawLinearGradient(
            bounceGrad,
            start: CGPoint(x: rect.midX, y: rect.minY),
            end: CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.26),
            options: []
        )

        // 瓦片内倒角高光描边
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setLineWidth(3.0 * k)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let tileRim = CGGradient(
            colorsSpace: space,
            colors: [
                cg(1, 1, 1, style.isFrostedGlass ? 0.85 : 0.68),
                cg(1, 1, 1, 0.12),
                cg(1, 1, 1, style.isFrostedGlass ? 0.46 : 0.34),
            ] as CFArray,
            locations: [0.0, 0.50, 1.0]
        )!
        ctx.drawLinearGradient(
            tileRim,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
        ctx.restoreGState()

        // 中央焦点瓦片：45° 发射纯矢量火箭
        if r == 1 && c == 1 {
            ctx.saveGState()
            ctx.translateBy(x: rect.midX, y: rect.midY)
            ctx.rotate(by: -.pi / 4)
            let u = rect.width / 100.0

            ctx.setShadow(
                offset: CGSize(width: 0, height: -1.5 * k * shadowScale),
                blur: 4.5 * k * shadowScale,
                color: cg(0.35, 0.08, 0.0, 0.42)
            )
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)

            let flame = CGMutablePath()
            flame.move(to: CGPoint(x: -5.5 * u, y: -19 * u))
            flame.addQuadCurve(to: CGPoint(x: 0, y: -33 * u), control: CGPoint(x: -4 * u, y: -28 * u))
            flame.addQuadCurve(to: CGPoint(x: 5.5 * u, y: -19 * u), control: CGPoint(x: 4 * u, y: -28 * u))
            flame.closeSubpath()
            ctx.setFillColor(cg(1.00, 0.92, 0.56, 0.92))
            ctx.addPath(flame)
            ctx.fillPath()

            let leftFin = CGMutablePath()
            leftFin.move(to: CGPoint(x: -10 * u, y: -5 * u))
            leftFin.addLine(to: CGPoint(x: -22 * u, y: -17 * u))
            leftFin.addQuadCurve(to: CGPoint(x: -11 * u, y: -20 * u), control: CGPoint(x: -18 * u, y: -21 * u))
            leftFin.addLine(to: CGPoint(x: -9 * u, y: -16 * u))
            leftFin.closeSubpath()

            let rightFin = CGMutablePath()
            rightFin.move(to: CGPoint(x: 10 * u, y: -5 * u))
            rightFin.addLine(to: CGPoint(x: 22 * u, y: -17 * u))
            rightFin.addQuadCurve(to: CGPoint(x: 11 * u, y: -20 * u), control: CGPoint(x: 18 * u, y: -21 * u))
            rightFin.addLine(to: CGPoint(x: 9 * u, y: -16 * u))
            rightFin.closeSubpath()

            ctx.setFillColor(cg(1, 1, 1, 0.90))
            ctx.addPath(leftFin)
            ctx.addPath(rightFin)
            ctx.fillPath()

            let body = CGMutablePath()
            body.move(to: CGPoint(x: 0, y: 32 * u))
            body.addCurve(to: CGPoint(x: 11.5 * u, y: -17 * u),
                          control1: CGPoint(x: 14 * u, y: 18 * u),
                          control2: CGPoint(x: 14 * u, y: -4 * u))
            body.addQuadCurve(to: CGPoint(x: -11.5 * u, y: -17 * u), control: CGPoint(x: 0, y: -21 * u))
            body.addCurve(to: CGPoint(x: 0, y: 32 * u),
                          control1: CGPoint(x: -14 * u, y: -4 * u),
                          control2: CGPoint(x: -14 * u, y: 18 * u))
            body.closeSubpath()
            ctx.setFillColor(cg(1, 1, 1, 0.99))
            ctx.addPath(body)
            ctx.fillPath()

            let porthole = CGRect(x: -5.2 * u, y: 2.5 * u, width: 10.4 * u, height: 10.4 * u)
            ctx.setFillColor(cg(0.96, 0.36, 0.16, 0.95))
            ctx.fillEllipse(in: porthole)

            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }

        ctx.restoreGState()
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}

// ---- 3. 底板外缘定向高光倒角边 ----
ctx.saveGState()
ctx.addPath(boardPath)
ctx.clip()

ctx.saveGState()
ctx.addPath(boardPath)
ctx.setLineWidth(4.5 * k)
ctx.replacePathWithStrokedPath()
ctx.clip()
let rimGrad = CGGradient(
    colorsSpace: space,
    colors: [cg(1, 1, 1, 0.46), cg(1, 1, 1, 0.10), cg(1, 1, 1, 0.22)] as CFArray,
    locations: [0.0, 0.48, 1.0]
)!
ctx.drawLinearGradient(rimGrad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
ctx.restoreGState()

ctx.addPath(boardPath)
ctx.setStrokeColor(cg(0, 0, 0, 0.45))
ctx.setLineWidth(1.6 * k)
ctx.strokePath()
ctx.restoreGState()

ctx.endTransparencyLayer()
ctx.restoreGState()

// ---- 输出 PNG ----
let image = ctx.makeImage()!
let dest = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else {
    FileHandle.standardError.write("PNG 写入失败: \(outputURL.path)\n".data(using: .utf8)!)
    exit(1)
}
