import AppKit
import Testing
@testable import WTidy

// 展开预览的分区边框：由只有 border 的图层来画，视图不绘制，窗口再大进程里也没有位图。
// 这里锁定三件事：边框和原来的 NSBezierPath 描边是同一圈、图层上永远没有 contents、窗口只盖住分区
@Suite(.serialized)
@MainActor
struct ZoneOutlineTests {
    private let zone = CGRect(x: 100, y: 200, width: 756, height: 900)

    @Test func hoveredZoneHasTheThickBrightRings() {
        let outline = ZoneOutline.forZone(zone, hovered: true)
        #expect(outline.outer.frame == zone, "路径收 2、线宽 4：黑衬从分区边缘起")
        #expect(outline.outer.width == 4)
        #expect(outline.outer.color == Design.Color.zoneHoverShadow)
        #expect(outline.inner.frame == zone.insetBy(dx: 1.5, dy: 1.5), "路径收 3、线宽 3")
        #expect(outline.inner.width == 3)
        #expect(outline.inner.color == Design.Color.zoneHoverLine)
    }

    @Test func idleZoneHasTheThinDimRings() {
        let outline = ZoneOutline.forZone(zone, hovered: false)
        #expect(outline.outer.frame == zone.insetBy(dx: 1, dy: 1), "路径收 2、线宽 2")
        #expect(outline.outer.width == 2)
        #expect(outline.outer.color == Design.Color.zoneIdleShadow)
        #expect(outline.inner.frame == zone.insetBy(dx: 2.25, dy: 2.25), "路径收 3、线宽 1.5")
        #expect(outline.inner.width == 1.5)
        #expect(outline.inner.color == Design.Color.zoneIdleLine)
    }

    @Test func ringCoversTheSameBandTheBezierStrokeDid() {
        // 描边画在路径两侧：border 的内缘 = 路径往里收半个线宽；圆角的外缘 = 路径圆角 + 半个线宽
        for hovered in [true, false] {
            let outline = ZoneOutline.forZone(zone, hovered: hovered)
            for (ring, path) in [(outline.outer, zone.insetBy(dx: 2, dy: 2)), (outline.inner, zone.insetBy(dx: 3, dy: 3))] {
                #expect(ring.frame.insetBy(dx: ring.width, dy: ring.width) == path.insetBy(dx: ring.width / 2, dy: ring.width / 2))
                #expect(ring.radius == Design.Radius.zone + ring.width / 2)
            }
        }
    }

    @Test func layersCarryBordersAndNeverABitmap() {
        let view = ZoneOutlineView(frame: NSRect(x: 0, y: 0, width: 1600, height: 900))
        view.update(outlines: [ZoneOutline.forZone(zone, hovered: true), ZoneOutline.forZone(zone, hovered: false)])
        let sublayers = view.layer?.sublayers ?? []
        #expect(sublayers.count == 4)
        #expect(view.layer?.contents == nil)
        for layer in sublayers {
            #expect(layer.contents == nil, "图层上一有位图，窗口就得分配后备存储")
            #expect(layer.backgroundColor == nil, "只描边，不填充")
            #expect(layer.borderColor != nil)
            #expect(layer.borderWidth > 0)
        }
        #expect(sublayers[0].borderWidth == 4)
        #expect(sublayers[2].borderWidth == 2, "第二个分区未选中")
        #expect(sublayers[0].cornerRadius == Design.Radius.zone + 2)
    }

    @Test func unchangedOutlinesDoNotTouchTheLayers() {
        // 拖拽中每拍都会来：分区和选中都没变就不该动图层
        let view = ZoneOutlineView(frame: NSRect(x: 0, y: 0, width: 1600, height: 900))
        let outlines = [ZoneOutline.forZone(zone, hovered: true)]
        #expect(view.update(outlines: outlines))
        #expect(!view.update(outlines: outlines), "外观没变就不动")
        #expect(!view.update(outlines: [ZoneOutline.forZone(zone, hovered: true)]), "内容相同的新数组也不动")
        #expect(view.update(outlines: [ZoneOutline.forZone(zone, hovered: false)]), "选中变了才动")
    }

    @Test func extraZonesGetLayersAndVanishedZonesLoseTheirs() {
        let view = ZoneOutlineView(frame: NSRect(x: 0, y: 0, width: 1600, height: 900))
        let three = (0..<3).map { ZoneOutline.forZone(zone.offsetBy(dx: CGFloat($0) * 10, dy: 0), hovered: false) }
        view.update(outlines: three)
        #expect(view.layer?.sublayers?.count == 6)
        view.update(outlines: three + [ZoneOutline.forZone(zone, hovered: true)])
        #expect(view.layer?.sublayers?.count == 8)
        view.update(outlines: [ZoneOutline.forZone(zone, hovered: true)])
        #expect(view.layer?.sublayers?.count == 2)
        #expect(view.layer?.sublayers?.first?.frame == ZoneOutline.forZone(zone, hovered: true).outer.frame)
    }

    @Test func windowHugsTheZonesAndShiftsThemIntoItsOwnCoordinates() {
        // 不上屏（只 layout 不 present）：这里只验证几何和释放
        _ = NSApplication.shared
        let other = zone.offsetBy(dx: zone.width, dy: 0)
        weak var weakWindow: ZoneOutlineWindow?
        autoreleasepool {
            var window: ZoneOutlineWindow? = ZoneOutlineWindow(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
            weakWindow = window
            window?.layout(zones: [zone, other], hovered: 1)
            #expect(window?.frame == zone.union(other), "只盖住分区，不盖整屏")
            #expect(window?.outlineView.frame.size == zone.union(other).size)
            let layers = window?.outlineView.layer?.sublayers ?? []
            // 窗口原点在 (100, 200)：第一块分区在视图坐标里从原点开始
            #expect(layers[0].frame == CGRect(origin: .zero, size: zone.size).insetBy(dx: 1, dy: 1))
            #expect(layers[2].frame == CGRect(x: zone.width, y: 0, width: zone.width, height: zone.height), "第二块选中")
            #expect(layers[2].borderWidth == 4)
            window?.close()
            window = nil
        }
        #expect(weakWindow == nil)
    }
}
