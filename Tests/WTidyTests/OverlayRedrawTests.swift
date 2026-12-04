import AppKit
import Testing
@testable import WTidy

// 图标条窗口的重绘范围：拖拽中每拍（30Hz）都会更新模型，
// 外观没变就不重画，变了也只重画有内容的地方。分区预览的边框不在这个窗口里（见 ZoneOutlineTests）
@Suite(.serialized)
@MainActor
struct OverlayRedrawTests {
    private let layout = TidyLayout.builtins[0]
    private func item(_ rect: CGRect) -> OverlayStripItem {
        OverlayStripItem(rect: rect, layout: layout, activeRegion: nil)
    }
    private let a = CGRect(x: 0, y: 0, width: 100, height: 80)
    private let b = CGRect(x: 200, y: 0, width: 100, height: 80)

    @Test func unchangedModelRedrawsNothing() {
        var model = OverlayModel()
        model.strip = [item(a), item(b)]
        #expect(model.rectsToRedraw(changingTo: model).isEmpty)
    }

    @Test func stripChangeRedrawsOldAndNewIcons() {
        var before = OverlayModel()
        before.strip = [item(a)]
        var after = OverlayModel()
        after.strip = [item(b)]
        // 旧位置要擦掉，新位置要画上
        #expect(before.rectsToRedraw(changingTo: after).sorted { $0.minX < $1.minX } == [a, b])
    }

    @Test func hoverChangeRedrawsTheIcons() {
        var before = OverlayModel()
        before.strip = [item(a), item(b)]
        var after = before
        after.hoveredStripIndex = 1
        #expect(before.rectsToRedraw(changingTo: after) == [a, b, a, b])
        #expect(before != after)
    }

    @Test func zonePreviewIsNotPaintedByTheStripView() {
        // 分区边框由 ZoneOutlineWindow 用图层画：预览出现、选中分区变化都不该让图标条窗口重画
        let left = CGRect(x: 0, y: 0, width: 500, height: 400), right = CGRect(x: 500, y: 0, width: 500, height: 400)
        var before = OverlayModel()
        before.strip = [item(a), item(b)]
        var after = before
        after.previewScreen = CGRect(x: 0, y: 0, width: 1000, height: 400)
        after.zones = [left, right]
        #expect(before.rectsToRedraw(changingTo: after).isEmpty)
        after.hoveredZoneIndex = 1
        #expect(before.rectsToRedraw(changingTo: after).isEmpty)
        #expect(after.coverage(on: screen) == before.coverage(on: screen), "展开预览不改变窗口盖住的范围")
    }

    @Test func clearingTheOverlayRedrawsWhatWasThere() {
        // 从有到空、从空到有：要重画的都是「有」的那一方画过东西的地方
        var model = OverlayModel()
        model.strip = [item(a), item(b)]
        #expect(model.rectsToRedraw(changingTo: OverlayModel()) == [a, b])
        #expect(OverlayModel().rectsToRedraw(changingTo: model) == [a, b])
    }

    @Test func modelsThatLookTheSameAreEqual() {
        // 比较只看外观：同一个布局的两个实例不该触发重绘
        var x = OverlayModel(), y = OverlayModel()
        x.strip = [OverlayStripItem(rect: a, layout: TidyLayout.builtins[0], activeRegion: nil)]
        y.strip = [OverlayStripItem(rect: a, layout: TidyLayout.builtins[0], activeRegion: nil)]
        #expect(x == y)
        y.strip[0].activeRegion = 0
        #expect(x != y)
    }

    @Test func coverageIsOnlyTheStripWhenNoLayoutIsSelected() {
        // 窗口的后备位图按窗口大小分配：没展开分区预览时只盖图标条那一条，不盖整屏
        var model = OverlayModel()
        model.strip = [item(a), item(b)]
        let margin = OverlayMetrics.stripHitInset
        #expect(model.coverage(on: screen) == a.union(b).insetBy(dx: -margin, dy: -margin))
    }

