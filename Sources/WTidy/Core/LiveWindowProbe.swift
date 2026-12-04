import AppKit
import CoreGraphics

/// 被拖窗口的实时位置来源：窗口服务器（CGWindowList）。
///
/// 不用目标 app 自报的 AX 位置——Chromium 系（Edge / Electron）拖动时 AX 位置滞后、稀疏：
/// 先一直报拖动前的位置，过几百毫秒才一次跳到当前位置（2026-12-04 日志实测，相邻两次读数
/// 相差 800 多点），快速拖动时 moved 通知甚至松手后才到。窗口服务器的位置是实时的。
final class LiveWindowProbe {
    private var windowID: CGWindowID?

    /// 进程内第一次查窗口列表要几十毫秒（冷启动），启动时在后台先查一次，别让第一次拖拽来付
    static func warmUp() {
        DispatchQueue.global(qos: .utility).async {
            _ = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        }
    }

    /// 定位被拖的窗口：指定 app 最前面的普通层窗口（列表本身按前到后排）。
    /// 返回窗口此刻的 frame（AppKit 全局坐标）；定位不到返回 nil。每次调用都重新开始一轮跟踪。
    ///
    /// - Parameters:
    ///   - cursor: 光标此刻的位置
    ///   - press: 按下点
    func locate(cursor: CGPoint, press: CGPoint, pid: pid_t) -> CGRect? {
        windowID = nil
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [NSDictionary] else { return nil }
        let height = ScreenGeometry.currentPrimaryHeight
        let candidates: [(id: CGWindowID, bounds: CGRect)] = list.compactMap { info in
            guard (info[kCGWindowOwnerPID] as? NSNumber)?.int32Value == pid,
                  (info[kCGWindowLayer] as? NSNumber)?.intValue == 0,
                  let id = (info[kCGWindowNumber] as? NSNumber)?.uint32Value,
                  let raw = info[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw) else { return nil }
            return (id, bounds)
        }
        guard let hit = Self.pickWindow(candidates: candidates,
                                        cursor: ScreenGeometry.axPoint(fromNS: cursor, primaryScreenHeight: height),
                                        press: ScreenGeometry.axPoint(fromNS: press, primaryScreenHeight: height)) else { return nil }
        windowID = hit.id
        return ScreenGeometry.nsRect(fromAX: hit.bounds, primaryScreenHeight: height)
    }

    /// 纯选择逻辑：候选按前到后排。先取光标所在的窗口——窗口跟着光标走，被拖的窗口始终在光标下；
    /// 快速拖动时窗口早就甩开了按下点，按下点现在压着的可能是同一 app 的别的窗口，所以不先用它。
    /// 光标刚出窗口边缘（窗口顶到屏幕边走不动了）放宽一圈再找；都没有才退回按下点
    static func pickWindow(candidates: [(id: CGWindowID, bounds: CGRect)], cursor: CGPoint, press: CGPoint) -> (id: CGWindowID, bounds: CGRect)? {
        /// 点到矩形边的距离在这个范围内也算「在窗口上」
        func near(_ point: CGPoint, _ bounds: CGRect, by margin: CGFloat) -> Bool {
            bounds.insetBy(dx: -margin, dy: -margin).contains(point)
        }
        for margin: CGFloat in [0, 40] {
            if let hit = candidates.first(where: { near(cursor, $0.bounds, by: margin) }) { return hit }
        }
        return candidates.first { near(press, $0.bounds, by: 40) }
    }

    /// 定位到的窗口此刻的 frame（AppKit 全局坐标）；读不到返回 nil
    func frame() -> CGRect? {
        guard let id = windowID,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [NSDictionary],
              let info = list.first,
              let raw = info[kCGWindowBounds] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: raw) else { return nil }
        return ScreenGeometry.nsRect(fromAX: bounds, primaryScreenHeight: ScreenGeometry.currentPrimaryHeight)
    }
}
