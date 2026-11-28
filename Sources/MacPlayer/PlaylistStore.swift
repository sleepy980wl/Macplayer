import Foundation

/// One entry in the playlist. Stored on disk as JSON, so path, display
/// title, and optional resolved duration are kept.
struct PlaylistItem: Codable, Equatable {
    var path: String
    var title: String
    var duration: Double?

    var url: URL { URL(fileURLWithPath: path) }

    init(url: URL, duration: Double? = nil) {
        self.path = url.standardizedFileURL.path
        self.title = url.deletingPathExtension().lastPathComponent
        self.duration = duration
    }

    init(path: String, title: String, duration: Double? = nil) {
        self.path = path
        self.title = title
        self.duration = duration
    }

    static func == (lhs: PlaylistItem, rhs: PlaylistItem) -> Bool {
        lhs.path == rhs.path
    }
}

/// Media file extensions MacPlayer accepts, in open panels, drag and drop
/// and recursive folder scans.
enum MediaTypes {
    static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "flv", "wmv", "webm", "mpg", "mpeg",
    ]
    static let audioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "aac", "flac", "ogg", "aiff", "aif",
    ]
    static let allExtensions: Set<String> = videoExtensions.union(audioExtensions)

    static func isMediaFile(url: URL) -> Bool {
        guard allExtensions.contains(url.pathExtension.lowercased()) else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return true
    }

    /// All regular media files under a folder, in sorted order, recursing into
    /// subfolders and skipping hidden files, packages, and directories.
    static func mediaFiles(in folder: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var found: [URL] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]),
                  values.isRegularFile == true,
                  values.isDirectory != true else { continue }
            if allExtensions.contains(url.pathExtension.lowercased()) {
                found.append(url.standardizedFileURL)
            }
        }
        return found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Expand a mixed list of file and folder URLs into regular media file URLs.
    /// Safe to call from a background queue so large folders never block the UI.
    static func resolveMediaFiles(from urls: [URL]) -> [URL] {
        var resolved: [URL] = []
        var seen = Set<String>()
        for url in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                for file in mediaFiles(in: url) {
                    if seen.insert(file.path).inserted { resolved.append(file) }
                }
            } else if allExtensions.contains(url.pathExtension.lowercased()) {
                let std = url.standardizedFileURL
                if seen.insert(std.path).inserted { resolved.append(std) }
            }
        }
        return resolved
    }
}

/// Owns the playlist: in-memory list plus JSON persistence under
/// ~/Library/Application Support/MacPlayer/playlist.json
final class PlaylistStore {
    private(set) var items: [PlaylistItem] = []

    static let shared = PlaylistStore()

    var storageURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = base.appendingPathComponent("MacPlayer", isDirectory: true)
        return dir.appendingPathComponent("playlist.json")
    }

    init() {
        load()
    }

    func load() {
        let url = storageURL
        guard let data = try? Data(contentsOf: url) else { items = []; return }
        let decoder = JSONDecoder()
        if let decoded = try? decoder.decode([PlaylistItem].self, from: data) {
            items = decoded.filter { FileManager.default.fileExists(atPath: $0.path) }
        } else {
            items = []
        }
    }

    func save() {
        let url = storageURL
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            try data.write(to: url, options: [.atomic])
        } catch {
            NSLog("MacPlayer: failed to save playlist: \(error)")
        }
    }

    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }

    func item(at index: Int) -> PlaylistItem? {
        guard items.indices.contains(index) else { return nil }
        return items[index]
    }

    func index(of item: PlaylistItem) -> Int? {
        items.firstIndex(of: item)
    }

    /// Append already-resolved regular media files, skipping duplicates.
    @discardableResult
    func addResolvedFiles(_ files: [URL]) -> [URL] {
        var added: [URL] = []
        for file in files {
            if addFile(file) { added.append(file) }
        }
        if !added.isEmpty { save() }
        return added
    }

    @discardableResult
    func addFile(_ url: URL) -> Bool {
        let item = PlaylistItem(url: url)
        guard !items.contains(item) else { return false }
        items.append(item)
        return true
    }

    func updateDuration(_ duration: Double, for url: URL) {
        guard duration.isFinite, duration > 0 else { return }
        let key = PlaylistItem(url: url)
        guard let idx = items.firstIndex(of: key) else { return }
        if let existing = items[idx].duration, abs(existing - duration) < 1.0 {
            return
        }
        items[idx].duration = duration
        save()
    }

    func remove(itemsAt indexes: IndexSet) {
        for index in indexes.sorted(by: >) {
            guard items.indices.contains(index) else { continue }
            items.remove(at: index)
        }
        save()
    }

    func clear() {
        items.removeAll()
        save()
    }

    func nextIndex(after index: Int) -> Int? {
        guard !items.isEmpty else { return nil }
        return (index + 1) % items.count
    }

    func previousIndex(before index: Int) -> Int? {
        guard !items.isEmpty else { return nil }
        return (index - 1 + items.count) % items.count
    }
}
