import Foundation
@testable import WTidy

/// 测试用的隔离 defaults 域：测试进程的 UserDefaults 会跨运行持久化，
/// 直接用 .standard 会把上一次运行（甚至某次崩溃时没跑完的 defer 恢复）的脏状态带进下一轮。
/// 每个碰 LayoutStore 的套件在 init() 里 install()；进程内共用一份，进程启动时清空
enum TestDefaults {
    static let isolated: UserDefaults = {
        let name = "wtidy-tests"
        let domain = UserDefaults(suiteName: name)!
        domain.removePersistentDomain(forName: name)
        return domain
    }()

    static func install() {
        LayoutStore.defaults = isolated
    }
}
