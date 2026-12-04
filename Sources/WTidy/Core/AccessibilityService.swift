import Foundation
import AppKit
import ApplicationServices

/// AX 事件监听服务：盯住前台 app 的聚焦窗口，转发 windowMoved / focusedWindowChanged。
///
/// 原版 Window Tidy 的病根就在这里：observer 挂到 run loop 的 default mode，
/// 而窗口拖拽期间主线程进入 event tracking mode，通知丢失且永不自愈。
/// 本实现：
/// 1. observer source 挂 kCFRunLoopCommonModes（拖拽期间也能收到通知）；
/// 2. 提供事件驱动的 retarget + 看门狗定期 forceRebuild，静默失灵可自愈。
final class AccessibilityService {
    var delegate: ((AccessibilityService.Event) -> Void)?

    private(set) var observedPID: pid_t?
    private var observer: AXObserver?
    private var appElement: AXUIElement?
    private var observedWindow: AXUIElement?
    /// 跨 teardown 保留：上次报告过的聚焦窗口。
    /// 看门狗重建监听链时会重新 observe 同一个窗口，此时不应再发
    /// focusedWindowChanged——否则正在进行的拖拽会被误取消。
    private var lastReportedWindow: AXUIElement?
    /// 聚焦窗口查询的延迟重试。AX 查询是同步 RPC，目标 app 主线程忙
    /// （如正在拖拽）时会瞬时失败；此时立即拆链会让监听断到下次焦点变化
    /// 或看门狗心跳，期间拖动窗口图标条呼不出来。改为退避重试自愈。
    private var focusRetry: DispatchWorkItem?
    private var focusRetryAttempt = 0
    /// 重试退避间隔（累计约 3.75s 后放弃，恢复旧的拆链行为）
    private static let focusRetryDelays: [TimeInterval] = [0.25, 0.5, 1.0, 2.0]
    /// 监听链的代数：每拆一次加一。查询期间链被拆了重建，在途的结果就是旧的，不能采用
    private var observerGeneration = 0
    /// 聚焦窗口查询：放后台、结果回主线程（主线程上不做 AX 读取）
    private lazy var focusQuery = SingleFlightQuery<AXUIElement, AXUIElement?>(offload: self.offload, onMain: self.onMain)

    enum Event {
        case windowDidMove(AXWindow)
        case focusedWindowChanged(AXWindow?)
    }

    // MARK: - 后台 AX 读取

    /// AX 读取专用串行队列。目标 app 忙碌时（正在被拖动的 Chromium 系尤其）一次读取
    /// 可能要几百毫秒；放在主线程会卡住轮询——兜底探测跟着停摆，图标条也不刷新
    private let ioQueue = DispatchQueue(label: "com.allblue.wtidy.ax-io", qos: .userInitiated)
    /// 单次读取的限时（秒）。超时按读不到处理，由调用方决定重试；别让一次读取挂住几秒
    static let readTimeout: Float = 0.5
    /// 测试注入点：把读取任务派到后台队列、把结果送回主线程、真正执行读取
    lazy var offload: (@escaping () -> Void) -> Void = { [ioQueue] in ioQueue.async(execute: $0) }
    var onMain: (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }
    var moveReader: (AXUIElement, pid_t, Bool, CGFloat) -> MoveSample = { element, pid, check, height in
        AccessibilityService.readMoveSample(element: element, pid: pid, checkSnappable: check, primaryHeight: height)
    }

    /// moved 通知对应的那一帧读取结果
    struct MoveSample {
        let window: AXWindow
        let frame: CGRect?
        let snap: SnapCheck
    }

    /// 可否吸附的判定结果；unknown = 这次没查（已有会话在等位移时不必查）
    enum SnapCheck {
        case unknown, ok
        case rejected(String)
    }

    private var moveReadInFlight = false
    private var pendingMoveRead: (element: AXUIElement, pid: pid_t, checkSnappable: Bool, completion: (MoveSample) -> Void)?

    // 通知名（SDK 把 CFSTR 常量导入为 String）
    private static let focusedChanged = kAXFocusedWindowChangedNotification as String
    private static let windowMoved = kAXWindowMovedNotification as String
    private static let elementMoved = kAXMovedNotification as String
    private static let destroyed = kAXUIElementDestroyedNotification as String

    // MARK: - 信任状态

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// 触发系统授权弹窗（不阻塞）
    static func requestTrust() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - 启动 / 重挂

    func start() {
        ActiveInstanceKeeper.retain(self)
        retargetFrontmost(force: true)
    }

    func stop() {
        teardown()
        ActiveInstanceKeeper.release()
    }

