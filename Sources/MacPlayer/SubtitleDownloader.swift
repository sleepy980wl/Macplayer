import Foundation
import Security

// MARK: - Language normalization & filename safety

enum SubtitleLanguage {
    /// Normalize provider-specific language codes (e.g. zh-CN, ZH-CN, chs,
    /// zh-Hans, eng) into a canonical lowercase code for ranking & comparison.
    static func normalize(_ raw: String) -> String {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        switch cleaned {
        case "zh-hans", "zh-cn", "chs", "zh", "chinese", "chinese-simplified", "simplified", "zho", "chi", "sc":
            return "zh-hans"
        case "zh-hant", "zh-tw", "zh-hk", "cht", "chinese-traditional", "traditional", "tc":
            return "zh-hant"
        case "en", "eng", "english", "en-us", "en-gb":
            return "en"
        case "ja", "jp", "jpn", "japanese":
            return "ja"
        case "ko", "kr", "kor", "korean":
            return "ko"
        default:
            return cleaned
        }
    }

    static func isChinese(_ raw: String) -> Bool {
        let norm = normalize(raw)
        return norm == "zh-hans" || norm == "zh-hant"
    }

    /// Map preferred languages to OpenSubtitles REST v1 codes (`zh-cn`, `zh-tw`, `en`).
    static func openSubtitlesCodes(_ languages: [String]) -> String {
        var seen = Set<String>()
        var mapped: [String] = []
        for lang in languages {
            let code: String
            switch normalize(lang) {
            case "zh-hans": code = "zh-cn"
            case "zh-hant": code = "zh-tw"
            default: code = normalize(lang)
            }
            if !code.isEmpty, seen.insert(code).inserted {
                mapped.append(code)
            }
        }
        return mapped.isEmpty ? "en" : mapped.joined(separator: ",")
    }

    /// Map preferred languages to SubDL codes (`ZH-CN`, `ZH-TW`, `EN`).
    static func subdlCodes(_ languages: [String]) -> String {
        var seen = Set<String>()
        var mapped: [String] = []
        for lang in languages {
            let code: String
            switch normalize(lang) {
            case "zh-hans": code = "ZH-CN"
            case "zh-hant": code = "ZH-TW"
            default: code = normalize(lang).uppercased()
            }
            if !code.isEmpty, seen.insert(code).inserted {
                mapped.append(code)
            }
        }
        return mapped.isEmpty ? "EN" : mapped.joined(separator: ",")
    }

    /// Safe token for destination filenames (`<video>.<lang>.<ext>`).
    /// Strips path separators, dots, and unsafe characters.
    static func safeFileToken(_ raw: String) -> String {
        let norm = normalize(raw)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let filtered = norm.unicodeScalars.filter { allowed.contains($0) }
        let token = String(String.UnicodeScalarView(filtered))
        return token.isEmpty ? "und" : String(token.prefix(16))
    }

    /// Filename tokens used to prefer matching language tracks inside a ZIP.
    static func filenameHints(for language: String) -> [String] {
        switch normalize(language) {
        case "zh-hans": return ["chs", "zh-cn", "zh-hans", "zh", "sc", "gb", "简"]
        case "zh-hant": return ["cht", "zh-tw", "zh-hk", "zh-hant", "tc", "big5", "繁"]
        case "en": return [".en.", "_en.", "-en.", "eng", "english"]
        default:
            let norm = normalize(language)
            return norm.isEmpty ? [] : [norm]
        }
    }
}

// MARK: - Query and results

struct SubtitleQuery {
    var movieHash: String?
    var fileSize: Int64?
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
    var releaseGroup: String?
    var languages: [String] // e.g. ["zh-Hans", "en"]
    var videoURL: URL
}

struct SubtitleItem: Identifiable {
    var id: String
    var providerID: String
    var providerName: String
    var name: String
    var language: String
    var format: String // "srt", "ass", "ssa", "vtt"
    var downloadCount: Int
    var hashMatch: Bool
    var releaseGroupMatch: Bool
    var fileID: String?
    var downloadURL: URL?
    var score: Int = 0
}

protocol SubtitleProvider {
    var id: String { get }
    var displayName: String { get }
    var isConfigured: Bool { get }
    func search(query: SubtitleQuery) async throws -> [SubtitleItem]
    func download(_ item: SubtitleItem, to directory: URL) async throws -> [URL]
}

