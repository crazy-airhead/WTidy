import Foundation
import AppKit
import CoreGraphics

/// 兜底探测解析出的操作窗口
struct ResolvedWindow {
    let window: AXWindow
    /// 不可吸附的原因；nil = 可吸附
    let rejection: String?
    /// AX 自报的窗口位置，仅诊断用（和窗口服务器的实时位置比出滞后量）
    let reportedFrame: CGRect?
}

/// 拖拽检测状态机。
///
/// 输入有两路，汇入同一状态机（registerMove）：
/// 1. AX 的 windowMoved 通知——主路径，原生应用一拖即达；
/// 2. 兜底轮询——左键按住、光标已位移，而通知链迟迟没有进展时，直接看窗口服务器的
///    实时窗口位置，确认「窗口在跟着鼠标走」。它兜住三件靠不住的事：通知链的前提是
///    事先监听对了那个窗口；Chromium 系（Edge / Electron）自报的 AX 位置滞后，快速拖动
///    时 moved 通知松手后才到；目标 app 被拖动时 AX 读取本身很慢，同步读会把主线程
///    连同这里的轮询一起卡住。所以本状态机的主线程上不做任何 AX 读取——兜底探测的
///    定位与位移只用窗口服务器数据，确认在拖之后才异步去取操作用的 AX 窗口。
///    判断「窗口在跟手」只看原点的位移；尺寸变化按形态区分——边角调大小必有不动的角，
///    从大屏挪到小屏时系统把窗口缩小则没有——后者照样算拖窗口。
///
/// 左键状态用 CGEventSource 轮询（空闲 20Hz，按住 60Hz）——窗口拖拽期间全局鼠标
/// 监听不可靠，这是 macOS 分屏工具的成熟做法。
final class WindowWatcher {
    enum Phase {
        case idle          // 未在拖拽
        case watching      // 按住窗口且开始移动，未达阈值
        case active        // 超过阈值，Overlay 已展示
    }

    /// 系统依赖（测试替换为假实现）
    struct Environment {
        /// 系统级鼠标左键是否按下
        var leftButtonDown: () -> Bool = {
            CGEventSource.buttonState(.combinedSessionState, button: .left)
        }
        var mouseLocation: () -> CGPoint = { NSEvent.mouseLocation }
        var log: (String) -> Void = { AppLog.info($0) }
        var now: () -> Date = { Date() }
        /// 兜底探测用：窗口服务器定位，返回被拖窗口此刻的 frame（定位不到返回 nil）。
        /// 参数是光标此刻的位置和按下点。主线程调用，不碰 AX
        var locateWindow: ((_ cursor: CGPoint, _ press: CGPoint) -> CGRect?)?
        /// 兜底探测用：定位到的窗口此刻的 frame（读不到返回 nil）
        var windowFrame: (() -> CGRect?)?
        /// 兜底探测用：异步取操作用的 AX 窗口，完成后在主线程回调（读不到回调 nil）。
        /// 目标 app 正被拖动时 AX 读取可能很慢，必须放后台，不能卡住这里的轮询
        var resolveWindow: ((@escaping (ResolvedWindow?) -> Void) -> Void)?
    }
    var env = Environment()

    private(set) var phase: Phase = .idle

    /// 判定拖拽成立的阈值：至少 2 次 moved 事件，累计位移 ≥ 24pt
    static let moveCountThreshold = 2
    static let moveDistanceThreshold: CGFloat = 24
    /// 兜底探测：光标离开按下点这么远后才开始定位窗口（过早定位多半还没法确认在拖）
    static let probeTravelThreshold: CGFloat = 12
    /// 兜底探测：光标已走出这么远窗口仍没动 → 不是在拖窗口（框选 / 滑块 / 拖文件），
    /// 本次按压不再探测
    static let probeGiveUpTravel: CGFloat = 80
    /// 确认在拖之后，解析操作用的 AX 窗口最多重试这么久（目标 app 忙时读取会超时）
    static let resolveRetryWindow: TimeInterval = 2
    /// 通知链起了会话却这么久没有新位移 → 视为通知断了，兜底探测接手
    static let stallInterval: TimeInterval = 0.15
    /// 两次轮询间隔超过这个时长说明主线程被卡住了，留痕
    static let stallReportThreshold: TimeInterval = 0.3

