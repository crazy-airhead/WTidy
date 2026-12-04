import Testing
import CoreGraphics
import Foundation
import ApplicationServices
@testable import WTidy

// 拖拽检测状态机：AX 通知主路径 + 左键轮询兜底路径。
// 系统依赖（左键状态 / 光标位置 / 窗口定位与实时位置 / 异步解析 AX 窗口 / 时钟 / 日志）全部换成
// 假实现，不发任何 AX 请求。时钟由测试推进，「停滞」「卡顿」判定不依赖真实时间间隔。

/// 窗口替身：element 指向测试进程自身，只用来比较身份，不读任何属性
private func stubWindow(pidOffset: Int32 = 0) -> AXWindow {
    AXWindow(element: AXUIElementCreateApplication(getpid() + pidOffset), pid: getpid())
}

private let size = CGSize(width: 400, height: 300)
private func frame(_ origin: CGPoint, _ sz: CGSize = size) -> CGRect {
    CGRect(origin: origin, size: sz)
}

/// 假环境 + 事件记录
private final class DragHarness {
    var down = false
    var cursor = CGPoint(x: 100, y: 100)
    var now = Date(timeIntervalSince1970: 1_000)
    /// 窗口不可吸附的原因（nil = 可吸附），通知路径用
    var rejectReason: String?
    /// 兜底探测：窗口服务器定位到的窗口位置（nil = 定位不到）
    var locatedFrame: CGRect?
    /// 兜底探测：窗口此刻的实时位置（nil = 读不到）
    var liveFrame: CGRect?
    /// 兜底探测：异步解析 AX 窗口的结果（nil = 解析不到）
    var resolveResult: ResolvedWindow?
    /// true = 解析不立刻回调，等测试调用 resolveNow()
    var resolveAsync = false
    var pendingResolves: [(ResolvedWindow?) -> Void] = []
    var resolveCalls = 0
    /// 兜底探测每次定位拿到的参数（光标位置、按下点）
    var locateArgs: [(cursor: CGPoint, press: CGPoint)] = []
    var logs: [String] = []

    let window = stubWindow()
    let recorder = Recorder()
    let watcher = WindowWatcher()

    init() {
        resolveResult = ResolvedWindow(window: window, rejection: nil, reportedFrame: nil)
        watcher.env.leftButtonDown = { [unowned self] in down }
        watcher.env.mouseLocation = { [unowned self] in cursor }
        watcher.env.now = { [unowned self] in now }
        watcher.env.log = { [unowned self] in logs.append($0) }
        watcher.env.locateWindow = { [unowned self] cursor, press in
            locateArgs.append((cursor, press))
            return locatedFrame
        }
        watcher.env.windowFrame = { [unowned self] in liveFrame }
        watcher.env.resolveWindow = { [unowned self] completion in
            resolveCalls += 1
            if resolveAsync { pendingResolves.append(completion) } else { completion(resolveResult) }
        }
        watcher.delegate = recorder
    }

    deinit { watcher.stop() }

    /// 喂一条「窗口移到 origin」的 moved 通知（可否吸附已由「后台」查好）
    func notify(_ origin: CGPoint) {
        watcher.registerMove(window, frame: frame(origin), rejection: rejectReason)
    }

    /// 窗口服务器定位到的窗口（candidateSize 用于模拟定位时就已被缩小的窗口）
    func setLocated(_ origin: CGPoint, size locatedSize: CGSize = size) {
        locatedFrame = CGRect(origin: origin, size: locatedSize)
    }

    /// 窗口此刻的实时位置（candidateSize 用于模拟拖边角调大小）
    func setLive(_ origin: CGPoint, size candidateSize: CGSize = size) {
        liveFrame = frame(origin, candidateSize)
    }

    /// 让挂起的异步解析全部回调
    func resolveNow() {
        let callbacks = pendingResolves
        pendingResolves = []
        callbacks.forEach { $0(resolveResult) }
    }

    /// 推进假时钟
    func advance(_ interval: TimeInterval) {
        now = now.addingTimeInterval(interval)
    }
}

private final class Recorder: WindowWatcherDelegate {
    var began: [(window: AXWindow, originalFrame: CGRect)] = []
    var ticks = 0
    var ended: [CGPoint] = []
    var cancelled = 0