// MARK: - Keys (Keychain only, never in code or in the repo)

enum KeychainStore {
    private static let service = "com.macplayer.app.subtitles"

    @discardableResult
    static func save(key: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    static func load(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// User-facing subtitle settings. Toggles live in UserDefaults; secrets
/// live only in the Keychain with an in-memory cache to avoid repeated
/// Keychain reads during search.
struct SubtitleSettings {
    private static let cacheLock = NSLock()
    private static var keyCache: [String: String?] = [:]

    private static func cachedSecret(for key: String) -> String? {
        cacheLock.lock()
        if let entry = keyCache[key] {
            cacheLock.unlock()
            return entry
        }
        cacheLock.unlock()

        let loaded = KeychainStore.load(key: key)
        cacheLock.lock()
        keyCache[key] = loaded
        cacheLock.unlock()
        return loaded
    }

    @discardableResult
    private static func setSecret(_ value: String?, for key: String) -> Bool {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok: Bool
        if let v = trimmed, !v.isEmpty {
            ok = KeychainStore.save(key: key, value: v)
            if ok {
                cacheLock.lock()
                keyCache[key] = v
                cacheLock.unlock()
            }
        } else {
            KeychainStore.delete(key: key)
            ok = true
            cacheLock.lock()
            keyCache[key] = nil
            cacheLock.unlock()
        }
        return ok
    }

    static var autoSearchOnline: Bool {
        get { UserDefaults.standard.object(forKey: "subtitleAutoSearchOnline") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "subtitleAutoSearchOnline") }
    }
    static var loadFirstFound: Bool {
        get { UserDefaults.standard.object(forKey: "subtitleLoadFirstFound") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "subtitleLoadFirstFound") }
    }
    static var preferredLanguages: [String] {
        get {
            let stored = UserDefaults.standard.stringArray(forKey: "subtitleLanguages") ?? ["zh-Hans", "en"]
            let cleaned = stored.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return cleaned.isEmpty ? ["zh-Hans", "en"] : cleaned
        }
        set {
            let cleaned = newValue.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            UserDefaults.standard.set(cleaned.isEmpty ? ["zh-Hans", "en"] : cleaned, forKey: "subtitleLanguages")
        }
    }

    static var openSubtitlesApiKey: String? {
        get { cachedSecret(for: "opensubtitles-api-key") }
        set { _ = setSecret(newValue, for: "opensubtitles-api-key") }
    }
    static var assrtToken: String? {
        get { cachedSecret(for: "assrt-token") }
        set { _ = setSecret(newValue, for: "assrt-token") }
    }
    static var subdlApiKey: String? {
        get { cachedSecret(for: "subdl-api-key") }
        set { _ = setSecret(newValue, for: "subdl-api-key") }
    }

    /// Explicit save helpers returning false if Keychain storage failed.
    static func saveOpenSubtitlesApiKey(_ value: String?) -> Bool {
        setSecret(value, for: "opensubtitles-api-key")
    }
    static func saveAssrtToken(_ value: String?) -> Bool {
        setSecret(value, for: "assrt-token")
    }
    static func saveSubdlApiKey(_ value: String?) -> Bool {
        setSecret(value, for: "subdl-api-key")
    }
}

// MARK: - Movie hash (OpenSubtitles algorithm, cached per file/mtime/size)

enum MovieHash {
    private struct CacheKey: Hashable {
        let path: String
        let size: Int64
        let modifiedTime: TimeInterval
    }

    private static let cacheLock = NSLock()
    private static var cache: [CacheKey: String] = [:]

    static func compute(for url: URL) -> (hash: String, size: Int64)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        let fileSize = size.int64Value
        guard fileSize > 0 else { return nil }
        let modTime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = CacheKey(path: url.path, size: fileSize, modifiedTime: modTime)

        cacheLock.lock()
        if let cached = cache[cacheKey] {
            cacheLock.unlock()
            return (cached, fileSize)
        }
        cacheLock.unlock()

        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var sum: UInt64 = UInt64(bitPattern: fileSize)
        let chunkSize = 65536
        for offset in [0, max(0, fileSize - Int64(chunkSize))] {
            do {
                try handle.seek(toOffset: UInt64(offset))
                let data = try handle.read(upToCount: chunkSize) ?? Data()
                var index = data.startIndex
                while index + 8 <= data.endIndex {
                    let word = data[index..<index + 8].withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
                    sum = sum &+ UInt64(littleEndian: word)
                    index += 8
                }
            } catch {
                return nil
            }
        }
        let hex = String(format: "%016llx", sum)
        cacheLock.lock()
        if cache.count > 128 { cache.removeAll() }
        cache[cacheKey] = hex
        cacheLock.unlock()
        return (hex, fileSize)
    }
}