    /// 空闲轮询要勤：快速甩一下窗口只有零点几秒，越早看到按下，兜底越来得及
    static let idlePollInterval: TimeInterval = 0.05
    /// 按住期间 60Hz：确认「窗口在跟手」要两拍，拍子越密兜底越早接管（每拍只查窗口服务器，零点几毫秒）
    static let fastPollInterval: TimeInterval = 1.0 / 60.0
    /// 出条之后光标位置报给 Overlay 的频率：它每拍整幅重绘，30Hz 够用
    static let dragTickInterval: TimeInterval = 1.0 / 30.0

    private(set) var window: AXWindow?
    private(set) var originalFrame: CGRect?   // 拖拽开始时的 frame（恢复用）
    private var firstFrame: CGRect?
    private var moveCount = 0
    private var lastMoveAt = Date.distantPast
    private var lastDragTickAt = Date.distantPast

    private var pollTimer: Timer?
    private var idleTimer: Timer?
    private var lastPollAt: Date?

    // MARK: - 兜底探测状态

    private enum Probe {
        case idle         // 左键没按下
        case pending      // 已按下，尚未定位窗口
        case tracking     // 已锁定被拖的窗口并记下原点，逐拍确认窗口是否跟手
        case resolving    // 已确认在拖，正在异步取操作用的 AX 窗口
        case gaveUp       // 本次按压放弃探测
    }
    private var probe: Probe = .idle
    private var probePressPoint: CGPoint?
    private var probePressedAt: Date?
    /// 上一拍窗口的 frame，本拍的变化都相对它判断
    private var probeLastFrame: CGRect?
    /// 定位到窗口时的尺寸：拖动途中窗口可能被系统缩小，起会话时恢复原位置要用原尺寸
    private var probeSizeAtLocate: CGSize?
    private var probeResolveStartedAt = Date.distantPast
    /// 确认在拖之后窗口的最新实时位置（解析期间持续更新，解析完拿它喂给状态机）
    private var probeLiveFrame: CGRect?
    private var probeLogged = false
    private var probeResizedLogged = false
    /// 「不可吸附」诊断日志的限频
    private var lastRejectLogAt = Date.distantPast
    /// 松手时刻：「松手后才到的 moved 通知」诊断只看刚松手的这一小段
    private var lastReleaseAt = Date.distantPast
    private var lastLateMoveLogAt = Date.distantPast
    /// 本次按压是否已识别成拖拽：识别成功后松手，跟着来的是吸附动画的位移，不算迟到通知
    private var lastPressActivated = false

    // 每次拖拽会话的编号，便于日志追踪
    private var dragSession = 0

    var isActive: Bool { phase == .active }

    /// 活动拖拽拖的正是这个窗口
    func isDragging(_ w: AXWindow) -> Bool {
        guard isActive, let cur = window else { return false }
        return CFEqual(cur.ref, w.ref)
    }

    /// moved 通知此刻是否用得上：左键按着（可能起会话），或已有会话在等位移。
    /// 其余通知（松手后的收尾、吸附动画、Chromium 系补发的迟到通知）不必去读 AX
    var acceptsMoves: Bool {
        phase == .watching || env.leftButtonDown()
    }

    /// 窗口不可吸附的原因（可吸附返回 nil）。要读 3 个 AX 属性——别在主线程调
    static func snapRejection(of w: AXWindow) -> String? {
        guard !w.canSnap else { return nil }
        return "subrole=\(w.subrole ?? "nil") 最小化=\(w.isMinimized) 全屏=\(w.isFullScreen)"
    }