    /// 指向当前前台 app；pid 未变时只补挂聚焦窗口
    func retargetFrontmost(force: Bool = false) {
        guard AccessibilityService.isTrusted else { return }
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        let pid = front.processIdentifier
        guard pid != getpid() else { return }

        if force || pid != observedPID {
            // 换没换 app 必须在 teardown 之前判断：teardown 会把 observedPID 清成 nil，
            // 之后再比永远是「换 app」——lastReportedWindow 被无差别清空，
            // 看门狗重建监听链时同一个聚焦窗口会被重新报告，进行中的拖拽被误取消
            let appChanged = pid != observedPID
            teardown()
            if appChanged {
                lastReportedWindow = nil   // 换 app：允许重新报告
            }
            buildObserver(pid: pid)
        } else {
            observeFocusedWindow()
        }
    }

    /// 看门狗用：无条件拆除重建
    func forceRebuild() {
        guard AccessibilityService.isTrusted else { return }
        // 不在这里先 teardown：retargetFrontmost(force:) 内部会拆，且要先于拆链判断
        // 「是否换了 app」（否则 lastReportedWindow 又被无差别清空）；
        // 前台是本应用时它还会原样保留旧监听链，而不是拆了不建
        retargetFrontmost(force: true)
    }

    /// 供快捷键路径使用：当前前台 app 的聚焦窗口
    func frontmostWindow() -> AXWindow? {
        guard AccessibilityService.isTrusted,
              let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = front.processIdentifier
        guard pid != getpid() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let win = axAttributeElement(app, kAXFocusedWindowAttribute as String) else { return nil }
        return AXWindow(element: win, pid: pid)
    }

    var currentFocusedWindow: AXWindow? {
        guard let pid = observedPID, let app = appElement,
              let win = axAttributeElement(app, kAXFocusedWindowAttribute as String) else { return nil }
        return AXWindow(element: win, pid: pid)
    }

    /// 读一条 moved 通知对应的窗口位置，结果回主线程。
    /// 同一时刻最多一条在读、一条待读：通知来得比读得快时旧的被新的覆盖，不排队积压
    /// （积压会让送到状态机的位置滞后好几秒）。所以 completion 不保证每条通知都被调用
    func readMove(element: AXUIElement, pid: pid_t, checkSnappable: Bool, completion: @escaping (MoveSample) -> Void) {
        pendingMoveRead = (element, pid, checkSnappable, completion)
        drainMoveReads()
    }

    private func drainMoveReads() {
        guard !moveReadInFlight, let (element, pid, check, completion) = pendingMoveRead else { return }
        pendingMoveRead = nil
        moveReadInFlight = true
        let primaryHeight = ScreenGeometry.currentPrimaryHeight   // NSScreen 只能在主线程访问
        offload { [weak self] in
            let sample = self?.moveReader(element, pid, check, primaryHeight)
                ?? MoveSample(window: AXWindow(element: element, pid: pid), frame: nil, snap: .unknown)
            self?.onMain {
                guard let self else { return }
                self.moveReadInFlight = false
                completion(sample)
                self.drainMoveReads()
            }
        }
    }

    /// 后台队列上执行：限时读取；可能要起会话时把标题和可否吸附一并读好，
    /// 主线程之后就不必再发请求。读完把超时恢复默认——之后主线程还要用这个元素做吸附写入
    static func readMoveSample(element: AXUIElement, pid: pid_t, checkSnappable: Bool, primaryHeight: CGFloat) -> MoveSample {
        let window = AXWindow(element: element, pid: pid)
        AXUIElementSetMessagingTimeout(element, AccessibilityService.readTimeout)
        defer { AXUIElementSetMessagingTimeout(element, 0) }
        let frame = window.nsFrame(primaryHeight: primaryHeight)
        // 标题一并读好：判定成立的日志和恢复位置记录都要用，主线程不必再发请求
        window.prefetchTitle()
        guard checkSnappable else {
            return MoveSample(window: window, frame: frame, snap: .unknown)
        }
        let snap: SnapCheck = WindowWatcher.snapRejection(of: window).map { .rejected($0) } ?? .ok
        return MoveSample(window: window, frame: frame, snap: snap)
    }

    /// 兜底探测用：取前台 app 的聚焦窗口并判断可否吸附，在后台队列上做，结果回主线程。
    /// 目标 app 正被拖动、响应慢：限时读取，不卡主线程；读不到回调 nil，由调用方决定重试
    func resolveFrontmostWindow(completion: @escaping (ResolvedWindow?) -> Void) {
        guard AccessibilityService.isTrusted,
              let front = NSWorkspace.shared.frontmostApplication else {
            onMain { completion(nil) }
            return
        }
        let pid = front.processIdentifier
        guard pid != getpid() else {
            onMain { completion(nil) }
            return
        }
        let primaryHeight = ScreenGeometry.currentPrimaryHeight
        let deliver = onMain
        offload {
            let result = AccessibilityService.resolveWindow(pid: pid, primaryHeight: primaryHeight)
            deliver { completion(result) }
        }
    }