    func dragDidBegin(_ window: AXWindow, originalFrame: CGRect) { began.append((window, originalFrame)) }
    func dragTick(cursor: CGPoint) { ticks += 1 }
    func dragDidEnd(cursor: CGPoint, window: AXWindow?) { ended.append(cursor) }
    func dragDidCancel() { cancelled += 1 }
}

@Suite(.serialized)
struct WindowWatcherTests {

    // MARK: - 通知主路径

    @Test func twoMovesBeyondThresholdActivate() {
        let h = DragHarness()
        h.down = true
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 130, y: 130))
        #expect(h.recorder.began.count == 1)
        #expect(h.recorder.began.first?.originalFrame.origin == CGPoint(x: 100, y: 100))
        #expect(h.watcher.isActive)
    }

    @Test func shortMovesDoNotActivate() {
        let h = DragHarness()
        h.down = true
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 110, y: 100))   // 位移 10pt：次数够、距离不够
        #expect(h.recorder.began.isEmpty)
    }

    @Test func movesWithoutButtonAreIgnored() {
        // 程序挪窗 / 吸附动画：左键没按下，位移再大也不算拖拽
        let h = DragHarness()
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 400, y: 400))
        h.notify(CGPoint(x: 900, y: 900))
        #expect(h.recorder.began.isEmpty)
        #expect(!h.watcher.isActive)
    }

    @Test func releaseBeforeThresholdDiscardsSession() {
        // 轻点微拖后松手：残留的 firstFrame 不能拖累下一次拖拽
        let h = DragHarness()
        h.down = true
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 105, y: 105))
        h.down = false
        h.watcher.poll()
        #expect(h.recorder.began.isEmpty)
        #expect(!h.watcher.isActive)

        h.down = true
        h.notify(CGPoint(x: 105, y: 105))
        h.notify(CGPoint(x: 135, y: 135))
        #expect(h.recorder.began.count == 1)
        #expect(h.recorder.began.first?.originalFrame.origin == CGPoint(x: 105, y: 105))
    }

    @Test func releaseEndsActiveDrag() {
        let h = DragHarness()
        h.down = true
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 130, y: 130))
        h.cursor = CGPoint(x: 700, y: 500)
        h.watcher.poll()   // active 期：每拍把光标位置报给 delegate
        #expect(h.recorder.ticks == 1)
        h.down = false
        h.watcher.poll()
        #expect(h.recorder.ended == [CGPoint(x: 700, y: 500)])
        #expect(!h.watcher.isActive)
    }

    @Test func dragTicksStayAt30Hz() {
        // 出条后轮询仍是 60Hz（松手要跟手），光标位置只按 30Hz 报给 Overlay
        let h = DragHarness()
        h.down = true
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 130, y: 130))
        h.watcher.poll()                       // 第一拍照常报
        #expect(h.recorder.ticks == 1)
        h.advance(0.01)
        h.watcher.poll()                       // 下一拍（16ms 后）：不报
        #expect(h.recorder.ticks == 1)
        h.advance(0.024)
        h.watcher.poll()                       // 离上次 34ms：报
        #expect(h.recorder.ticks == 2)
    }

    @Test func trailingNotificationAfterReleaseEndsDrag() {
        // 松手后才到达的收尾通知（落位回弹）：等同松手，照常评估吸附
        let h = DragHarness()
        h.down = true
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 130, y: 130))
        h.down = false
        h.notify(CGPoint(x: 132, y: 132))
        #expect(h.recorder.ended.count == 1)
        #expect(!h.watcher.isActive)
    }

    @Test func cancelClearsActiveDrag() {
        let h = DragHarness()
        h.down = true
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 130, y: 130))
        h.watcher.cancel()
        #expect(h.recorder.cancelled == 1)
        #expect(!h.watcher.isActive)
        h.down = false
        h.watcher.poll()
        #expect(h.recorder.ended.isEmpty)   // 已取消的拖拽不再走松手评估
    }

    @Test func unSnappableWindowIsRejectedWithReason() {
        let h = DragHarness()
        h.down = true
        h.rejectReason = "subrole=AXDialog"
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 130, y: 130))
        #expect(h.recorder.began.isEmpty)
        #expect(h.logs.contains { $0.contains("窗口不可吸附") && $0.contains("subrole=AXDialog") })
    }

    @Test func activeDragIgnoresMovesOfOtherWindowElements() {
        // 活动拖拽期间，别的窗口元素的位移通知不该拆掉会话
        //（兜底路径与通知链各自取到的 AX 元素身份未必一致，迟到的通知会走这里）
        let h = DragHarness()
        h.down = true
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 130, y: 130))      // 激活
        let other = stubWindow(pidOffset: 1)
        h.watcher.registerMove(other, frame: frame(CGPoint(x: 500, y: 500)), rejection: nil)
        #expect(h.watcher.isActive)
        #expect(h.recorder.began.count == 1)
        #expect(h.recorder.cancelled == 0)
        h.down = false
        h.watcher.poll()
        #expect(h.recorder.ended.count == 1)   // 照常松手评估吸附，图标条有人收
    }

    @Test func isDraggingOnlyForTheActiveSessionWindow() {
        // 拖拽途中监听链报告「聚焦窗口」：正是正在拖的窗口就不算焦点切走
        let h = DragHarness()
        #expect(!h.watcher.isDragging(h.window))
        h.down = true
        h.notify(CGPoint(x: 100, y: 100))
        #expect(!h.watcher.isDragging(h.window))   // watching 还没出条，不算
        h.notify(CGPoint(x: 130, y: 130))
        #expect(h.watcher.isDragging(h.window))
        #expect(!h.watcher.isDragging(stubWindow(pidOffset: 1)))
    }

    @Test func acceptsMovesOnlyWhileTheyCouldMatter() {
        // 通知只在用得上时才值得去读 AX：左键按着，或已有会话在等位移。
        // 松手后的迟到通知（吸附动画、Chromium 系补发的）一律不读
        let h = DragHarness()
        #expect(!h.watcher.acceptsMoves)
        h.down = true
        #expect(h.watcher.acceptsMoves)
        h.notify(CGPoint(x: 100, y: 100))
        h.down = false
        #expect(h.watcher.acceptsMoves)        // 会话还在等第二条位移
        h.watcher.poll()                       // 松手被看到，会话丢弃
        #expect(!h.watcher.acceptsMoves)
    }

    // MARK: - 诊断留痕

    @Test func lateMoveAfterReleaseIsLogged() {
        // Chromium 系快速拖动：moved 通知松手后才到。留痕，日志里能直接看到原因
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.down = false
        h.watcher.poll()                       // 松手
        h.advance(0.3)
        h.notify(CGPoint(x: 300, y: 300))
        #expect(h.logs.contains { $0.contains("松手后才到达移动通知") })
        #expect(h.recorder.began.isEmpty)
    }

    @Test func routineMovesLongAfterReleaseAreNotLogged() {
        // 吸附动画、程序挪窗：左键没按下的常态位移，不该被当成迟到的通知刷屏
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.down = false
        h.watcher.poll()
        h.advance(5)
        h.notify(CGPoint(x: 300, y: 300))
        #expect(!h.logs.contains { $0.contains("松手后才到达移动通知") })
    }

    @Test func notificationDroppedAtTheGateIsStillLogged() {
        // 入口闸门丢掉的通知（不读 AX）也要过一眼：松手后才到的 moved 正是「拖了却没出条」的证据
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.down = false
        h.watcher.poll()
        h.advance(0.3)
        h.watcher.noteDroppedMove(h.window)
        #expect(h.logs.contains { $0.contains("松手后才到达移动通知") })
    }

    @Test func activationLogCarriesPressLatency() {
        // 轮询先看到按下时，判定成立的日志带上「按下后 Nms」
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.advance(0.25)
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 130, y: 130))
        #expect(h.logs.contains { $0.contains("按下后 250ms") })
    }

    @Test func lateMoveAfterSuccessfulDragIsNotLogged() {
        // 识别成功的拖拽松手后，跟着的是吸附动画的位移通知——不算「迟到的通知」
        let h = DragHarness()
        h.down = true
        h.watcher.poll()                       // 按下
        h.notify(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 130, y: 130))      // 激活
        h.down = false
        h.watcher.poll()                       // 松手
        h.advance(0.3)
        h.notify(CGPoint(x: 60, y: 60))        // 吸附动画
        #expect(!h.logs.contains { $0.contains("松手后才到达移动通知") })
    }

    @Test func mainThreadStallDuringPressIsLogged() {
        // 按住期间两拍之间隔太久 = 主线程被卡住，这段时间看不到按下也发现不了窗口在动
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.advance(1)
        h.watcher.poll()
        #expect(h.logs.contains { $0.contains("主线程卡顿 1000ms") })
    }

    @Test func idleGapsAreNotReportedAsStalls() {
        // 没按住鼠标时，隔多久都不算卡顿（那是常态空闲）
        let h = DragHarness()
        h.watcher.poll()
        h.advance(5)
        h.watcher.poll()
        #expect(!h.logs.contains { $0.contains("主线程卡顿") })
    }

    // MARK: - 兜底轮询路径（通知链没触发）

    @Test func probeTakesOverWhenNotificationsNeverArrive() {
        let h = DragHarness()
        h.down = true
        h.watcher.poll()                       // 按下沿：记下起点
        h.setLocated(CGPoint(x: 100, y: 100))  // 窗口此刻（按下点处）
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()                       // 光标已位移：定位窗口，记下原点
        #expect(h.recorder.began.isEmpty)

        h.setLive(CGPoint(x: 150, y: 150))
        h.watcher.poll()                       // 窗口跟着动了 → 解析 AX 窗口 → 起会话并当场激活
        #expect(h.recorder.began.count == 1)
        #expect(h.recorder.began.first?.window === h.window)
        // originalFrame 是按下时的位置，不是定位 / 激活时已经拖出去的位置（恢复原位置要靠它）
        #expect(h.recorder.began.first?.originalFrame.origin == CGPoint(x: 100, y: 100))
        #expect(h.logs.contains { $0.contains("兜底探测接管") })

        h.down = false
        h.watcher.poll()
        #expect(h.recorder.ended.count == 1)   // 兜底起的拖拽，松手同样走吸附评估
    }

    @Test func probeWaitsForFullThresholdOnSlowDrags() {
        // 慢速拖动：确认窗口在动的那一刻，离按下位置还不到 24pt → 不提前激活
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 115, y: 100)     // 光标走了 15pt：开始探测
        h.watcher.poll()                       // 定位窗口
        h.setLive(CGPoint(x: 115, y: 100))
        h.watcher.poll()                       // 在动 → 起会话；离按下位置才 15pt
        #expect(h.recorder.began.isEmpty)
        #expect(h.logs.contains { $0.contains("兜底探测接管") })

        h.setLive(CGPoint(x: 140, y: 100))
        h.watcher.poll()                       // 走满 24pt → 激活
        #expect(h.recorder.began.count == 1)
        #expect(h.recorder.began.first?.originalFrame.origin == CGPoint(x: 100, y: 100))
    }

    @Test func probeIgnoresDragsThatDoNotMoveTheWindow() {
        // 框选文字 / 拖滑块：光标走得再远，窗口不动就不出图标条
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.setLive(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()                       // 定位窗口
        h.cursor = CGPoint(x: 400, y: 400)
        h.watcher.poll()
        #expect(h.recorder.began.isEmpty)
        #expect(h.resolveCalls == 0)           // 没确认在拖，不去碰 AX

        // 走出放弃距离后，同一次按压内窗口才开始动也不再探测
        h.setLive(CGPoint(x: 120, y: 120))
        h.watcher.poll()
        h.setLive(CGPoint(x: 180, y: 180))
        h.watcher.poll()                       // 若没放弃，这两拍足以激活
        #expect(h.recorder.began.isEmpty)
        // 全程没起过会话：松手不该留下「未达阈值即松手」这种像是拖拽没成的痕迹
        h.down = false
        h.watcher.poll()
        #expect(!h.logs.contains { $0.contains("未达阈值即松手") })

        // 松手后重新按下：探测恢复
        h.down = true
        h.watcher.poll()                       // 新的按下点 (400,400)
        h.cursor = CGPoint(x: 450, y: 450)
        h.setLocated(CGPoint(x: 100, y: 100))
        h.setLive(CGPoint(x: 100, y: 100))
        h.watcher.poll()
        h.setLive(CGPoint(x: 160, y: 160))
        h.watcher.poll()
        #expect(h.recorder.began.count == 1)
    }

    @Test func probeWaitsForReadableCandidate() {
        // 切前台 app 的瞬间常定位不到窗口：等下一拍，而不是就此放弃
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()                       // 定位不到：不报错、不放弃
        #expect(h.recorder.began.isEmpty)

        h.setLocated(CGPoint(x: 100, y: 100))
        h.watcher.poll()                       // 定位到了
        h.setLive(CGPoint(x: 180, y: 180))
        h.watcher.poll()                       // 在动 → 起会话并激活（离按下位置已 113pt）
        #expect(h.recorder.began.count == 1)
    }

    @Test func probeGivesUpWhenCandidateStaysUnreadable() {
        // 一直定位不到窗口：走出放弃距离就不再逐拍去查
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.cursor = CGPoint(x: 400, y: 400)
        h.watcher.poll()
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.watcher.poll()                       // 这时才定位到：已放弃，不接管
        h.setLive(CGPoint(x: 160, y: 160))
        h.watcher.poll()
        h.setLive(CGPoint(x: 220, y: 220))
        h.watcher.poll()                       // 若没放弃，这三拍足以激活
        #expect(h.recorder.began.isEmpty)
    }

    @Test func probeIgnoresResizeDrags() {
        // 从左 / 上边或角拖拽调大小：窗口原点也跟着光标动，但对面的边或角钉在原地 → 不是在拖窗口
        //（坐标为 AppKit：原点在左下）
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()                       // 定位窗口
        h.setLive(CGPoint(x: 80, y: 100), size: CGSize(width: 420, height: 300))   // 左边缘
        h.watcher.poll()
        #expect(h.recorder.began.isEmpty)
        #expect(h.resolveCalls == 0)
        #expect(h.logs.contains { $0.contains("兜底探测放弃：在拖边角调大小") })

        h.setLive(CGPoint(x: 140, y: 140))     // 已放弃：之后原样拖动也不再探测
        h.watcher.poll()
        #expect(h.recorder.began.isEmpty)
    }

    @Test func probeIgnoresEveryCornerResize() {
        // 四个角、左 / 上边缘：原点会动的几种调大小，每一种都有不动的角
        let resizes: [(origin: CGPoint, size: CGSize)] = [
            (CGPoint(x: 80, y: 80), CGSize(width: 420, height: 320)),    // 左下角
            (CGPoint(x: 80, y: 100), CGSize(width: 420, height: 300)),   // 左边缘
            (CGPoint(x: 100, y: 80), CGSize(width: 400, height: 320)),   // 下边缘：原点下移、向上长高
        ]
        for (origin, newSize) in resizes {
            let h = DragHarness()
            h.down = true
            h.watcher.poll()
            h.setLocated(CGPoint(x: 100, y: 100))
            h.cursor = CGPoint(x: 150, y: 150)
            h.watcher.poll()                   // 定位窗口
            h.setLive(origin, size: newSize)
            h.watcher.poll()
            h.setLive(CGPoint(x: 150, y: 150), size: newSize)
            h.watcher.poll()                   // 若没放弃，这两拍足以接管
            #expect(h.recorder.began.isEmpty, "\(origin) \(newSize)")
            #expect(h.resolveCalls == 0, "\(origin) \(newSize)")
        }
    }

    @Test func probeIgnoresResizesThatKeepTheOrigin() {
        // 右 / 上边缘调大小：原点根本不动，和框选一样按「窗口没跟手」处理
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()                       // 定位窗口
        h.setLive(CGPoint(x: 100, y: 100), size: CGSize(width: 420, height: 300))
        h.watcher.poll()
        h.setLive(CGPoint(x: 100, y: 100), size: CGSize(width: 420, height: 330))
        h.watcher.poll()
        h.cursor = CGPoint(x: 300, y: 300)
        h.watcher.poll()                       // 光标走出放弃距离，窗口原点没动过
        #expect(h.recorder.began.isEmpty)
        #expect(h.resolveCalls == 0)
    }

    @Test func probeKeepsFollowingWhenTheSystemShrinksTheWindow() {
        // 从大屏挪到小屏：窗口比目标屏大，系统在越界时把它缩小。原点照常跟着光标走，
        // 没有哪个角是不动的 → 仍是拖窗口，不能当成调大小而放弃
        let big = CGSize(width: 1920, height: 1047), small = CGSize(width: 1512, height: 949)
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: -1800, y: 20), size: big)
        h.cursor = CGPoint(x: -1700, y: 30)
        h.watcher.poll()                       // 定位窗口
        h.setLive(CGPoint(x: -1100, y: 30), size: small)   // 越界：挪了 600pt，同时被缩小
        h.watcher.poll()
        #expect(h.recorder.began.count == 1)
        #expect(h.logs.contains { $0.contains("兜底探测接管") })
        #expect(h.logs.contains { $0.contains("窗口在拖动中改变尺寸 1920×1047 → 1512×949") })
        #expect(!h.logs.contains { $0.contains("兜底探测放弃") })
        // 恢复原位置要用缩小前的尺寸
        #expect(h.recorder.began.first?.originalFrame.size == big)
    }

    @Test func probeIsNotFooledWhenTheShrinkLandsWhileNothingMoves() {
        // 窗口的位置由窗口服务器实时更新，尺寸变化要等目标 app 自己处理，可能晚一拍：
        // 光标停住、窗口也停住的那一拍尺寸才变（左上角「没动」）——不能当成角上的调大小
        let shrunk = CGSize(width: 380, height: 280)
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()                       // 定位窗口
        h.cursor = CGPoint(x: 155, y: 155)
        h.watcher.poll()                       // 光标又动了（离按下点 78pt，没到放弃距离），窗口还没跟上
        h.setLive(CGPoint(x: 100, y: 100), size: shrunk)
        h.watcher.poll()                       // 窗口没挪，只是变小了
        #expect(!h.logs.contains { $0.contains("兜底探测放弃") })

        h.cursor = CGPoint(x: 160, y: 160)
        h.setLive(CGPoint(x: 110, y: 110), size: shrunk)
        h.watcher.poll()                       // 窗口跟上来 → 照常接管
        #expect(h.recorder.began.count == 1)
        #expect(h.recorder.began.first?.originalFrame.size == size)   // 定位时的尺寸
    }

    @Test func probeLocatesByTheCursorNotThePressPoint() {
        // 快速拖动：轮询看到按下时光标已经走出去，定位时窗口更是早就甩开了按下点——
        // 被拖的窗口始终在光标下，定位要拿光标此刻的位置去找
        let h = DragHarness()
        h.down = true
        h.watcher.poll()                       // 按下点 (100,100)
        h.setLocated(CGPoint(x: 420, y: 600))
        h.cursor = CGPoint(x: 600, y: 700)
        h.watcher.poll()
        #expect(h.locateArgs.count == 1)
        #expect(h.locateArgs.first?.cursor == CGPoint(x: 600, y: 700))
        #expect(h.locateArgs.first?.press == CGPoint(x: 100, y: 100))

        h.setLive(CGPoint(x: 460, y: 620))
        h.watcher.poll()
        #expect(h.recorder.began.count == 1)
    }

    @Test func probeLogsWhyItGivesUp() {
        // 放弃探测要留痕：拖窗口时没出条，日志里要能直接看到卡在哪一步
        let h = DragHarness()
        h.down = true
        h.watcher.poll()
        h.cursor = CGPoint(x: 400, y: 400)     // 光标附近一直定位不到窗口
        h.watcher.poll()
        #expect(h.logs.contains { $0.contains("兜底探测放弃：光标附近找不到前台 app 的窗口") })
    }

    @Test func probeDoesNotInterfereWhenNotificationsTrackTheDrag() {
        // 通知链正常推进：探测保持待命，不查窗口、不抢着激活
        let h = DragHarness()
        h.down = true
        h.watcher.poll()                       // 空闲轮询先于第一条通知看到按下
        h.cursor = CGPoint(x: 150, y: 150)
        h.setLocated(CGPoint(x: 100, y: 100))
        h.notify(CGPoint(x: 100, y: 100))      // 通知链起会话
        h.notify(CGPoint(x: 105, y: 105))      // 未达阈值
        // 窗口其实在动（真实拖拽中如此）：若探测不等停滞就插手，两拍内就会接管激活
        h.setLive(CGPoint(x: 300, y: 300))
        h.watcher.poll()
        h.setLive(CGPoint(x: 360, y: 360))
        h.watcher.poll()
        #expect(h.recorder.began.isEmpty)
        #expect(!h.logs.contains { $0.contains("兜底探测接管") })

        h.notify(CGPoint(x: 130, y: 130))      // 通知链自己走完阈值
        #expect(h.recorder.began.count == 1)
        #expect(h.recorder.began.first?.originalFrame.origin == CGPoint(x: 100, y: 100))
        #expect(!h.logs.contains { $0.contains("兜底探测接管") })
    }

    @Test func probeRescuesStalledNotificationSession() {
        // 通知链起了会话后断了（监听被拆 / 通知丢失）：停滞超过阈值，探测接手继续喂位移
        let h = DragHarness()
        h.down = true
        h.notify(CGPoint(x: 100, y: 100))      // 通知链起会话
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()                       // 按下沿：记下起点
        h.cursor = CGPoint(x: 200, y: 200)
        h.setLocated(CGPoint(x: 160, y: 160))
        h.setLive(CGPoint(x: 160, y: 160))
        h.watcher.poll()                       // 光标已动、窗口也在动，但通知刚到、尚未停滞：探测不动
        h.setLive(CGPoint(x: 220, y: 220))
        h.watcher.poll()                       // 若不设停滞门槛，这两拍就会接管
        #expect(h.recorder.began.isEmpty)
        #expect(!h.logs.contains { $0.contains("兜底探测接管") })

        h.advance(WindowWatcher.stallInterval + 0.05)
        h.watcher.poll()                       // 停滞：定位窗口
        h.setLive(CGPoint(x: 280, y: 280))
        h.watcher.poll()                       // 窗口跟手 → 喂给同一会话：相对首个位移 254pt 过阈值
        #expect(h.recorder.began.count == 1)
        #expect(h.recorder.began.first?.originalFrame.origin == CGPoint(x: 100, y: 100))
    }

    // MARK: - 兜底路径的 AX 窗口解析（异步、限时）

    @Test func probeResolvesWindowOffTheMainThread() {
        // 目标 app 正被拖动、AX 读取慢：解析期间不出条也不停轮询，解析回来用最新位置激活
        let h = DragHarness()
        h.resolveAsync = true
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()                       // 定位
        h.setLive(CGPoint(x: 150, y: 150))
        h.watcher.poll()                       // 确认在动 → 发起解析
        #expect(h.resolveCalls == 1)
        #expect(h.recorder.began.isEmpty)
        #expect(!h.watcher.isActive)

        h.setLive(CGPoint(x: 170, y: 170))
        h.watcher.poll()                       // 解析期间继续记最新位置，不重复发起
        #expect(h.resolveCalls == 1)

        h.resolveNow()
        #expect(h.recorder.began.count == 1)
        // 首帧折回按下时的位置：窗口此刻 (170,170)、光标此刻 (150,150)、按下点 (100,100) → (120,120)
        #expect(h.recorder.began.first?.originalFrame.origin == CGPoint(x: 120, y: 120))
        #expect(h.recorder.began.first?.window === h.window)
    }

    @Test func releaseBeforeResolveCompletesDiscardsTheResult() {
        let h = DragHarness()
        h.resolveAsync = true
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()
        h.setLive(CGPoint(x: 150, y: 150))
        h.watcher.poll()                       // 发起解析
        h.down = false
        h.watcher.poll()                       // 解析还没回来就松手
        h.resolveNow()
        #expect(h.recorder.began.isEmpty)
        #expect(!h.watcher.isActive)
    }

    @Test func probeRetriesResolveThenGivesUpAfterTheWindow() {
        let h = DragHarness()
        h.resolveResult = nil                  // 目标 app 忙：读不到聚焦窗口
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()
        h.setLive(CGPoint(x: 150, y: 150))
        h.watcher.poll()
        #expect(h.resolveCalls == 1)
        h.setLive(CGPoint(x: 180, y: 180))
        h.watcher.poll()
        #expect(h.resolveCalls == 2)           // 限时内接着试
        // 重试窗口从第一次发起算起：过了就放弃，不再去读
        h.advance(WindowWatcher.resolveRetryWindow + 0.1)
        h.setLive(CGPoint(x: 220, y: 220))
        h.watcher.poll()
        #expect(h.resolveCalls == 3)
        h.setLive(CGPoint(x: 260, y: 260))
        h.watcher.poll()
        #expect(h.resolveCalls == 3)
        #expect(h.recorder.began.isEmpty)
    }

    @Test func probeRejectsUnsnappableResolvedWindow() {
        let h = DragHarness()
        h.resolveResult = ResolvedWindow(window: h.window, rejection: "subrole=AXDialog", reportedFrame: nil)
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()
        h.setLive(CGPoint(x: 150, y: 150))
        h.watcher.poll()
        #expect(h.recorder.began.isEmpty)
        #expect(h.logs.contains { $0.contains("窗口不可吸附") && $0.contains("subrole=AXDialog") })
    }

    @Test func probeLogsReportedPositionLag() {
        // AX 自报的位置和窗口服务器的实时位置差得多 = 这个 app 的位置报得滞后，留痕
        let h = DragHarness()
        h.resolveResult = ResolvedWindow(window: h.window, rejection: nil,
                                         reportedFrame: frame(CGPoint(x: 500, y: 500)))
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()
        h.setLive(CGPoint(x: 150, y: 150))
        h.watcher.poll()
        #expect(h.recorder.began.count == 1)
        #expect(h.logs.contains { $0.contains("AX 自报位置比实际滞后") })
    }

    @Test func notificationActivationDuringResolveWins() {
        // 解析还没回来，通知链自己走完了阈值：迟到的解析结果不再另起会话
        let h = DragHarness()
        h.resolveAsync = true
        h.down = true
        h.watcher.poll()
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()
        h.setLive(CGPoint(x: 150, y: 150))
        h.watcher.poll()                       // 发起解析
        h.notify(CGPoint(x: 130, y: 130))
        h.notify(CGPoint(x: 170, y: 170))      // 通知链激活
        #expect(h.recorder.began.count == 1)
        h.resolveNow()
        #expect(h.recorder.began.count == 1)
        #expect(h.watcher.isActive)
    }

    @Test func notificationSessionStartedDuringResolveIsKept() {
        // 解析期间通知链起了会话（还没激活）：迟到的解析结果不能把会话推倒重来——
        // 否则 originalFrame 变成拖动途中的位置，恢复原位置就错了
        let h = DragHarness()
        h.resolveAsync = true
        h.down = true
        h.watcher.poll()                       // 按下点 (100,100)
        h.setLocated(CGPoint(x: 100, y: 100))
        h.cursor = CGPoint(x: 150, y: 150)
        h.watcher.poll()
        h.setLive(CGPoint(x: 150, y: 150))
        h.watcher.poll()                       // 发起解析
        h.notify(CGPoint(x: 100, y: 100))      // 通知链起会话：拖动前的位置
        h.resolveNow()                         // 解析回来：不另起会话
        #expect(h.recorder.began.isEmpty)
        h.notify(CGPoint(x: 140, y: 140))      // 通知链继续：位移 56pt → 激活
        #expect(h.recorder.began.count == 1)
        #expect(h.recorder.began.first?.originalFrame.origin == CGPoint(x: 100, y: 100))
    }
}