    // MARK: - 输入：moved 通知 / 兜底探测喂入的位移

    /// - Parameter rejection: 窗口不可吸附的原因（起会话前必须已由调用方在后台查好）
    func registerMove(_ w: AXWindow, frame: CGRect, rejection: String?) {
        if phase == .idle {
            // 非拖拽位移（程序挪窗 / 吸附动画）：左键没按下就与拖拽无关
            guard env.leftButtonDown() else {
                logLateMove(w)
                return
            }
            if let reason = rejection {
                logRejected(w, reason: reason)
                return
            }
            // 新窗口：起会话
            window = w
            originalFrame = frame
            firstFrame = frame
            moveCount = 1
            lastMoveAt = env.now()
            phase = .watching
            dragSession += 1
            startPolling()   // watching 期也盯左键：松手即丢弃会话，不留旧 firstFrame 给下次拖拽
            return
        }

        guard let cur = window, CFEqual(cur.ref, w.ref) else {
            // 活动拖拽期间不换窗口：兜底路径与通知链各自取到的 AX 元素身份未必一致，
            // 迟到的通知不该把正在进行的拖拽拆掉（拆了图标条就没人收）
            guard phase != .active else { return }
            // 换了窗口：重置
            reset()
            registerMove(w, frame: frame, rejection: rejection)
            return
        }

        // 拖拽进展要求左键仍按住：松手后才到达的收尾事件（落位回弹等）不计入判定
        if !env.leftButtonDown() {
            endProbe()
            lastReleaseAt = env.now()
            if phase == .active {
                finishDrag()   // 已激活：等同松手结束，照常评估吸附
            } else {
                env.log("未达阈值即松手，丢弃 session=\(dragSession)")
                reset()
            }
            return
        }

        moveCount += 1
        lastMoveAt = env.now()
        guard let first = firstFrame else { return }
        let dist = hypot(frame.midX - first.midX, frame.midY - first.midY)
        if phase == .watching,
           moveCount >= WindowWatcher.moveCountThreshold,
           dist >= WindowWatcher.moveDistanceThreshold {
            phase = .active
            lastPressActivated = true
            env.log("拖拽判定成立 session=\(dragSession) 窗口='\(w.title ?? "?")' 位移=\(Int(dist))pt\(pressLatency)")
            delegate?.dragDidBegin(w, originalFrame: originalFrame ?? frame)
            startPolling()
        }
    }

    /// 按住左键时窗口在动却不可吸附：多为面板 / 全屏窗口，属正常；限频留痕，
    /// 方便分辨「窗口确实不可吸附」和「AX 属性读取失败」
    private func logRejected(_ w: AXWindow, reason: String) {
        let now = env.now()
        guard now.timeIntervalSince(lastRejectLogAt) > 2 else { return }
        lastRejectLogAt = now
        env.log("按住拖动但窗口不可吸附，忽略 pid=\(w.pid) \(reason)")
    }

    /// 松手后紧接着到达的 moved 通知：目标 app 自报的 AX 位置滞后（Chromium 系快速拖动的
    /// 典型表现），而且这次按压没被识别成拖拽——正是「拖了却没出条」的直接证据。
    /// 吸附动画、程序挪窗这类常态位移不会触发
    private func logLateMove(_ w: AXWindow) {
        guard !lastPressActivated else { return }
        let now = env.now()
        guard now.timeIntervalSince(lastReleaseAt) < 1.5 else { return }
        guard now.timeIntervalSince(lastLateMoveLogAt) > 2 else { return }
        lastLateMoveLogAt = now
        env.log("松手后才到达移动通知 pid=\(w.pid)：目标 app 自报的窗口位置滞后")
    }

    /// 「按下后 Nms」：轮询先于通知看到按下时才有，用来衡量快速拖动下出条够不够快
    private var pressLatency: String {
        guard let pressedAt = probePressedAt else { return "" }
        let ms = env.now().timeIntervalSince(pressedAt) * 1000
        guard ms >= 0, ms < 10_000 else { return "" }
        return " 按下后 \(Int(ms))ms"
    }

