import AppKit
import Testing
import Foundation
@testable import WTidy

// 壁纸缩略图加载：用临时生成的大图文件走真实的 ImageIO 解码路径。
// 背景：图标底色原先是 NSImage(contentsOf:) 整图加载并按屏各缓存一份，用户的壁纸
// Valley.heic 有 6016×6016、33 MB，常驻 66 MB、画图标时峰值 +337 MB
@Suite(.serialized)
struct WallpaperThumbnailTests {
    private func makeImageFile(pixelSize: Int) throws -> URL {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelSize, pixelsHigh: pixelSize,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.setColor(NSColor.red, atX: 0, y: 0)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wtidy-wallpaper-\(UUID().uuidString).png")
        try data.write(to: url)
        return url
    }

    private func pixelSize(of image: NSImage) -> (width: Int, height: Int)? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return (cg.width, cg.height)
    }

    @Test func decodesDownToTheMaxPixelSize() throws {
        // 图标最大 150×87pt：原图再大，解出来也不超过 maxPixelSize
        let url = try makeImageFile(pixelSize: 2048)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(WallpaperThumbnail.downsampled(url))
        let size = try #require(pixelSize(of: image))
        #expect(size.width == WallpaperThumbnail.maxPixelSize)
        #expect(size.height == WallpaperThumbnail.maxPixelSize)
    }

    @Test func smallWallpapersAreNotUpscaled() throws {
        let url = try makeImageFile(pixelSize: 300)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(WallpaperThumbnail.downsampled(url))
        let size = try #require(pixelSize(of: image))
        #expect(size.width == 300 && size.height == 300)
    }

    @Test func unreadableFileYieldsNothing() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wtidy-not-an-image-\(UUID().uuidString).txt")
        try "not an image".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(WallpaperThumbnail.downsampled(url) == nil)
        #expect(WallpaperThumbnail.load(url) == nil)
        // 读不出来的不再反复试：cached 不给图，也不会再排后台解码
        #expect(WallpaperThumbnail.cached(for: url) == nil)
    }

    @Test func sameWallpaperIsDecodedOnceAndShared() throws {
        // 两个屏用同一张壁纸：只解一次、只存一份
        let url = try makeImageFile(pixelSize: 1024)
        defer { try? FileManager.default.removeItem(at: url) }
        let first = try #require(WallpaperThumbnail.load(url))
        #expect(WallpaperThumbnail.load(url) === first)
        #expect(WallpaperThumbnail.cached(for: url) === first)
    }

    @Test func cacheIsCappedAndEvictsTheLeastRecentlyUsed() throws {
        var urls: [URL] = []
        var instances: [NSImage] = []
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        // 先装满
        for _ in 0..<WallpaperThumbnail.maxCached {
            let url = try makeImageFile(pixelSize: 600)
            urls.append(url)
            instances.append(try #require(WallpaperThumbnail.load(url)))
        }
        #expect(WallpaperThumbnail.load(urls[0]) === instances[0])      // 第 1 张刚用过：最不该被挤
        // 再来一张：挤出的是第 2 张（最久没用过）
        let extra = try makeImageFile(pixelSize: 600)
        urls.append(extra)
        instances.append(try #require(WallpaperThumbnail.load(extra)))
        #expect(WallpaperThumbnail.cachedCount == WallpaperThumbnail.maxCached)
        #expect(WallpaperThumbnail.load(urls[1]) !== instances[1])      // 重新解码了 = 刚才被挤出
        #expect(WallpaperThumbnail.load(urls[0]) === instances[0])      // 还是最初那个实例
        #expect(WallpaperThumbnail.load(urls.last!) === instances.last)
    }

    @Test func cacheMissDoesNotBlockAndDecodesInBackground() throws {
        // 主线程（拖拽中逐拍重绘）走 cached：没现成的立刻返回 nil，同时排后台解码
        let url = try makeImageFile(pixelSize: 1200)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(WallpaperThumbnail.cached(for: url) == nil)
        let deadline = Date().addingTimeInterval(5)
        while WallpaperThumbnail.cached(for: url) == nil, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(WallpaperThumbnail.cached(for: url) != nil)
    }
}