// MARK: - AccessibilityService：moved 通知的后台读取合并

@Suite(.serialized)
struct AXReadCoalescingTests {
    /// 记录「派到后台的任务」和「真正执行的读取」，由测试驱动
    private final class ReadLog {
        var reads: [pid_t] = []
        var queued: [() -> Void] = []
        /// 队列空了报失败而不是 removeFirst 崩溃：崩溃会把整个测试进程带走
        func runNext() {
            guard !queued.isEmpty else { Issue.record("后台队列里没有任务可执行"); return }
            queued.removeFirst()()
        }
    }

    /// 不碰 AX、不派线程：后台队列和主线程回跳都记到 log 里
    @MainActor
    private func makeService(_ log: ReadLog) -> AccessibilityService {
        let service = AccessibilityService()
        service.offload = { log.queued.append($0) }
        service.onMain = { $0() }
        service.moveReader = { _, pid, _, _ in
            log.reads.append(pid)
            return AccessibilityService.MoveSample(
                window: AXWindow(element: AXUIElementCreateApplication(pid), pid: pid),
                frame: nil, snap: .unknown)
        }
        return service
    }

    @MainActor @Test func burstKeepsOnlyTheNewestNotification() {
        // 通知来得比读得快（Chromium 系补发一串）：只留最新一条，不排队积压
        let log = ReadLog()
        let service = makeService(log)
        var delivered = 0
        for i in 1...5 {
            service.readMove(element: AXUIElementCreateApplication(pid_t(i)), pid: pid_t(i),
                             checkSnappable: false) { _ in delivered += 1 }
        }
        #expect(log.queued.count == 1)         // 第一条在读，后四条只留最后一条
        log.runNext()             // 读完第一条
        #expect(log.reads == [1])
        #expect(delivered == 1)
        #expect(log.queued.count == 1)         // 接着读的是第 5 条，中间三条被覆盖
        log.runNext()
        #expect(log.reads == [1, 5])
        #expect(delivered == 2)
        #expect(log.queued.isEmpty)
    }

    @MainActor @Test func steadyStreamReadsEverything() {
        // 读得过来（原生应用）：每条通知都读、都送
        let log = ReadLog()
        let service = makeService(log)
        var delivered = 0
        for i in 1...3 {
            service.readMove(element: AXUIElementCreateApplication(pid_t(i)), pid: pid_t(i),
                             checkSnappable: false) { _ in delivered += 1 }
            log.runNext()
        }
        #expect(log.reads == [1, 2, 3])
        #expect(delivered == 3)
    }
}
