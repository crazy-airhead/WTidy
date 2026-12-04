import AppKit
import Testing
@testable import WTidy

// 设置窗口的生命周期：关窗即清掉持有的那一份（界面树约 5.5 MB，常驻会让「关掉设置后内存下不去」）。
// 套件间会并行：动 current 前保存恢复，窗口起独立标题——别搅乱按标题找窗口的渲染用例
@Suite(.serialized)
@MainActor
struct SettingsWindowTests {
    init() {
        TestDefaults.install()
        LayoutStore.reset()
    }

    /// current 是全局槽位：借走要还，别把别的套件正开着的设置窗口顶掉
    private func withBorrowedSlot<R>(_ body: () throws -> R) rethrows -> R {
        let previous = SettingsWindowController.current
        defer { SettingsWindowController.current = previous }
        return try body()
    }

    private func makeController() -> SettingsWindowController {
        let controller = SettingsWindowController()
        controller.window.title = "生命周期测试"   // 不与真实设置窗口同名
        return controller
    }

    @Test func closingTheWindowDropsTheHeldController() {
        _ = NSApplication.shared
        withBorrowedSlot {
            let controller = makeController()
            SettingsWindowController.current = controller
            controller.window.close()
            #expect(SettingsWindowController.current == nil, "关窗要清掉持有的那一份")
        }
    }

    @Test func someoneElsesCloseDoesNotDropTheNewOne() {
        // 关掉旧窗口的通知不该把后来新建的那一份误清掉
        _ = NSApplication.shared
        withBorrowedSlot {
            let old = makeController()
            let fresh = makeController()
            SettingsWindowController.current = fresh
            old.window.close()
            #expect(SettingsWindowController.current === fresh)
            fresh.window.close()
            #expect(SettingsWindowController.current == nil)
        }
    }

    @Test func droppingTheLastReferenceReleasesTheTree() {
        _ = NSApplication.shared
        weak var weakController: SettingsWindowController?
        autoreleasepool {
            let controller = makeController()
            weakController = controller
            #expect(weakController != nil)
            controller.window.close()   // 先关：没关的窗口会被进程的窗口列表一直攥着
        }
        #expect(weakController == nil, "没有别的强引用时应整棵释放（≈5.5 MB）")
    }
}
