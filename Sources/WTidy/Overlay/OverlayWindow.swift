import AppKit

/// 透明、非激活、完全忽略鼠标的高层级窗口——纯视觉层，不干扰系统拖拽。
///
/// 它的后备位图按窗口大小分配，而且窗口只是隐藏时不会释放（2026-12-04 实测：这块 2x 屏上
/// 整屏 45.6 MB，隐藏后照旧占着）。所以：用多大盖多大（见 cover），拖拽结束就 close 并放掉
final class OverlayWindow: NSPanel {
    let overlayView: OverlayView
    let screenNumber: CGDirectDisplayID
    /// 最近一次 cover 的目标区域：setFrame 之后系统可能把 frame 取整，拿 frame 比会每次都以为没对上
    private var coveredRect: CGRect?

    init(screen: NSScreen) {
        screenNumber = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? 0
        overlayView = OverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
        super.init(contentRect: screen.frame,
                   styleMask: [.borderless],
                   backing: .buffered,
                   defer: false)

        // 拖拽中的窗口在本层之上（用户能看到自己拖的窗口），
        // overlay 盖住其余桌面内容
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        contentView = overlayView
    }

    /// 让窗口恰好盖住这块区域（全局屏幕坐标）。位置或大小变了，原来标好的待重画区域不再对应，
    /// 整幅重画。内容视图跟着窗口的实际内容区走——系统可能把 frame 取整，别按请求的尺寸硬设
    func cover(_ globalRect: CGRect) {
        guard coveredRect != globalRect else { return }
        coveredRect = globalRect
        setFrame(globalRect, display: false)
        overlayView.needsDisplay = true
    }

    func presentOverlay() {
        guard !isVisible else { return }
        // 隐藏期间的局部重画标记不保证被处理：再次上屏时整幅重画
        overlayView.needsDisplay = true
        alphaValue = 1
        orderFrontRegardless()
    }

    func dismissOverlay() {
        guard isVisible else { return }
        orderOut(nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
}