// MARK: - File-name parsing

enum VideoFileName {
    static func parse(_ url: URL) -> (title: String, year: Int?, season: Int?, episode: Int?, releaseGroup: String?) {
        let base = url.deletingPathExtension().lastPathComponent
        var title = base
        var year: Int?
        var season: Int?
        var episode: Int?
        var releaseGroup: String?
        if let match = firstMatch(pattern: #"(?i)S(\d{1,2})E(\d{1,2})"#, in: base) {
            season = Int(match.groups[1]); episode = Int(match.groups[2])
            title = String(base[..<match.range.lowerBound]).replacingOccurrences(of: ".", with: " ").trimmingCharacters(in: .whitespaces)
        }
        if let match = firstMatch(pattern: #"\b(19\d{2}|20\d{2})\b"#, in: base) {
            year = Int(match.groups[0])
            if season == nil {
                title = String(base[..<match.range.lowerBound]).replacingOccurrences(of: ".", with: " ").trimmingCharacters(in: .whitespaces)
            }
        }
        if title.isEmpty { title = base }
        if let dash = base.range(of: "-", options: .backwards) {
            let group = String(base[dash.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !group.isEmpty && group.count <= 20 { releaseGroup = group }
        }
        return (title, year, season, episode, releaseGroup)
    }

    private static func firstMatch(pattern: String, in text: String) -> (range: Range<String.Index>, groups: [String])? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let result = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        var groups: [String] = []
        for i in 0..<result.numberOfRanges {
            let r = result.range(at: i)
            groups.append(r.location == NSNotFound ? "" : (text as NSString).substring(with: r))
        }
        guard let swiftRange = Range(result.range, in: text) else { return nil }
        return (swiftRange, groups)
    }
}

// MARK: - Shared HTTP / JSON helpers

enum SubtitleHTTP {
    private static let searchSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }()

    private static let downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    static func session(timeout: TimeInterval = 5) -> URLSession {
        timeout <= 5 ? searchSession : downloadSession
    }

    static func fetchJSON(url: URL, headers: [String: String] = [:], timeout: TimeInterval = 5) async throws -> Any {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session(timeout: timeout).data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "MacPlayer.Subtitles", code: 1, userInfo: [NSLocalizedDescriptionKey: "HTTP error for \(url.host ?? "")"])
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    static func fetchData(url: URL, headers: [String: String] = [:], timeout: TimeInterval = 5) async throws -> Data {
        // Subtitle CDNs often hand out plain http:// file links, which
        // App Transport Security blocks ("needs a secure connection").
        // Prefer the https version of the same URL; fall back to the
        // original (covered by the narrow ATS exception in Info.plist)
        // when https fails. Failures log host + path (never the query,
        // which may carry a token) so a future failure is diagnosable.
        if url.scheme == "http", var secure = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            secure.scheme = "https"
            if let secureURL = secure.url {
                do {
                    return try await fetchDataOnce(url: secureURL, headers: headers, timeout: timeout)
                } catch {
                    NSLog("MacPlayer: https subtitle download failed for \(secureURL.host ?? "")\(secureURL.path), falling back to http: \(error)")
                }
            }
        }
        do {
            return try await fetchDataOnce(url: url, headers: headers, timeout: timeout)
        } catch {
            NSLog("MacPlayer: subtitle download failed for \(url.host ?? "")\(url.path): \(error)")
            throw error
        }
    }

    private static func fetchDataOnce(url: URL, headers: [String: String], timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session(timeout: timeout).data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "MacPlayer.Subtitles", code: 1, userInfo: [NSLocalizedDescriptionKey: "HTTP error for \(url.host ?? "")"])
        }
        return data
    }

    static func string(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
            if let value = dict[key] as? NSNumber { return value.stringValue }
        }
        return nil
    }

    static func int(_ dict: [String: Any], keys: [String]) -> Int {
        for key in keys {
            if let value = dict[key] as? Int { return value }
            if let value = dict[key] as? NSNumber { return value.intValue }
        }
        return 0
    }

    static func bool(_ dict: [String: Any], keys: [String]) -> Bool {
        for key in keys {
            if let value = dict[key] as? Bool { return value }
            if let value = dict[key] as? NSNumber { return value.boolValue }
        }
        return false
    }
}

