import AppKit

/// 展开预览时一个分区的边框：外圈黑衬 + 内圈白线，各是一层只有 border 的 CALayer。
/// 坐标是 ZoneOutlineView 的图层坐标（原点左下、不翻转）
struct ZoneOutline: Equatable {
    struct Ring: Equatable {
        /// 图层的位置；border 画在这个矩形的内侧
        var frame: CGRect
        var width: CGFloat
        var radius: CGFloat
        var color: NSColor
    }

    var outer: Ring
    var inner: Ring

    /// 选中的分区 = 粗亮边框（黑外衬 4 + 白线 3）；未选中 = 细暗边框（黑外衬 2 + 暗白线 1.5）
    static func forZone(_ zone: CGRect, hovered: Bool) -> ZoneOutline {
        let inset: CGFloat = 2
        if hovered {
            return ZoneOutline(outer: ring(path: zone.insetBy(dx: inset, dy: inset), width: 4, color: Design.Color.zoneHoverShadow),
                               inner: ring(path: zone.insetBy(dx: inset + 1, dy: inset + 1), width: 3, color: Design.Color.zoneHoverLine))
        }
        return ZoneOutline(outer: ring(path: zone.insetBy(dx: inset, dy: inset), width: 2, color: Design.Color.zoneIdleShadow),
                           inner: ring(path: zone.insetBy(dx: inset + 1, dy: inset + 1), width: 1.5, color: Design.Color.zoneIdleLine))
    }

    /// NSBezierPath 的描边画在路径两侧（各占一半线宽），CALayer 的 border 只画在图层边界内侧。
    /// 所以路径矩形 path、线宽 width 的描边 = 图层 frame 取 path 外扩 width/2、border 取 width；
    /// 圆角同理：描边的外缘半径是「路径圆角 + width/2」
    private static func ring(path: CGRect, width: CGFloat, color: NSColor) -> Ring {
        Ring(frame: path.insetBy(dx: -width / 2, dy: -width / 2), width: width, radius: Design.Radius.zone + width / 2, color: color)
    }
}

/// 只挂图层、不画任何东西的视图。窗口的后备位图只在视图真的绘制时才分配——
/// 这个视图永远不绘制，所以窗口盖多大，进程里都没有位图
final class ZoneOutlineView: NSView {
    private let host = CALayer()
    private var outlines: [ZoneOutline] = []
    private var layers: [CALayer] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // 先给 layer 再开 wantsLayer = 托管图层，AppKit 不往里画，子图层全归本类管
        layer = host
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    /// 外观有变化才动图层。返回这次有没有动
    @discardableResult
    func update(outlines: [ZoneOutline]) -> Bool {
        guard outlines != self.outlines else { return false }
        self.outlines = outlines

        while layers.count > outlines.count * 2, let spare = layers.popLast() { spare.removeFromSuperlayer() }
        while layers.count < outlines.count * 2 {
            let added = CALayer()
            layers.append(added)
            host.addSublayer(added)
        }
        for (i, outline) in outlines.enumerated() {
            apply(outline.outer, to: layers[i * 2])
            apply(outline.inner, to: layers[i * 2 + 1])
        }
        return true
    }

    private func apply(_ ring: ZoneOutline.Ring, to layer: CALayer) {
        layer.frame = ring.frame
        layer.borderWidth = ring.width
        layer.cornerRadius = ring.radius
        layer.borderColor = ring.color.cgColor
    }
}

/// 展开预览的分区边框窗口：透明、非激活、忽略鼠标，只盖住各个分区（不画整屏）。
/// 边框全靠图层属性，由系统在合成时直接画，进程里不占位图——同样大小的窗口只要一绘制，
/// 内建屏上就要一块 45.6 MB 的整屏后备位图（见 OverlayWindow 的注释）
final class ZoneOutlineWindow: NSPanel {
    let outlineView: ZoneOutlineView
    /// 已经排到哪个窗口下面了：每拍都会来，别每拍都给窗口服务器发排序请求
    private weak var placedBelow: NSWindow?
    /// 最近一次要求盖住的区域：系统可能把 frame 取整，拿 frame 比会每拍都以为没对上
    private var coveredBounds: CGRect?

    init(frame: NSRect) {
        outlineView = ZoneOutlineView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        contentView = outlineView
    }

    /// zones 为全局屏幕坐标。窗口缩到刚好盖住这些分区；不上屏
    func layout(zones: [CGRect], hovered: Int?) {
        let bounds = zones.reduce(CGRect.null) { $0.union($1) }
        guard !bounds.isNull else { return }
        if coveredBounds != bounds {
            coveredBounds = bounds
            setFrame(bounds, display: false)
        }
        // 图层坐标原点在窗口左下：全局坐标减去窗口原点
        let origin = bounds.origin
        outlineView.update(outlines: zones.enumerated().map { i, zone in
            .forZone(zone.offsetBy(dx: -origin.x, dy: -origin.y), hovered: i == hovered)
        })
    }

    /// 上屏；strip 不为 nil 时排在它下面（图标条压在边框上面）
    func present(below strip: OverlayWindow?) {
        if !isVisible {
            orderFrontRegardless()
            placedBelow = nil
        }
        if placedBelow !== strip {
            if let strip { order(.below, relativeTo: strip.windowNumber) }
            placedBelow = strip
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
}
