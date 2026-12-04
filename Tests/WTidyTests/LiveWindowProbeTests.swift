import CoreGraphics
import Foundation
import Testing
@testable import WTidy

// 兜底探测的窗口选择：纯逻辑，不查窗口服务器。候选和坐标都用窗口服务器的原样
//（原点在左上，列表按前到后排）
@Suite struct LiveWindowProbeTests {
    private typealias Candidate = (id: CGWindowID, bounds: CGRect)

    /// 同一 app 的两个窗口：没动过的大窗口，和被拖走的窗口
    private let behind = Candidate(id: 1, bounds: CGRect(x: 0, y: 0, width: 1400, height: 900))
    private let dragged = Candidate(id: 2, bounds: CGRect(x: 600, y: 400, width: 1200, height: 800))
    /// 按下点：当初在没动过的大窗口范围内
    private let press = CGPoint(x: 300, y: 500)

    @Test func prefersTheWindowUnderTheCursor() {
        // 快速拖动：窗口早就甩开了按下点，按下点现在压着的是后面那个窗口
        let hit = LiveWindowProbe.pickWindow(candidates: [dragged, behind], cursor: CGPoint(x: 700, y: 450), press: press)
        #expect(hit?.id == 2)
    }

    @Test func toleratesTheCursorJustOutsideTheEdge() {
        // 窗口顶到屏幕边走不动了，光标刚出去一点：放宽一圈仍然算在它上面
        let justOutside = CGPoint(x: dragged.bounds.maxX + 20, y: 450)
        let hit = LiveWindowProbe.pickWindow(candidates: [dragged, behind], cursor: justOutside, press: press)
        #expect(hit?.id == 2)
    }

    @Test func fallsBackToThePressPointWhenTheCursorIsOnNothing() {
        let faraway = CGPoint(x: 5000, y: 5000)
        let hit = LiveWindowProbe.pickWindow(candidates: [dragged, behind], cursor: faraway, press: press)
        #expect(hit?.id == 1)
    }

    @Test func frontToBackBreaksTies() {
        // 两个窗口都罩着光标：取前面的
        let hit = LiveWindowProbe.pickWindow(candidates: [behind, dragged], cursor: CGPoint(x: 700, y: 450), press: press)
        #expect(hit?.id == 1)
    }

    @Test func returnsNilWhenNothingIsNear() {
        let hit = LiveWindowProbe.pickWindow(candidates: [dragged, behind],
                                             cursor: CGPoint(x: 5000, y: 5000), press: CGPoint(x: -5000, y: 5000))
        #expect(hit?.id == nil)
    }
}
