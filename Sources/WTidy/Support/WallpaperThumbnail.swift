import AppKit
import ImageIO

/// 桌面壁纸的缩略版：图标条「使用桌面壁纸」的图标底色、设置页的背景预览共用。
///
/// 不用 NSImage(contentsOf:)：系统自带的壁纸动辄 6016×6016（解码后 144 MB），文件本身三十多 MB
/// 也会被 NSImage 一直攥着（2026-12-04 实测：同一张壁纸两个屏各存一份，常驻 66 MB，画一个图标
/// 峰值 +337 MB）。而图标最大才 150×87pt。这里用 ImageIO 的缩略图解码，直接产出缩到
/// maxPixelSize 以内的位图：原图不摊开、文件数据不留，内存里每张约 1 MB，解码峰值 +37 MB
enum WallpaperThumbnail {
    /// 输出位图的最长边（像素）。壁纸是整张缩放进每个图标的，图标最大 150×87pt；设置页的背景预览
    /// 是 220×124pt，2x 屏上即 440px。取 512 留一点余量，一张约 1 MB
    static let maxPixelSize = 512
    /// 最多缓存几张；换壁纸后 URL 变化，旧的被挤出
    static let maxCached = 4

    private static let lock = NSLock()
    private static var cache: [URL: NSImage] = [:]
    private static var failed: Set<URL> = []
    /// 最近用过的在后，超出的从前头挤
    private static var leastRecent: [URL] = []
    /// 解码串行排队：同一张壁纸不重复解码
    private static let decodeQueue = DispatchQueue(label: "com.allblue.wtidy.wallpaper", qos: .userInitiated)

    /// 某块屏的壁纸文件地址；主线程调用。系统这个查询每次要读桌面配置（实测 0.5ms），
    /// 拖拽中重绘会反复来问：同一块屏几秒内直接用上次的结果
    static func url(for screen: NSScreen) -> URL? {
        let screenID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? 0
        if let last = lastLookup, last.screenID == screenID, Date().timeIntervalSince(last.at) < 5 { return last.url }
        let url = NSWorkspace.shared.desktopImageURL(for: screen)
        lastLookup = (screenID, url, Date())
        return url
    }
    private static var lastLookup: (screenID: CGDirectDisplayID, url: URL?, at: Date)?

    /// 现成的缩略图；还没解码好就返回 nil，同时在后台解码，稍后再问就有了。
    /// 不阻塞，给主线程（拖拽中逐拍重绘）用——解码 6K 的图要三百毫秒
    static func cached(for url: URL) -> NSImage? {
        lock.lock()
        let hit = cache[url]
        let knownBad = failed.contains(url)
        if hit != nil { touch(url) }
        lock.unlock()
        if hit == nil, !knownBad {
            decodeQueue.async { _ = decode(url) }
        }
        return hit
    }

    /// 阻塞到解码完成，之后同一地址直接取缓存。别在主线程调
    static func load(_ url: URL) -> NSImage? {
        decodeQueue.sync { decode(url) }
    }

    /// 启动时在后台把各屏壁纸先解出来，第一次拖拽就有得用
    static func warmUp() {
        for screen in NSScreen.screens {
            guard let url = url(for: screen) else { continue }
            _ = cached(for: url)   // 没缓存就顺手排进后台解码
        }
    }

    static var cachedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    /// 只在 decodeQueue 上调用
    private static func decode(_ url: URL) -> NSImage? {
        lock.lock()
        if let hit = cache[url] {
            touch(url)
            lock.unlock()
            return hit
        }
        lock.unlock()

        guard let image = downsampled(url) else {
            lock.lock()
            failed.insert(url)
            lock.unlock()
            return nil
        }
        lock.lock()
        cache[url] = image
        touch(url)
        while leastRecent.count > maxCached, let oldest = leastRecent.first {
            leastRecent.removeFirst()
            cache.removeValue(forKey: oldest)
        }
        lock.unlock()
        return image
    }

    /// 把 url 记成「最近用过」（挤缓存时最后才挤它）。调用方必须已持锁
    private static func touch(_ url: URL) {
        leastRecent.removeAll { $0 == url }
        leastRecent.append(url)
    }

    /// ImageIO 的缩略图解码：HEIC / JPEG 按缩放后的尺寸逐块解码，不需要先摊开整张原图
    static func downsampled(_ url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,   // 不依赖文件里内嵌的缩略图，没有也从原图生成
            kCGImageSourceCreateThumbnailWithTransform: true,     // 照顾 EXIF 方向
            kCGImageSourceShouldCacheImmediately: true,           // 解码在这里做完，之后绘制不再触发
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