// MARK: - Provider 1: OpenSubtitles.com (global default)

struct OpenSubtitlesProvider: SubtitleProvider {
    let id = "opensubtitles"
    let displayName = "OpenSubtitles.com"
    var isConfigured: Bool { !(SubtitleSettings.openSubtitlesApiKey ?? "").isEmpty }

    func search(query: SubtitleQuery) async throws -> [SubtitleItem] {
        guard let apiKey = SubtitleSettings.openSubtitlesApiKey, !apiKey.isEmpty else { return [] }
        let langParam = SubtitleLanguage.openSubtitlesCodes(query.languages)
        if let hash = query.movieHash {
            // A hash-request failure (network/rate-limit) must not kill the
            // whole search: fall through to the title search below.
            do {
                let hashHits = try await fetchSubtitles(
                    apiKey: apiKey,
                    queryItems: [
                        URLQueryItem(name: "languages", value: langParam),
                        URLQueryItem(name: "moviehash", value: hash),
                    ],
                    fallbackTitle: query.title,
                    allowHashMatch: true
                )
                if !hashHits.isEmpty {
                    return hashHits
                }
            } catch {
                NSLog("MacPlayer: OpenSubtitles hash search failed, trying title search: \(error)")
            }
        }
        var titleItems: [URLQueryItem] = [
            URLQueryItem(name: "languages", value: langParam),
            URLQueryItem(name: "query", value: query.title),
        ]
        if let year = query.year { titleItems.append(URLQueryItem(name: "year", value: "\(year)")) }
        if let season = query.season { titleItems.append(URLQueryItem(name: "season_number", value: "\(season)")) }
        if let episode = query.episode { titleItems.append(URLQueryItem(name: "episode_number", value: "\(episode)")) }
        return try await fetchSubtitles(
            apiKey: apiKey,
            queryItems: titleItems,
            fallbackTitle: query.title,
            allowHashMatch: false
        )
    }

    private func fetchSubtitles(
        apiKey: String,
        queryItems: [URLQueryItem],
        fallbackTitle: String,
        allowHashMatch: Bool
    ) async throws -> [SubtitleItem] {
        var components = URLComponents(string: "https://api.opensubtitles.com/api/v1/subtitles")!
        components.queryItems = queryItems
        let headers = ["Api-Key": apiKey, "User-Agent": "MacPlayer v1.0", "Accept": "application/json"]
        let json = try await SubtitleHTTP.fetchJSON(url: components.url!, headers: headers)
        guard let root = json as? [String: Any],
              let records = root["data"] as? [[String: Any]] else { return [] }

        var seen = Set<String>()
        var results: [SubtitleItem] = []
        for record in records {
            let attributes = record["attributes"] as? [String: Any] ?? record
            let files = attributes["files"] as? [[String: Any]] ?? []
            let firstFile = files.first
            guard let fileID = firstFile.flatMap({ SubtitleHTTP.string($0, keys: ["file_id", "fileid"]) })
                    ?? SubtitleHTTP.string(attributes, keys: ["file_id", "subtitle_id"]) else {
                continue
            }
            guard seen.insert(fileID).inserted else { continue }
            let language = SubtitleHTTP.string(attributes, keys: ["language"]) ?? "en"
            let name = SubtitleHTTP.string(attributes, keys: ["release"])
                ?? firstFile.flatMap { SubtitleHTTP.string($0, keys: ["file_name"]) }
                ?? SubtitleHTTP.string(attributes, keys: ["file_name", "name"])
                ?? fallbackTitle
            let downloads = SubtitleHTTP.int(attributes, keys: ["download_count", "downloads"])
            let hashMatched = allowHashMatch && SubtitleHTTP.bool(attributes, keys: ["moviehash_match"])
            let ext = SubtitleFiles.extensionFromName(name) ?? "srt"
            results.append(SubtitleItem(
                id: "os-\(fileID)",
                providerID: id, providerName: displayName, name: name,
                language: language, format: ext, downloadCount: downloads,
                hashMatch: hashMatched, releaseGroupMatch: false, fileID: fileID))
        }
        return results
    }

