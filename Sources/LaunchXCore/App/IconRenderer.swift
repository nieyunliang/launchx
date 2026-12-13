import AppKit

/// LaunchX 图标渲染器：程序坞图标与菜单栏模板图标共用
/// macOS 液态玻璃（Liquid Glass）+ 雕塑感瓦片网格视觉语言，
/// 与 resources/AppIcon.icns（scripts/icon_gen.swift 生成）同源。
enum AppIconRenderer {

    /// 分辨率无关的图标绘制：`NSImage(size:flipped:drawingHandler:)` 由 AppKit
    /// 按目标屏幕缩放比调用，避免 `lockFocus`（已废弃）生成单一固定分辨率位图后
    /// 在 2x/多屏下被重采样发糊。
    nonisolated static func drawingIcon(size: NSSize, _ draw: @escaping (CGContext) -> Void) -> NSImage {
        NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(ctx)
            return true
        }
    }

    // MARK: - 程序坞图标

    /// 自绘主题图标（128pt，4 套主题 × 黑白液态玻璃明暗自适应）：
    /// - brand：纯黑/纯白液态玻璃底板 + 宝石质感彩色九宫格 + 纯净晶透焦点瓦
    /// - classic：纯黑/纯白液态玻璃底板 + 2×2 厚切玻璃瓦
    /// - launchx：纯黑/纯白液态玻璃底板 + 8 枚磨砂玻璃瓦 + 蓝紫「X」焦点瓦
    /// - rocket：纯黑/纯白液态玻璃底板 + 彩色玻璃九宫格 + 日落橙焦点瓦与矢量火箭徽标（默认主题，与 .icns 一致）
    nonisolated static func appIcon(for theme: AppIconTheme, dark: Bool) -> NSImage {
        let side: CGFloat = 128
        let spec = Self.themeSpec(for: theme, dark: dark)
        return Self.drawingIcon(size: NSSize(width: side, height: side)) { ctx in
            Self.renderIcon(in: ctx, canvasSide: side, spec: spec)
        }
    }

    /// 底板四周透明边占画布边长的比例（苹果 macOS 图标模板：100 / 1024）。
    nonisolated static let gridInsetRatio: CGFloat = 100.0 / 1024.0

    /// 按用户空间单位设置阴影。CGContext 的阴影偏移与模糊在基空间（设备像素）
    /// 度量、不随 CTM 缩放：底板缩进网格后、或 2x 屏绘制时，直接传用户空间值
    /// 会让阴影相对图形偏大 / 偏小。这里按当前 CTM 的缩放比换算到设备像素。
    private static func setScaledShadow(in ctx: CGContext, offset dy: CGFloat, blur: CGFloat, color: CGColor) {
        let t = ctx.userSpaceToDeviceSpaceTransform
        let scale = (t.a * t.a + t.b * t.b).squareRoot()
        ctx.setShadow(offset: CGSize(width: 0, height: dy * scale), blur: blur * scale, color: color)
    }

    // MARK: - 菜单栏模板图标

    /// 菜单栏模板图标：与液态玻璃主图标同源的超椭圆瓦片网格。
    /// - classic：2×2 精致超椭圆格
    /// - brand / launchx / rocket：3×3 精致超椭圆格，中央焦点瓦略作镂空/强调以呼应启动核心
    nonisolated static func menuBarIcon(for theme: AppIconTheme) -> NSImage {
        let side: CGFloat = 18
        let count = theme == .classic ? 2 : 3
        let image = Self.drawingIcon(size: NSSize(width: side, height: side)) { ctx in
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            let margin: CGFloat = count == 2 ? 1.6 : 1.35
            let gap: CGFloat = count == 2 ? 2.1 : 1.55
            let tile = (side - 2 * margin - CGFloat(count - 1) * gap) / CGFloat(count)
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))

            for row in 0..<count {
                for col in 0..<count {
                    let x = margin + CGFloat(col) * (tile + gap)
                    let y = margin + CGFloat(count - 1 - row) * (tile + gap)
                    let rect = CGRect(x: x, y: y, width: tile, height: tile)
                    let path = Self.squirclePath(in: rect, exponent: 4.2, steps: 48)

                    if count == 3 && row == 1 && col == 1 && theme == .launchx {
                        // LaunchX 菜单栏：中央瓦片做成精致空心框，呼应焦点核心
                        let inset = tile * 0.25
                        let inner = Self.squirclePath(in: rect.insetBy(dx: inset, dy: inset), exponent: 4.0, steps: 32)
                        ctx.saveGState()
                        ctx.addPath(path)
                        ctx.addPath(inner)
                        ctx.fillPath(using: .evenOdd)
                        ctx.restoreGState()
                    } else {
                        ctx.addPath(path)
                        ctx.fillPath()
                    }
                }
            }
        }
        image.isTemplate = true
        return image
    }

    // MARK: - 视觉主题规格

    private enum CenterBadge {
        case none
        case launchX
        case rocket
    }

    private struct TileStyle {
        var topLeft: CGColor
        var mid: CGColor
        var bottomRight: CGColor
        var causticGlow: CGColor
        var isFrostedGlass: Bool = false
    }

    private struct ThemeSpec {
        var isDark: Bool
        var boardTop: CGColor
        var boardMid: CGColor
        var boardBottom: CGColor
        var auroraTopLeft: CGColor
        var auroraBottomRight: CGColor
        var rimTopLeftAlpha: CGFloat
        var rimMidAlpha: CGFloat
        var rimBottomRightAlpha: CGFloat
        var outerHairlineColor: CGColor?
        var tiles: [[TileStyle]]   // 行序自上而下
        var centerBadge: CenterBadge
    }

    private static func themeSpec(for theme: AppIconTheme, dark: Bool) -> ThemeSpec {
        // 统一中性黑白液态玻璃底板：跟随系统深/浅外观切换，无彩色底色干扰。
        let boardTop: CGColor = dark ? cg(0.11, 0.11, 0.12) : cg(1.00, 1.00, 1.00)
        let boardMid: CGColor = dark ? cg(0.14, 0.14, 0.15) : cg(0.96, 0.96, 0.97)
        let boardBottom: CGColor = dark ? cg(0.07, 0.07, 0.08) : cg(0.91, 0.91, 0.93)
        let auroraTL: CGColor = dark ? cg(1.00, 1.00, 1.00, 0.10) : cg(1.00, 1.00, 1.00, 0.55)
        let auroraBR: CGColor = dark ? cg(1.00, 1.00, 1.00, 0.06) : cg(0.82, 0.83, 0.86, 0.22)
        let rimTL: CGFloat = dark ? 0.46 : 0.96
        let rimMid: CGFloat = dark ? 0.10 : 0.42
        let rimBR: CGFloat = dark ? 0.22 : 0.62
        let hairline: CGColor = dark ? cg(0.0, 0.0, 0.0, 0.45) : cg(0.0, 0.0, 0.0, 0.12)

        switch theme {
        case .brand:
            let center: TileStyle = dark
                ? TileStyle(
                    topLeft: cg(1.00, 1.00, 1.00, 0.98),
                    mid: cg(0.94, 0.95, 0.97, 0.94),
                    bottomRight: cg(0.84, 0.85, 0.88, 0.90),
                    causticGlow: cg(1.00, 1.00, 1.00, 0.26),
                    isFrostedGlass: true
                )
                : TileStyle(
                    topLeft: cg(0.24, 0.25, 0.28, 0.96),
                    mid: cg(0.15, 0.16, 0.19, 0.98),
                    bottomRight: cg(0.08, 0.09, 0.11, 1.00),
                    causticGlow: cg(0.10, 0.10, 0.12, 0.18),
                    isFrostedGlass: false
                )
            return ThemeSpec(
                isDark: dark,
                boardTop: boardTop,
                boardMid: boardMid,
                boardBottom: boardBottom,
                auroraTopLeft: auroraTL,
                auroraBottomRight: auroraBR,
                rimTopLeftAlpha: rimTL,
                rimMidAlpha: rimMid,
                rimBottomRightAlpha: rimBR,
                outerHairlineColor: hairline,
                tiles: jewelTiles(dark: dark, center: center),
                centerBadge: .none
            )

        case .classic:
            let tile: TileStyle = dark
                ? TileStyle(
                    topLeft: cg(1.00, 1.00, 1.00, 0.94),
                    mid: cg(0.91, 0.92, 0.94, 0.86),
                    bottomRight: cg(0.78, 0.80, 0.84, 0.78),
                    causticGlow: cg(1.00, 1.00, 1.00, 0.18),
                    isFrostedGlass: true
                )
                : TileStyle(
                    topLeft: cg(0.28, 0.29, 0.32, 0.94),
                    mid: cg(0.18, 0.19, 0.22, 0.96),
                    bottomRight: cg(0.10, 0.11, 0.13, 0.98),
                    causticGlow: cg(0.12, 0.13, 0.15, 0.14),
                    isFrostedGlass: false
                )
            return ThemeSpec(
                isDark: dark,
                boardTop: boardTop,
                boardMid: boardMid,
                boardBottom: boardBottom,
                auroraTopLeft: auroraTL,
                auroraBottomRight: auroraBR,
                rimTopLeftAlpha: rimTL,
                rimMidAlpha: rimMid,
                rimBottomRightAlpha: rimBR,
                outerHairlineColor: hairline,
                tiles: [[tile, tile], [tile, tile]],
                centerBadge: .none
            )

        case .launchx:
            let mono: TileStyle = dark
                ? TileStyle(
                    topLeft: cg(0.98, 0.98, 0.99, 0.90),
                    mid: cg(0.88, 0.89, 0.91, 0.80),
                    bottomRight: cg(0.74, 0.76, 0.80, 0.72),
                    causticGlow: cg(1.00, 1.00, 1.00, 0.14),
                    isFrostedGlass: true
                )
                : TileStyle(
                    topLeft: cg(0.28, 0.29, 0.32, 0.90),
                    mid: cg(0.19, 0.20, 0.23, 0.94),
                    bottomRight: cg(0.11, 0.12, 0.15, 0.96),
                    causticGlow: cg(0.12, 0.13, 0.16, 0.12),
                    isFrostedGlass: false
                )
            let focus = TileStyle(
                topLeft: cg(0.10, 0.76, 1.00),
                mid: cg(0.14, 0.46, 0.98),
                bottomRight: cg(0.32, 0.24, 0.92),
                causticGlow: cg(0.14, 0.56, 1.00, dark ? 0.44 : 0.32),
                isFrostedGlass: false
            )
            return ThemeSpec(
                isDark: dark,
                boardTop: boardTop,
                boardMid: boardMid,
                boardBottom: boardBottom,
                auroraTopLeft: auroraTL,
                auroraBottomRight: auroraBR,
                rimTopLeftAlpha: rimTL,
                rimMidAlpha: rimMid,
                rimBottomRightAlpha: rimBR,
                outerHairlineColor: hairline,
                tiles: [[mono, mono, mono], [mono, focus, mono], [mono, mono, mono]],
                centerBadge: .launchX
            )

        case .rocket:
            let focus = TileStyle(
                topLeft: cg(1.00, 0.64, 0.20),
                mid: cg(1.00, 0.40, 0.16),
                bottomRight: cg(0.90, 0.18, 0.22),
                causticGlow: cg(1.00, 0.44, 0.18, dark ? 0.44 : 0.32),
                isFrostedGlass: false
            )
            return ThemeSpec(
                isDark: dark,
                boardTop: boardTop,
                boardMid: boardMid,
                boardBottom: boardBottom,
                auroraTopLeft: auroraTL,
                auroraBottomRight: auroraBR,
                rimTopLeftAlpha: rimTL,
                rimMidAlpha: rimMid,
                rimBottomRightAlpha: rimBR,
                outerHairlineColor: hairline,
                tiles: jewelTiles(dark: dark, center: focus),
                centerBadge: .rocket
            )
        }
    }

    /// 宝石质感彩色九宫格：经过校准的 macOS 色谱（珊瑚橙红、琥珀金、翡翠绿、天青蓝、焦点瓦、紫水晶、莓果粉、碧玉青、钴蓝紫）。
    private static func jewelTiles(dark: Bool, center: TileStyle) -> [[TileStyle]] {
        let ga: CGFloat = dark ? 0.32 : 0.22
        return [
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
                center,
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
    }

    private static func cg(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
        CGColor(red: r, green: g, blue: b, alpha: a)
    }

    // MARK: - 超椭圆路径（macOS 连续曲率 Squircle）

    /// 生成超椭圆路径 `|x/a|^n + |y/b|^n = 1`，贴合 macOS 原生图标的连续曲率轮廓。
    private static func squirclePath(in rect: CGRect, exponent n: CGFloat = 4.8, steps: Int = 180) -> CGPath {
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

    // MARK: - 渲染管线（512 逻辑坐标等比缩放，与 scripts/icon_gen.swift 同源）

    private static func renderIcon(in ctx: CGContext, canvasSide s: CGFloat, spec: ThemeSpec) {
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let inset = s * Self.gridInsetRatio
        let content = s - 2 * inset

        ctx.saveGState()
        // 柔和的悬浮落影（画在透明层上，避免抗锯齿边缘透出黑底）
        Self.setScaledShadow(
            in: ctx,
            offset: -s * 10 / 1024,
            blur: s * 22 / 1024,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: spec.isDark ? 0.34 : 0.24)
        )
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.translateBy(x: inset, y: inset)
        ctx.scaleBy(x: content / s, y: content / s)

        let boardPath = Self.squirclePath(in: CGRect(x: 0, y: 0, width: s, height: s), exponent: 5.5, steps: 240)
        Self.drawBoard(in: ctx, side: s, boardPath: boardPath, spec: spec)
        Self.drawTiles(in: ctx, side: s, boardPath: boardPath, spec: spec)
        Self.drawBoardRim(in: ctx, side: s, boardPath: boardPath, spec: spec)

        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    private static func drawBoard(in ctx: CGContext, side s: CGFloat, boardPath: CGPath, spec: ThemeSpec) {
        let k = s / 512.0
        let space = CGColorSpace(name: CGColorSpace.sRGB)!

        ctx.saveGState()
        ctx.addPath(boardPath)
        ctx.clip()

        // 1. 三段对角渐变基色（左上 → 中心 → 右下）
        let bg = CGGradient(
            colorsSpace: space,
            colors: [spec.boardTop, spec.boardMid, spec.boardBottom] as CFArray,
            locations: [0.0, 0.52, 1.0]
        )!
        ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])

        // 2. 柔和的液态玻璃环境折射光斑（全部从 startRadius = 0 平滑衰减，杜绝硬圆边）
        let tlGlow = CGGradient(
            colorsSpace: space,
            colors: [spec.auroraTopLeft, spec.auroraTopLeft.copy(alpha: 0)!] as CFArray,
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
            colors: [spec.auroraBottomRight, spec.auroraBottomRight.copy(alpha: 0)!] as CFArray,
            locations: [0.0, 1.0]
        )!
        ctx.drawRadialGradient(
            brGlow,
            startCenter: CGPoint(x: 410 * k, y: 100 * k), startRadius: 0,
            endCenter: CGPoint(x: 410 * k, y: 100 * k), endRadius: 380 * k,
            options: []
        )

        // 3. 顶部液态玻璃柔和漫反射高光（无硬切边，平滑自然消隐）
        let sheenAlpha: CGFloat = spec.isDark ? 0.15 : 0.42
        let topSheen = CGGradient(
            colorsSpace: space,
            colors: [cg(1, 1, 1, sheenAlpha), cg(1, 1, 1, sheenAlpha * 0.28), cg(1, 1, 1, 0)] as CFArray,
            locations: [0.0, 0.38, 1.0]
        )!
        ctx.drawLinearGradient(topSheen, start: CGPoint(x: 0, y: s), end: CGPoint(x: 0, y: s * 0.46), options: [])

        // 4. 底部柔和内反射（液态玻璃标志性的底部微亮回光）
        let bottomBounce = CGGradient(
            colorsSpace: space,
            colors: [cg(1, 1, 1, spec.isDark ? 0.08 : 0.24), cg(1, 1, 1, 0)] as CFArray,
            locations: [0.0, 1.0]
        )!
        ctx.drawLinearGradient(bottomBounce, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: 110 * k), options: [])

        ctx.restoreGState()
    }

    /// 底板外缘的定向高光玻璃倒角边（Liquid Glass 标志性的高光切边）。
    private static func drawBoardRim(in ctx: CGContext, side s: CGFloat, boardPath: CGPath, spec: ThemeSpec) {
        let k = s / 512.0
        let space = CGColorSpace(name: CGColorSpace.sRGB)!

        ctx.saveGState()
        ctx.addPath(boardPath)
        ctx.clip()

        // 内部高光倒角：先描边转轮廓，再填充对角高光渐变
        ctx.saveGState()
        ctx.addPath(boardPath)
        ctx.setLineWidth(4.5 * k)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let rimGrad = CGGradient(
            colorsSpace: space,
            colors: [
                cg(1, 1, 1, spec.rimTopLeftAlpha),
                cg(1, 1, 1, spec.rimMidAlpha),
                cg(1, 1, 1, spec.rimBottomRightAlpha),
            ] as CFArray,
            locations: [0.0, 0.48, 1.0]
        )!
        ctx.drawLinearGradient(rimGrad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
        ctx.restoreGState()

        // 极细外廓压线，保证浅色主题在亮壁纸上依然轮廓利落
        if let hairline = spec.outerHairlineColor {
            ctx.addPath(boardPath)
            ctx.setStrokeColor(hairline)
            ctx.setLineWidth(1.6 * k)
            ctx.strokePath()
        }

        ctx.restoreGState()
    }

    private static func drawTiles(in ctx: CGContext, side s: CGFloat, boardPath: CGPath, spec: ThemeSpec) {
        let k = s / 512.0
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let rows = spec.tiles.count
        let margin: CGFloat = rows >= 3 ? 84 : 104
        let gap: CGFloat = rows >= 3 ? 24 : 32
        let tile = (512 - 2 * margin - CGFloat(rows - 1) * gap) / CGFloat(rows)

        // 先绘制所有瓦片在玻璃底板上的彩色焦散漫反射（Caustic Underglow，裁剪在底板内）
        ctx.saveGState()
        ctx.addPath(boardPath)
        ctx.clip()
        for (r, row) in spec.tiles.enumerated() {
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

        // 再逐格绘制雕塑感液态玻璃瓦片
        for (r, row) in spec.tiles.enumerated() {
            for (c, style) in row.enumerated() {
                let x = margin + CGFloat(c) * (tile + gap)
                let y = margin + CGFloat(r) * (tile + gap)
                let rect = CGRect(x: x * k, y: (512 - y - tile) * k, width: tile * k, height: tile * k)
                let path = Self.squirclePath(in: rect, exponent: 4.8, steps: 96)

                ctx.saveGState()
                // 瓦片悬浮落影（带阴影透明层，防止透黑边）
                Self.setScaledShadow(
                    in: ctx,
                    offset: -7.5 * k,
                    blur: 14 * k,
                    color: spec.isDark
                        ? cg(0.01, 0.02, 0.08, 0.56)
                        : cg(0.10, 0.16, 0.30, 0.26)
                )
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)

                // 主体裁剪
                ctx.saveGState()
                ctx.addPath(path)
                ctx.clip()

                // 1. 三段斜向宝石/玻璃渐变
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

                // 2. 顶部柔和玻璃镜面高光（从上沿平滑消隐，杜绝硬弧线断层）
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

                // 3. 底部玻璃内折射回光（内部光线从底边反弹）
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

                // 4. 精密内倒角高光描边（让每颗瓦片都有晶莹剔透的厚度）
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

                // 5. 中央焦点瓦片徽标
                if rows == 3 && r == 1 && c == 1 {
                    Self.drawCenterBadge(in: ctx, rect: rect, k: k, badge: spec.centerBadge)
                }

                ctx.restoreGState() // tile clip
                ctx.endTransparencyLayer()
                ctx.restoreGState() // tile shadow
            }
        }
    }

    // MARK: - 中央焦点徽标（纯矢量 CoreGraphics，全尺寸锐利）

    private static func drawCenterBadge(in ctx: CGContext, rect: CGRect, k: CGFloat, badge: CenterBadge) {
        let cx = rect.midX
        let cy = rect.midY

        switch badge {
        case .none:
            return

        case .launchX:
            // LaunchX 专属几何「X」发射徽标（圆润双翼交叉 + 柔和光晕）
            let arm = rect.width * 0.22
            let strokeW = rect.width * 0.145
            ctx.saveGState()
            Self.setScaledShadow(in: ctx, offset: -1.5 * k, blur: 5.0 * k, color: cg(0.02, 0.12, 0.42, 0.40))
            ctx.setStrokeColor(cg(1, 1, 1, 0.98))
            ctx.setLineWidth(strokeW)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: cx - arm, y: cy + arm))
            ctx.addLine(to: CGPoint(x: cx + arm, y: cy - arm))
            ctx.move(to: CGPoint(x: cx + arm, y: cy + arm))
            ctx.addLine(to: CGPoint(x: cx - arm, y: cy - arm))
            ctx.strokePath()
            ctx.restoreGState()

        case .rocket:
            // 致敬经典 Launchpad 的纯矢量火箭（45° 向右上发射，独立于系统符号）
            ctx.saveGState()
            ctx.translateBy(x: cx, y: cy)
            ctx.rotate(by: -.pi / 4) // 箭身斜向右上 45°
            let u = rect.width / 100.0

            Self.setScaledShadow(in: ctx, offset: -1.5 * k, blur: 4.5 * k, color: cg(0.35, 0.08, 0.0, 0.42))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)

            // 尾焰
            let flame = CGMutablePath()
            flame.move(to: CGPoint(x: -5.5 * u, y: -19 * u))
            flame.addQuadCurve(to: CGPoint(x: 0, y: -33 * u), control: CGPoint(x: -4 * u, y: -28 * u))
            flame.addQuadCurve(to: CGPoint(x: 5.5 * u, y: -19 * u), control: CGPoint(x: 4 * u, y: -28 * u))
            flame.closeSubpath()
            ctx.setFillColor(cg(1.00, 0.92, 0.56, 0.92))
            ctx.addPath(flame)
            ctx.fillPath()

            // 左右尾翼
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

            // 箭体（流线水滴轮廓）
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

            // 舷窗（透出底部暖橙色）
            let porthole = CGRect(x: -5.2 * u, y: 2.5 * u, width: 10.4 * u, height: 10.4 * u)
            ctx.setFillColor(cg(0.96, 0.36, 0.16, 0.95))
            ctx.fillEllipse(in: porthole)

            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }
    }
}