    @Test func coverageStaysOnTheStripWhilePreviewingZones() {
        // 整屏窗口在这块屏上是一块 45.6 MB 的位图：展开预览时图标条窗口也不许撑大
        var model = OverlayModel()
        model.strip = [item(a)]
        model.previewScreen = screen
        model.zones = [screen]
        let margin = OverlayMetrics.stripHitInset
        #expect(model.coverage(on: screen) == a.insetBy(dx: -margin, dy: -margin))
    }

    @Test func previewWithoutTheStripStillPaintsNothing() {
        // 按住 ⌥ 藏起图标条：窗口整个收起来，分区边框仍在它自己的窗口里
        var model = OverlayModel()
        model.previewScreen = screen
        model.zones = [screen]
        #expect(model.coverage(on: screen) == nil)
    }

    @Test func nothingToDrawMeansNoCoverage() {
        #expect(OverlayModel().coverage(on: screen) == nil)
    }

    @Test func windowCoversExactlyItsCoverageAndIsReleasedWhenClosed() {
        // 隐藏的窗口会一直攥着后备位图，所以拖拽结束要 close 并放掉；窗口不上屏，这里只验证几何和释放
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first else { return }
        let strip = CGRect(x: 100, y: screen.frame.height - 120, width: 400, height: 100)
        weak var weakOverlay: OverlayWindow?
        autoreleasepool {
            var overlay: OverlayWindow? = OverlayWindow(screen: screen)
            weakOverlay = overlay
            overlay?.cover(strip)
            #expect(overlay?.frame == strip)
            #expect(overlay?.overlayView.frame == NSRect(origin: .zero, size: strip.size))
            overlay?.close()
            overlay = nil
        }
        #expect(weakOverlay == nil)
    }

    private let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)

    /// 在位图里画一次并取样：alpha 通道 > 0 即有像素
    private func drawAndSample(_ view: OverlayView, dirty: NSRect, points: [NSPoint]) -> [CGFloat] {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        view.draw(dirty)
        NSGraphicsContext.restoreGraphicsState()
        return points.map { rep.colorAt(x: Int($0.x), y: Int($0.y))?.alphaComponent ?? -1 }
    }

    @Test func fullDrawPaintsEveryIcon() {
        _ = NSApplication.shared
        let view = OverlayView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        var model = OverlayModel()
        model.strip = [item(a), item(b)]   // 视图不在窗口里：全局坐标 = 视图坐标
        view.model = model
        let alpha = drawAndSample(view, dirty: view.bounds, points: [CGPoint(x: 50, y: 40), CGPoint(x: 250, y: 40)])
        #expect(alpha[0] > 0.9)
        #expect(alpha[1] > 0.9)
    }

    @Test func partialDrawTouchesOnlyTheDirtyRegion() {
        _ = NSApplication.shared
        let view = OverlayView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        var model = OverlayModel()
        model.strip = [item(a), item(b)]
        view.model = model
        // 只重画第一个图标的区域：第二个图标所在处必须原样不动（这里是空的，所以仍透明）
        let alpha = drawAndSample(view, dirty: a.insetBy(dx: -4, dy: -4), points: [CGPoint(x: 50, y: 40), CGPoint(x: 250, y: 40)])
        #expect(alpha[0] > 0.9)
        #expect(alpha[1] == 0)
    }

    @Test func dirtyRegionIsClearedAndTheRestIsPreserved() {
        _ = NSApplication.shared
        let view = OverlayView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        // 一张位图当持久画布，模拟系统的窗口后备存储
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        var model = OverlayModel()
        model.strip = [item(a), item(b)]
        view.model = model
        view.draw(view.bounds)                             // 第一帧：整幅
        // 图标 a 消失：系统只会要求重画 a 所在的区域
        model.strip = [item(b)]
        view.model = model
        view.draw(a.insetBy(dx: -4, dy: -4))               // 模拟系统的局部重画
        NSGraphicsContext.restoreGraphicsState()
        #expect((rep.colorAt(x: 50, y: 40)?.alphaComponent ?? -1) == 0, "旧图标的位置要擦干净")
        #expect((rep.colorAt(x: 250, y: 40)?.alphaComponent ?? -1) > 0.9, "不在重画范围内的像素原样保留")
    }
}