    /// 后台队列上执行
    static func resolveWindow(pid: pid_t, primaryHeight: CGFloat) -> ResolvedWindow? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, AccessibilityService.readTimeout)
        guard let element = axAttributeElement(app, kAXFocusedWindowAttribute as String) else { return nil }
        AXUIElementSetMessagingTimeout(element, AccessibilityService.readTimeout)
        defer { AXUIElementSetMessagingTimeout(element, 0) }   // 之后主线程要用它做吸附写入，恢复默认超时
        let window = AXWindow(element: element, pid: pid)
        let reportedFrame = window.nsFrame(primaryHeight: primaryHeight)
        window.prefetchTitle()
        let rejection = WindowWatcher.snapRejection(of: window)
        return ResolvedWindow(window: window, rejection: rejection, reportedFrame: reportedFrame)
    }

    // MARK: - Observer 生命周期

    private func buildObserver(pid: pid_t) {
        var obs: AXObserver?
        let err = AXObserverCreate(pid, AccessibilityService.axCallback, &obs)
        guard err == .success, let observer = obs else {
            AppLog.warn("AXObserverCreate 失败 pid=\(pid) err=\(err)")
            return
        }
        let app = AXUIElementCreateApplication(pid)
        // 聚焦窗口查询限时：前台 app 忙碌时（正在被拖动）这个查询可能挂很久，而它跑在
        // 主线程、每 10 秒一次——不限时就会在拖拽途中卡住轮询。查不到走既有的退避重试
        AXUIElementSetMessagingTimeout(app, AccessibilityService.readTimeout)

        // 关键：common modes，窗口拖拽（event tracking mode）期间通知照常送达
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let addErr = AXObserverAddNotification(observer, app, Self.focusedChanged as CFString, ctx)
        if addErr != .success {
            AppLog.warn("AddNotification(focusedWindowChanged) 失败 pid=\(pid) err=\(addErr)")
        }

        self.observer = observer
        self.appElement = app
        self.observedPID = pid
        observeFocusedWindow()
        AppLog.info("开始监听 app pid=\(pid) (\(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"))")
    }

    private func teardown() {
        observerGeneration += 1
        cancelFocusRetry()
        if let obs = observer, let app = appElement {
            AXObserverRemoveNotification(obs, app, Self.focusedChanged as CFString)
        }
        unobserveWindow()
        if let observer = observer {
            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        }
        observer = nil
        appElement = nil
        observedPID = nil
    }

    private func unobserveWindow() {
        if let obs = observer, let win = observedWindow {
            AXObserverRemoveNotification(obs, win, Self.windowMoved as CFString)
            AXObserverRemoveNotification(obs, win, Self.elementMoved as CFString)
            AXObserverRemoveNotification(obs, win, Self.destroyed as CFString)
        }
        observedWindow = nil
    }

    /// 查前台 app 的聚焦窗口并挂上监听。查询放后台：目标 app 忙时（启动中、正被拖动）一次查询
    /// 要等几百毫秒，放在主线程会把拖拽轮询一起卡住（2026-12-04 采样实测 186ms）
    private func observeFocusedWindow() {
        guard let app = appElement, let pid = observedPID else { return }
        let generation = observerGeneration
        focusQuery.start(app) { app in
            axAttributeElement(app, kAXFocusedWindowAttribute as String)
        } isStale: { [weak self] in
            self?.observerGeneration != generation
        } deliver: { [weak self] win in
            self?.attachFocusedWindow(win, pid: pid)
        }
    }

    /// 查询结果回到主线程：给这个窗口挂 moved / destroyed 监听并报告
    private func attachFocusedWindow(_ win: AXUIElement?, pid: pid_t) {
        guard let observer else { return }
        guard let win else {
            // 多为目标 app 忙（如正在拖拽）导致的瞬时失败：退避重试而不是立即拆链，
            // 拆了链拖拽期间就再无 moved 事件。重试期间旧窗口监听保持不动。
            scheduleFocusRetry(pid: pid)
            return
        }
        cancelFocusRetry()

        // 同一个窗口就不重复挂
        if let old = observedWindow, CFEqual(old, win) { return }
        unobserveWindow()
        // 按文档，限时只作用于设过的那一个元素、不会带给它的子元素。这个窗口元素之后要做
        // 吸附写入，这里明确恢复默认超时，以防限时其实会被继承
        AXUIElementSetMessagingTimeout(win, 0)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        var movedErr = AXObserverAddNotification(observer, win, Self.windowMoved as CFString, ctx)
        if movedErr != .success {
            // 部分应用不支持 windowMoved，退回通用 moved 通知
            movedErr = AXObserverAddNotification(observer, win, Self.elementMoved as CFString, ctx)
        }
        let destroyedErr = AXObserverAddNotification(observer, win, Self.destroyed as CFString, ctx)
        observedWindow = win
        if movedErr != .success && destroyedErr != .success {
            AppLog.warn("窗口通知挂载失败 pid=\(pid) movedErr=\(movedErr)")
        }

        // 同一窗口（如看门狗重建后重新 observe）：不重复报告，避免误取消进行中的拖拽
        if let last = lastReportedWindow, CFEqual(last, win) { return }
        lastReportedWindow = win

        let axWin = AXWindow(element: win, pid: pid)
        DispatchQueue.main.async { [weak self] in
            self?.delegate?(.focusedWindowChanged(axWin))
        }
    }

    // MARK: - 聚焦窗口查询重试

    private func scheduleFocusRetry(pid: pid_t) {
        guard focusRetry == nil else { return }   // 已有重试排队，不叠加
        let attempt = focusRetryAttempt
        guard attempt < Self.focusRetryDelays.count else {
            focusRetryAttempt = 0
            AppLog.warn("聚焦窗口查询持续失败，放弃重试 pid=\(pid)")
            unobserveWindow()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.focusRetry = nil
            AppLog.info("聚焦窗口查询失败，重试 \(attempt + 1)/\(Self.focusRetryDelays.count) pid=\(pid)")
            self.observeFocusedWindow()
        }
        focusRetry = work
        focusRetryAttempt += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.focusRetryDelays[attempt], execute: work)
    }

    private func cancelFocusRetry() {
        focusRetry?.cancel()
        focusRetry = nil
        focusRetryAttempt = 0
    }

    // MARK: - C 回调

    private static let axCallback: AXObserverCallback = { observer, element, notification, context in
        guard let context = context else { return }
        let service = Unmanaged<AccessibilityService>.fromOpaque(context).takeUnretainedValue()
        service.handleNotification(notification as String, element: element)
    }

    private func handleNotification(_ name: String, element: AXUIElement) {
        let capturedPID = observedPID
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let pid = capturedPID, self.observedPID == pid else { return }
            switch name {
            case Self.windowMoved, Self.elementMoved:
                self.delegate?(.windowDidMove(AXWindow(element: element, pid: pid)))
            case Self.focusedChanged:
                self.observeFocusedWindow()
            case Self.destroyed:
                self.unobserveWindow()
            default:
                break
            }
        }
    }
}