    func download(_ item: SubtitleItem, to directory: URL) async throws -> [URL] {
        guard let apiKey = SubtitleSettings.openSubtitlesApiKey, !apiKey.isEmpty,
              let fileID = item.fileID, let fileIDInt = Int(fileID) else { return [] }
        let url = URL(string: "https://api.opensubtitles.com/api/v1/download")!
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        request.setValue("MacPlayer v1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["file_id": fileIDInt])
        let (data, response) = try await SubtitleHTTP.session(timeout: 10).data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let link = json["link"] as? String, let linkURL = URL(string: link) else { return [] }
        let fileData = try await SubtitleHTTP.fetchData(url: linkURL, timeout: 10)
        let remoteName = (json["file_name"] as? String) ?? item.name
        return try await SubtitleFiles.saveDownloaded(data: fileData, fileName: remoteName, to: directory)
    }
}

// MARK: - Provider 2: Assrt / 伪射手网 (Chinese default)

struct AssrtProvider: SubtitleProvider {
    let id = "assrt"
    let displayName = "Assrt（伪射手网）"
    var isConfigured: Bool { !(SubtitleSettings.assrtToken ?? "").isEmpty }

    func search(query: SubtitleQuery) async throws -> [SubtitleItem] {
        guard let token = SubtitleSettings.assrtToken, !token.isEmpty else { return [] }
        var components = URLComponents(string: "https://api.assrt.net/v1/sub/search")!
        components.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "q", value: query.title),
            URLQueryItem(name: "count", value: "20"),
            URLQueryItem(name: "pos", value: "0"),
        ]
        let json = try await SubtitleHTTP.fetchJSON(url: components.url!)
        let records = extractSubs(from: json)
        var seen = Set<String>()
        var results: [SubtitleItem] = []
        for record in records {
            guard let idValue = SubtitleHTTP.string(record, keys: ["id", "subtitle_id"]) else { continue }
            guard seen.insert(idValue).inserted else { continue }
            let name = SubtitleHTTP.string(record, keys: ["native_name", "videoname", "name", "title"]) ?? query.title
            let urlString = SubtitleHTTP.string(record, keys: ["url", "download_url", "link"])
            let subtype = SubtitleHTTP.string(record, keys: ["subtype"]) ?? ""
            let ext = SubtitleFiles.extensionFromName(subtype) ?? SubtitleFiles.extensionFromName(name) ?? "srt"
            results.append(SubtitleItem(
                id: "assrt-\(idValue)", providerID: id, providerName: displayName,
                name: name, language: "zh-Hans", format: ext,
                downloadCount: SubtitleHTTP.int(record, keys: ["download_count", "downloads"]),
                hashMatch: false, releaseGroupMatch: false, fileID: idValue,
                downloadURL: urlString.flatMap(URL.init(string:))))
        }
        return results
    }

    func download(_ item: SubtitleItem, to directory: URL) async throws -> [URL] {
        guard let token = SubtitleSettings.assrtToken, !token.isEmpty else { return [] }
        if let direct = item.downloadURL {
            let data = try await SubtitleHTTP.fetchData(url: direct, timeout: 10)
            return try await SubtitleFiles.saveDownloaded(data: data, fileName: item.name, to: directory)
        }
        guard let fileID = item.fileID else { return [] }
        var components = URLComponents(string: "https://api.assrt.net/v1/sub/detail")!
        components.queryItems = [URLQueryItem(name: "token", value: token), URLQueryItem(name: "id", value: fileID)]
        let json = try await SubtitleHTTP.fetchJSON(url: components.url!)
        let records = extractSubs(from: json)
        guard let record = records.first,
              let urlString = SubtitleHTTP.string(record, keys: ["url", "download_url", "link"]),
              let url = URL(string: urlString) else { return [] }
        let fileName = SubtitleHTTP.string(record, keys: ["filename", "native_name"]) ?? item.name
        let data = try await SubtitleHTTP.fetchData(url: url, timeout: 10)
        return try await SubtitleFiles.saveDownloaded(data: data, fileName: fileName, to: directory)
    }

    private func extractSubs(from json: Any) -> [[String: Any]] {
        guard let root = json as? [String: Any] else { return [] }
        if let subObj = root["sub"] as? [String: Any], let subs = subObj["subs"] as? [[String: Any]] {
            return subs
        }
        if let subs = root["subs"] as? [[String: Any]] { return subs }
        if let data = root["data"] as? [[String: Any]] { return data }
        return []
    }
}