    // MARK: - 轮询

    /// 启动左键状态的低频轮询（兜底路径的入口；AX 通知由 AccessibilityService 另行喂入）
    func start() {
        guard idleTimer == nil else { return }
        let timer = Timer(timeInterval: WindowWatcher.idlePollInterval, repeats: true) { [weak self] _ in
            guard let self, self.pollTimer == nil else { return }   // 快轮询已在跑，不必重复采样
            self.poll()
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    func stop() {
        idleTimer?.invalidate()
        idleTimer = nil
        stopPolling()
        endProbe()
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: WindowWatcher.fastPollInterval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// 轮询采样：快轮询（按住期间 60Hz）与空闲轮询（20Hz）共用
    func poll() {
        let now = env.now()
        let down = env.leftButtonDown()
        // 按住期间两拍之间隔这么久，说明主线程被别的事卡住了（多半是同步 AX 读取），
        // 这段时间里既看不到按下也发现不了窗口在动
        if let last = lastPollAt, probePressPoint != nil || down,
           now.timeIntervalSince(last) > WindowWatcher.stallReportThreshold {
            env.log("⚠️ 主线程卡顿 \(Int(now.timeIntervalSince(last) * 1000))ms：期间无法轮询")
        }
        lastPollAt = now

        guard down else {
            endProbe()
            lastReleaseAt = now
            if phase == .active {
                // 松手 → 结束拖拽，交给 Overlay 决定吸附与否
                finishDrag()
            } else if phase == .watching {
                // watching 期松手：丢弃未成型的会话，避免旧 firstFrame 污染下次拖拽
                env.log("未达阈值即松手，丢弃 session=\(dragSession)")
                reset()
            }
            stopPolling()
            return
        }

        // 按下沿：记下起点，准备兜底探测
        if probePressPoint == nil {
            probePressPoint = env.mouseLocation()
            probePressedAt = now
            probe = .pending
            probeLastFrame = nil
            probeSizeAtLocate = nil
            probeLiveFrame = nil
            probeResolveStartedAt = .distantPast
            probeLogged = false
            probeResizedLogged = false
            // 通知链可能已抢先起了会话甚至激活，那时不清「本次按压已识别」的标记
            if phase == .idle { lastPressActivated = false }
        }
        startPolling()

        guard phase == .active else {
            // 通知链没起会话（idle），或起了却没有进展（探测已在跟 / 停滞超过 stallInterval）→ 兜底探测。
            // 通知链正常推进时不读窗口，探测不添乱
            let stalled = probe == .tracking || probe == .resolving
                || now.timeIntervalSince(lastMoveAt) > WindowWatcher.stallInterval
            if phase == .idle || stalled {
                probeTick()
            }
            return
        }
        // 出条之后轮询照旧 60Hz（松手要跟手），光标位置只按 30Hz 报给 Overlay
        if now.timeIntervalSince(lastDragTickAt) >= WindowWatcher.dragTickInterval {
            lastDragTickAt = now
            delegate?.dragTick(cursor: env.mouseLocation())
        }
    }

    /// 兜底探测的一拍：看被拖的窗口此刻的位置，确认它在跟着光标走
    private func probeTick() {
        guard probe != .idle, probe != .gaveUp,
              let press = probePressPoint, let locate = env.locateWindow else { return }
        // 等异步解析期间只记最新位置，不重复发起
        if probe == .resolving {
            if let frame = env.windowFrame?() { probeLiveFrame = frame }
            return
        }
        let cursor = env.mouseLocation()
        let travel = hypot(cursor.x - press.x, cursor.y - press.y)
        guard travel >= WindowWatcher.probeTravelThreshold else { return }

        if probe == .pending {
            // 候选窗口还定位不到（切前台 app 的瞬间常如此）：下一拍再试，走出放弃距离为止
            guard let frame = locate(cursor, press) else {
                if travel >= WindowWatcher.probeGiveUpTravel {
                    giveUpProbe("光标附近找不到前台 app 的窗口")
                }
                return
            }
            probeLastFrame = frame
            probeSizeAtLocate = frame.size
            probe = .tracking
            return
        }
        guard probe == .tracking, let last = probeLastFrame,
              let frame = env.windowFrame?() else { return }
        let moved = hypot(frame.minX - last.minX, frame.minY - last.minY) >= 1
        let resized = abs(frame.width - last.width) >= 1 || abs(frame.height - last.height) >= 1
        probeLastFrame = frame
        guard moved else {
            // 窗口没跟手：框选 / 拖滑块 / 拖文件（拖右 / 下边缘调大小也是原点不动）。
            // 光标走出放弃距离仍不动，本次按压不再探测
            if travel >= WindowWatcher.probeGiveUpTravel { probe = .gaveUp }
            return
        }
        if resized {
            // 原点动了、尺寸也变、还有角钉在原地：从左 / 上边或角拖拽调大小，不是在拖窗口
            if Self.keepsACornerFixed(before: last, after: frame) {
                giveUpProbe("在拖边角调大小")
                return
            }
            // 窗口照常跟着光标走，只是尺寸变了：多半是从大屏挪到了小屏，系统把它缩小了
            if !probeResizedLogged {
                probeResizedLogged = true
                env.log("兜底探测：窗口在拖动中改变尺寸 \(Int(last.width))×\(Int(last.height)) → \(Int(frame.width))×\(Int(frame.height))")
            }
        }
        if !probeLogged {
            probeLogged = true
            env.log("⚠️ 通知链未触发，兜底探测接管拖拽\(pressLatency) 光标位移 \(Int(travel))pt")
        }
        probeLiveFrame = frame
        if phase == .watching, let cur = window {
            // 通知链已有会话：直接喂实时位置
            registerMove(cur, frame: frame, rejection: nil)
            return
        }
        guard phase == .idle, probe == .tracking, let resolve = env.resolveWindow else { return }
        // 要一个操作用的 AX 窗口：异步限时解析，主线程照常轮询。
        // 重试窗口从本次按压第一次发起算起（否则每试一次都续命，永远不放弃）
        if probeResolveStartedAt == Date.distantPast { probeResolveStartedAt = env.now() }
        probe = .resolving
        resolve { [weak self] result in self?.probeResolved(result) }
    }

    private func probeResolved(_ result: ResolvedWindow?) {
        guard probe == .resolving else { return }     // 期间松过手：迟到的结果作废
        if phase != .idle {
            // 通知链抢先起了会话：之后按「停滞接力」继续盯
            probe = .tracking
            return
        }
        guard let result else {
            // 读不到（目标 app 忙 / 此刻没有聚焦窗口）：限时内下一拍接着试，过了就放弃
            if env.now().timeIntervalSince(probeResolveStartedAt) > WindowWatcher.resolveRetryWindow {
                giveUpProbe("读不到前台 app 的聚焦窗口（已重试 \(Int(WindowWatcher.resolveRetryWindow))s）")
            } else {
                probe = .tracking
            }
            return
        }
        if let reason = result.rejection {
            logRejected(result.window, reason: reason)
            probe = .gaveUp
            return
        }
        if let reported = result.reportedFrame, let live = probeLiveFrame {
            let lag = hypot(reported.minX - live.minX, reported.minY - live.minY)
            if lag > 60 {
                env.log("兜底探测：AX 自报位置比实际滞后 \(Int(lag))pt pid=\(result.window.pid)")
            }
        }
        probe = .tracking
        feedProbe(result.window)
        if phase == .idle { probe = .gaveUp }   // 状态机没收：不再打扰
    }

    /// 把探测确认的位移喂给状态机。首帧用按下时的位置：窗口跟随光标 1:1，把此刻的 frame
    /// 按光标位移折回去，originalFrame（恢复原位置用）才是拖动前的位置；尺寸取定位时的，
    /// 拖动途中窗口可能被系统缩小。紧跟一帧实时位置：离按下位置已经过阈值就当场激活，
    /// 快速甩动不多等一拍
    private func feedProbe(_ w: AXWindow) {
        guard let press = probePressPoint, var frame = probeLiveFrame else { return }
        if let size = probeSizeAtLocate { frame.size = size }
        if phase == .idle {
            let cursor = env.mouseLocation()
            registerMove(w, frame: frame.offsetBy(dx: press.x - cursor.x, dy: press.y - cursor.y), rejection: nil)
        }
        if phase == .watching {
            registerMove(w, frame: frame, rejection: nil)
        }
    }

    /// 本次按压放弃探测，留痕：拖窗口时走到这里就是「没出条」的原因
    private func giveUpProbe(_ reason: String) {
        probe = .gaveUp
        let travel = probePressPoint.map { hypot(env.mouseLocation().x - $0.x, env.mouseLocation().y - $0.y) } ?? 0
        env.log("兜底探测放弃：\(reason)\(pressLatency) 光标位移 \(Int(travel))pt")
    }

    /// 尺寸变了之后，有没有哪个角还钉在原地（容差 1.5pt）。从边 / 角拖拽调大小时，对面的
    /// 边或角一定不动；窗口跟着光标挪动的同时被系统缩小（挪到更小的屏上）则没有不动的角
    static func keepsACornerFixed(before: CGRect, after: CGRect) -> Bool {
        let corners: [(CGRect) -> CGPoint] = [
            { $0.origin }, { CGPoint(x: $0.maxX, y: $0.minY) },
            { CGPoint(x: $0.minX, y: $0.maxY) }, { CGPoint(x: $0.maxX, y: $0.maxY) },
        ]
        return corners.contains { corner in
            let a = corner(before), b = corner(after)
            return hypot(a.x - b.x, a.y - b.y) < 1.5
        }
    }

    /// moved 通知在入口就被丢弃（松手后的收尾、吸附动画、Chromium 系补发的迟到通知）：
    /// 不必读 AX，但要看一眼是不是「松手后才到」——那是拖了却没出条的直接证据
    func noteDroppedMove(_ w: AXWindow) {
        logLateMove(w)
    }

    private func endProbe() {
        probe = .idle
        probePressPoint = nil
        probePressedAt = nil
        probeLastFrame = nil
        probeSizeAtLocate = nil
        probeLiveFrame = nil
    }

    private func finishDrag() {
        stopPolling()
        let cursor = env.mouseLocation()
        let session = dragSession
        let ended = phase == .active
        phase = .idle
        let win = window
        window = nil
        firstFrame = nil
        moveCount = 0
        if ended {
            env.log("拖拽结束 session=\(session)")
            delegate?.dragDidEnd(cursor: cursor, window: win)
        }
    }

    func cancel() {
        guard phase != .idle else { return }
        stopPolling()
        env.log("拖拽取消 session=\(dragSession)")
        phase = .idle
        window = nil
        firstFrame = nil
        moveCount = 0
        delegate?.dragDidCancel()
    }

    private func reset() {
        stopPolling()
        phase = .idle
        window = nil
        firstFrame = nil
        moveCount = 0
    }

    weak var delegate: WindowWatcherDelegate?
}

protocol WindowWatcherDelegate: AnyObject {
    /// 拖拽判定成立（达到阈值），应展示 Overlay
    func dragDidBegin(_ window: AXWindow, originalFrame: CGRect)
    /// 拖拽进行中（30Hz），光标位置更新
    func dragTick(cursor: CGPoint)
    /// 松手，光标位置在此；据此决定吸附或放弃
    func dragDidEnd(cursor: CGPoint, window: AXWindow?)
    /// 拖拽被取消（窗口不可吸附 / 焦点切换）
    func dragDidCancel()
}