/// 「放后台查、结果回主线程」的单飞查询。目标 app 忙时（启动中、正被拖动）一次查询要等
/// 几百毫秒，放主线程会卡住拖拽轮询。
/// 在途期间又来的请求只留最后一份：结果回来后不采用，按留下的那份补查一次，以最新状态为准
///（否则在途那次查到的是过时的窗口）。查询期间外界若已重建（isStale），结果一律不采用
final class SingleFlightQuery<Input, Output> {
    private typealias Request = (input: Input, query: (Input) -> Output, isStale: () -> Bool, deliver: (Output) -> Void)

    private let offload: (@escaping () -> Void) -> Void
    private let onMain: (@escaping () -> Void) -> Void
    private var inFlight = false
    private var queued: Request?

    init(offload: @escaping (@escaping () -> Void) -> Void, onMain: @escaping (@escaping () -> Void) -> Void) {
        self.offload = offload
        self.onMain = onMain
    }

    /// query 在后台队列上执行；deliver 在主线程上执行，且只对没过时的结果执行
    func start(_ input: Input, query: @escaping (Input) -> Output,
               isStale: @escaping () -> Bool, deliver: @escaping (Output) -> Void) {
        if inFlight {
            queued = (input, query, isStale, deliver)
            return
        }
        inFlight = true
        offload { [weak self] in
            let output = query(input)
            self?.onMain { [weak self] in
                guard let self else { return }
                self.inFlight = false
                if let again = self.queued {
                    // 查询期间又来过请求：这份是旧的，按最新的补查
                    self.queued = nil
                    self.start(again.input, query: again.query, isStale: again.isStale, deliver: again.deliver)
                    return
                }
                guard !isStale() else { return }
                deliver(output)
            }
        }
    }
}

/// 保持实例存活（AX 回调 context 是 unretained 指针）
enum ActiveInstanceKeeper {
    private static var retained: AccessibilityService?
    static func retain(_ s: AccessibilityService) { retained = s }
    static func release() { retained = nil }
}