// MARK: - Provider 3: SubDL (global fallback)

struct SubDLProvider: SubtitleProvider {
    let id = "subdl"
    let displayName = "SubDL"
    var isConfigured: Bool { !(SubtitleSettings.subdlApiKey ?? "").isEmpty }

    func search(query: SubtitleQuery) async throws -> [SubtitleItem] {
        guard let apiKey = SubtitleSettings.subdlApiKey, !apiKey.isEmpty else { return [] }
        var components = URLComponents(string: "https://api.subdl.com/api/v1/subtitles")!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "film_name", value: query.title),
            URLQueryItem(name: "languages", value: SubtitleLanguage.subdlCodes(query.languages)),
        ]
        if let year = query.year { items.append(URLQueryItem(name: "year", value: "\(year)")) }
        if let season = query.season, let episode = query.episode {
            items.append(URLQueryItem(name: "type", value: "tv"))
            items.append(URLQueryItem(name: "season_number", value: "\(season)"))
            items.append(URLQueryItem(name: "episode_number", value: "\(episode)"))
        } else {
            items.append(URLQueryItem(name: "type", value: "movie"))
        }
        components.queryItems = items
        let json = try await SubtitleHTTP.fetchJSON(url: components.url!)
        guard let root = json as? [String: Any],
              let records = root["subtitles"] as? [[String: Any]] else { return [] }

        var seen = Set<String>()
        var results: [SubtitleItem] = []
        for record in records {
            let idValue = SubtitleHTTP.string(record, keys: ["subtitle_id", "id", "file_id"])
            let rawURL = SubtitleHTTP.string(record, keys: ["url", "download_url", "link"])
            let resolvedURL = resolveDownloadURL(rawURL: rawURL, fileID: idValue)
            let dedupKey = idValue ?? resolvedURL?.absoluteString ?? UUID().uuidString
            guard seen.insert(dedupKey).inserted else { continue }
            let name = SubtitleHTTP.string(record, keys: ["release_name", "name", "file_name"]) ?? query.title
            let language = SubtitleHTTP.string(record, keys: ["language", "lang"]) ?? "en"
            let ext = SubtitleFiles.extensionFromName(name) ?? "srt"
            results.append(SubtitleItem(
                id: "subdl-\(dedupKey)", providerID: id, providerName: displayName,
                name: name, language: language, format: ext,
                downloadCount: SubtitleHTTP.int(record, keys: ["download_count", "downloads"]),
                hashMatch: false, releaseGroupMatch: false, fileID: idValue,
                downloadURL: resolvedURL))
        }
        return results
    }

    func download(_ item: SubtitleItem, to directory: URL) async throws -> [URL] {
        let fallbackURL = item.fileID.flatMap { URL(string: "https://dl.subdl.com/subtitle/\($0).zip") }
        guard let url = item.downloadURL ?? fallbackURL else { return [] }
        let data = try await SubtitleHTTP.fetchData(url: url, timeout: 10)
        return try await SubtitleFiles.saveDownloaded(data: data, fileName: item.name, to: directory)
    }

    private func resolveDownloadURL(rawURL: String?, fileID: String?) -> URL? {
        if let raw = rawURL, !raw.isEmpty {
            if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
                return URL(string: raw)
            }
            if raw.hasPrefix("/") {
                return URL(string: "https://dl.subdl.com\(raw)")
            }
            return URL(string: "https://dl.subdl.com/\(raw)")
        }
        if let id = fileID, !id.isEmpty {
            return URL(string: "https://dl.subdl.com/subtitle/\(id).zip")
        }
        return nil
    }
}

// MARK: - Downloaded files: ZIP / plain subtitle handling

enum SubtitleFiles {
    static let supportedExtensions: Set<String> = ["srt", "ass", "ssa", "vtt"]

    static func extensionFromName(_ name: String) -> String? {
        let lower = name.lowercased()
        for ext in supportedExtensions {
            if lower.hasSuffix(".\(ext)") || lower == ext {
                return ext
            }
        }
        return nil
    }

