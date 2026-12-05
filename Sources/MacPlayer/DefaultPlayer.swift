import CoreServices
import Foundation

/// Set MacPlayer as the default app for the video/audio formats it
/// plays, so double-clicking a file in Finder opens it here and the
/// file shows the MacPlayer icon in Finder.
///
/// Uses LaunchServices' LSSetDefaultRoleHandlerForContentType (the
/// same call IINA/VLC use). It is deprecated since macOS 12 in favour
/// of NSWorkspace.setDefaultApplication(at:toOpenContentType:), but
/// that API is async and per-type, while this one is synchronous and
/// works on macOS 13.7.8; the deprecation warning is harmless. The
/// app must declare the UTIs in Info.plist (CFBundleDocumentTypes)
/// for the claim to stick, and the document type must carry
/// CFBundleTypeIconFile for Finder to show the app icon on the files.
enum DefaultPlayer {
    static let bundleID = "com.macplayer.app"

    /// (file extension, UTI) — kept in sync with MediaTypes and with
    /// CFBundleDocumentTypes in Info.plist.
    static let supportedTypes: [(ext: String, uti: String)] = [
        ("mp4", "public.mpeg-4"),
        ("mov", "com.apple.quicktime-movie"),
        ("m4v", "com.apple.mpeg-4-video"),
        ("mkv", "org.matroska.mkv"),
        ("avi", "public.avi"),
        ("flv", "com.adobe.flash-video"),
        ("wmv", "com.microsoft.windows-media-wmv"),
        ("webm", "org.webmproject.webm"),
        ("mpg", "public.mpeg"),
        ("mpeg", "public.mpeg"),
        ("mp3", "public.mp3"),
        ("m4a", "public.mpeg-4-audio"),
        ("wav", "com.microsoft.waveform-audio"),
        ("aac", "public.aac-audio"),
        ("flac", "org.xiph.flac"),
        ("ogg", "org.xiph.ogg"),
        ("aiff", "public.aiff-audio"),
        ("aif", "public.aiff-audio"),
    ]

    /// Is MacPlayer already the default handler for this UTI?
    static func isDefault(forUTI uti: String) -> Bool {
        guard let handler = LSCopyDefaultRoleHandlerForContentType(uti as CFString, .all) else {
            return false
        }
        return (handler.takeRetainedValue() as String) == bundleID
    }

    /// Set MacPlayer as the default handler for every supported type.
    /// Returns the extensions that failed (empty = all succeeded).
    @discardableResult
    static func setAsDefault() -> [String] {
        var failed: [String] = []
        for type in supportedTypes {
            let status = LSSetDefaultRoleHandlerForContentType(
                type.uti as CFString, .all, bundleID as CFString)
            if status != 0 {
                NSLog("MacPlayer: failed to set default for .\(type.ext) (\(type.uti)): OSStatus \(status)")
                failed.append(type.ext)
            }
        }
        return failed
    }

    /// One-line status for the Settings window.
    static func statusText() -> String {
        let done = supportedTypes.filter { isDefault(forUTI: $0.uti) }
        if done.isEmpty {
            return "尚未设为默认播放器"
        }
        if done.count == supportedTypes.count {
            return "已是全部 \(supportedTypes.count) 种格式的默认播放器"
        }
        let names = done.prefix(5).map(\.ext).joined(separator: "、")
        let more = done.count > 5 ? " 等 \(done.count) 种" : ""
        return "已是默认：\(names)\(more)"
    }
}
