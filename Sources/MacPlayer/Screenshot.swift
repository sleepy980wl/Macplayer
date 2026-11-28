import Foundation

/// Captures the current video frame as a PNG file via libmpv
/// (`screenshot-to-file`). Verifies asynchronously that the file was
/// actually written to disk before reporting success.
enum Screenshot {

    /// Folder screenshots are saved to: ~/Pictures/MacPlayer
    static var saveDirectory: URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        return pictures.appendingPathComponent("MacPlayer", isDirectory: true)
    }

    /// Collision-safe file name with millisecond precision so multiple
    /// screenshots within the same second never overwrite each other.
    static func fileURLForNow() -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = formatter.string(from: Date())
        let fm = FileManager.default
        let primary = saveDirectory.appendingPathComponent("MacPlayer-\(stamp).png")
        if !fm.fileExists(atPath: primary.path) {
            return primary
        }
        for idx in 1...99 {
            let candidate = saveDirectory.appendingPathComponent("MacPlayer-\(stamp)-\(idx).png")
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return saveDirectory.appendingPathComponent("MacPlayer-\(stamp)-\(UUID().uuidString.prefix(4)).png")
    }

    /// Ask libmpv to capture the current frame and verify on disk that the
    /// PNG file actually exists and is non-empty before invoking completion
    /// on the main queue.
    static func capture(from player: MPVPlayer?, completion: @escaping (Result<URL, Error>) -> Void) {
        guard let player, player.currentURL != nil else {
            DispatchQueue.main.async {
                completion(.failure(NSError(
                    domain: "MacPlayer.Screenshot", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "没有正在播放的视频"])))
            }
            return
        }
        do {
            try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
        } catch {
            NSLog("MacPlayer: failed to create screenshot folder: \(error)")
            DispatchQueue.main.async { completion(.failure(error)) }
            return
        }

        let url = fileURLForNow()
        guard player.screenshot(to: url) else {
            DispatchQueue.main.async {
                completion(.failure(NSError(
                    domain: "MacPlayer.Screenshot", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "播放器未能执行截图命令"])))
            }
            return
        }

        // mpv writes the file asynchronously; poll briefly off main thread
        // to confirm the file actually appeared with non-zero size.
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            for _ in 0..<25 {
                if let attrs = try? fm.attributesOfItem(atPath: url.path),
                   let size = attrs[.size] as? NSNumber, size.int64Value > 0 {
                    DispatchQueue.main.async { completion(.success(url)) }
                    return
                }
                Thread.sleep(forTimeInterval: 0.08)
            }
            DispatchQueue.main.async {
                completion(.failure(NSError(
                    domain: "MacPlayer.Screenshot", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "截图文件未写入磁盘，请稍后重试"])))
            }
        }
    }
}