    static func sniffExtension(data: Data, fileName: String) -> String {
        if let fromName = extensionFromName(fileName) {
            return fromName
        }
        let prefix = String(decoding: data.prefix(256), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if prefix.hasPrefix("WEBVTT") { return "vtt" }
        if prefix.contains("[Script Info]") || prefix.contains("[V4+ Styles]") { return "ass" }
        if prefix.contains("[V4 Styles]") { return "ssa" }
        return "srt"
    }

    static func saveDownloaded(data: Data, fileName: String, to directory: URL) async throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let isZip = data.prefix(2) == Data([0x50, 0x4B]) // "PK"
        if !isZip {
            let ext = sniffExtension(data: data, fileName: fileName)
            let url = directory.appendingPathComponent("download.\(ext)")
            try data.write(to: url, options: [.atomic])
            return [url]
        }
        let zipURL = directory.appendingPathComponent("download.zip")
        try data.write(to: zipURL, options: [.atomic])
        let extractDir = directory.appendingPathComponent("extracted")
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            process.arguments = ["-o", "-j", zipURL.path, "-d", extractDir.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { proc in
                continuation.resume(returning: proc.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else { return [] }
        let candidates = (try? FileManager.default.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil)) ?? []
        return candidates.filter { supportedExtensions.contains($0.pathExtension.lowercased()) }
    }

    /// Pick the downloaded file inside a ZIP that best matches the video
    /// (basename / SxxExx episode token + preferred language hints + format).
    static func pickBest(_ files: [URL], for videoURL: URL, language: String) -> URL? {
        guard !files.isEmpty else { return nil }
        if files.count == 1 { return files[0] }

        let base = videoURL.deletingPathExtension().lastPathComponent.lowercased()
        let parsed = VideoFileName.parse(videoURL)
        let epToken: String? = {
            if let s = parsed.season, let e = parsed.episode {
                return String(format: "s%02de%02d", s, e)
            }
            return nil
        }()
        let langHints = SubtitleLanguage.filenameHints(for: language)

        return files.max { lhs, rhs in
            scoreCandidate(lhs, base: base, epToken: epToken, langHints: langHints)
                < scoreCandidate(rhs, base: base, epToken: epToken, langHints: langHints)
        }
    }

    private static func scoreCandidate(_ url: URL, base: String, epToken: String?, langHints: [String]) -> Int {
        let name = url.lastPathComponent.lowercased()
        var score = 0
        if name.contains(base) { score += 50 }
        if let ep = epToken, name.contains(ep) { score += 30 }
        if langHints.contains(where: { name.contains($0) }) { score += 20 }
        switch url.pathExtension.lowercased() {
        case "ass": score += 5
        case "srt": score += 4
        case "ssa": score += 3
        case "vtt": score += 2
        default: break
        }
        return score
    }

    /// Return a non-colliding destination URL so existing user-tuned
    /// subtitles are never silently overwritten.
    static func uniqueDestinationURL(directory: URL, videoBase: String, langToken: String, ext: String) -> URL {
        let fm = FileManager.default
        let primary = directory.appendingPathComponent("\(videoBase).\(langToken).\(ext)")
        if !fm.fileExists(atPath: primary.path) {
            return primary
        }
        for idx in 1...999 {
            let candidate = directory.appendingPathComponent("\(videoBase).\(langToken).\(idx).\(ext)")
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return directory.appendingPathComponent("\(videoBase).\(langToken).\(UUID().uuidString.prefix(6)).\(ext)")
    }
}

// MARK: - Manager: order, ranking, timeout, fallback

final class SubtitleDownloader {
    static let shared = SubtitleDownloader()

    var providers: [SubtitleProvider] {
        var list: [SubtitleProvider] = [OpenSubtitlesProvider()]
        if SubtitleSettings.preferredLanguages.contains(where: { SubtitleLanguage.isChinese($0) }) {
            list.append(AssrtProvider())
        }
        list.append(SubDLProvider())
        return list
    }

    /// Local subtitles for a video: matches `<video>.<ext>` as well as
    /// `<video>.<lang>[.<n>].<ext>` (including files saved by `downloadAndSave`)
    /// in the video directory and `sub/` / `subtitles/` subdirectories.
    func localSubtitles(for videoURL: URL) -> [URL] {
        let folder = videoURL.deletingLastPathComponent()
        let baseLower = videoURL.deletingPathExtension().lastPathComponent.lowercased()
        let prefixDot = baseLower + "."
        let searchDirs = [
            folder,
            folder.appendingPathComponent("sub", isDirectory: true),
            folder.appendingPathComponent("subtitles", isDirectory: true),
        ]
        let fm = FileManager.default
        var found: [URL] = []
        for dir in searchDirs {
            guard let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries {
                guard let vals = try? entry.resourceValues(forKeys: [.isRegularFileKey]),
                      vals.isRegularFile == true else { continue }
                let ext = entry.pathExtension.lowercased()
                guard SubtitleFiles.supportedExtensions.contains(ext) else { continue }
                let stem = entry.deletingPathExtension().lastPathComponent.lowercased()
                if stem == baseLower || stem.hasPrefix(prefixDot) {
                    found.append(entry)
                }
            }
        }
        return found
    }

    func makeQuery(for videoURL: URL) -> SubtitleQuery {
        let parsed = VideoFileName.parse(videoURL)
        let hash = MovieHash.compute(for: videoURL)
        return SubtitleQuery(
            movieHash: hash?.hash, fileSize: hash?.size,
            title: parsed.title, year: parsed.year, season: parsed.season,
            episode: parsed.episode, releaseGroup: parsed.releaseGroup,
            languages: SubtitleSettings.preferredLanguages, videoURL: videoURL)
    }

    func searchAll(for videoURL: URL) async -> [SubtitleItem] {
        let query = makeQuery(for: videoURL)
        let configured = providers.filter { $0.isConfigured }
        guard !configured.isEmpty else { return [] }
        let results: [SubtitleItem] = await withTimeout(seconds: 5) {
            await withTaskGroup(of: [SubtitleItem].self) { group in
                for provider in configured {
                    group.addTask {
                        (try? await provider.search(query: query)) ?? []
                    }
                }
                var merged: [SubtitleItem] = []
                for await items in group { merged.append(contentsOf: items) }
                return merged
            }
        } ?? []
        return rank(deduplicate(results), query: query)
    }

    private func deduplicate(_ items: [SubtitleItem]) -> [SubtitleItem] {
        var seen = Set<String>()
        var out: [SubtitleItem] = []
        for item in items {
            let key = "\(item.providerID):\(item.fileID ?? item.downloadURL?.absoluteString ?? item.id)"
            if seen.insert(key).inserted {
                out.append(item)
            }
        }
        return out
    }

    /// Rank: hash match > release-group match > downloads > normalized language preference.
    func rank(_ items: [SubtitleItem], query: SubtitleQuery) -> [SubtitleItem] {
        let normalizedPrefs = query.languages.map { SubtitleLanguage.normalize($0) }
        return items.map { item in
            var scored = item
            var score = 0
            if item.hashMatch { score += 100 }
            if let group = query.releaseGroup, item.name.localizedCaseInsensitiveContains(group) {
                score += 30
                scored.releaseGroupMatch = true
            }
            score += min(20, item.downloadCount / 100)
            let normItemLang = SubtitleLanguage.normalize(item.language)
            if let index = normalizedPrefs.firstIndex(of: normItemLang) {
                score += max(2, 10 - index)
            } else if SubtitleLanguage.isChinese(normItemLang),
                      normalizedPrefs.contains(where: { SubtitleLanguage.isChinese($0) }) {
                score += 7
            }
            scored.score = score
            return scored
        }.sorted { $0.score > $1.score }
    }

    /// Download one hit and save it beside the video without overwriting
    /// any existing subtitle file.
    func downloadAndSave(_ item: SubtitleItem, for videoURL: URL) async throws -> URL? {
        let provider = providers.first { $0.id == item.providerID }
        guard let provider else { return nil }
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacPlayer-sub-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let files = try await provider.download(item, to: tmpDir)
        guard let best = SubtitleFiles.pickBest(files, for: videoURL, language: item.language) else { return nil }
        let ext = SubtitleFiles.supportedExtensions.contains(best.pathExtension.lowercased())
            ? best.pathExtension.lowercased()
            : "srt"
        let langToken = SubtitleLanguage.safeFileToken(item.language)
        let destination = SubtitleFiles.uniqueDestinationURL(
            directory: videoURL.deletingLastPathComponent(),
            videoBase: videoURL.deletingPathExtension().lastPathComponent,
            langToken: langToken,
            ext: ext
        )
        try FileManager.default.copyItem(at: best, to: destination)
        return destination
    }

    private func withTimeout<T>(seconds: Double, _ work: @escaping () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? nil
        }
    }
}
