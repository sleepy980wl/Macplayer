import AppKit
import CMPV
import Foundation

// MARK: - Rendering choice (read this before changing it)
//
// MacPlayer renders with the `wid` path, NOT with the libmpv Render API
// (`mpv_render_context_create`).
//
// `vo=gpu` (native Cocoa OpenGL) is the only video output used here, on
// purpose: `vo=gpu-next` does not reliably render into an embedded `wid`
// view on macOS, and on machines without MoltenVK it fell back to `gpu`
// anyway. With `wid` + `vo=gpu`, libmpv creates an NSOpenGLView subview
// of the given NSView — and an NSOpenGLView renders black when any of its
// ancestors is layer-backed, so neither the video view nor the window's
// content view may set `wantsLayer = true` (see VideoView below).
// VideoToolbox zero-copy (`hwdec=videotoolbox`) works natively with this
// path.

/// Events the UI needs from the engine. All callbacks arrive on the main queue.
protocol MPVPlayerDelegate: AnyObject {
    func player(_ player: MPVPlayer, didUpdateTime time: Double, duration: Double)
    func player(_ player: MPVPlayer, didChangePaused paused: Bool)
    func playerDidFinishFile(_ player: MPVPlayer)
    func player(_ player: MPVPlayer, didUpdateHardwareDecode hwdec: String)
    func player(_ player: MPVPlayer, didEncounterError message: String)
}

/// Clean-room libmpv wrapper. No IINA code is used; only the public
/// libmpv C API is called.
final class MPVPlayer {
    weak var delegate: MPVPlayerDelegate?

    private let videoView: NSView
    private var handle: OpaquePointer?
    private let commandQueue = DispatchQueue(label: "com.macplayer.mpv-command")
    private let stateLock = NSLock()
    private let eventGroup = DispatchGroup()
    private var eventThreadRunning = false
    private var isShutDown = false
    private var lastNotifiedTime: Double = -1

    private var _currentURL: URL?
    var currentURL: URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentURL
    }

    private var _time: Double = 0
    var time: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _time
    }

    private var _duration: Double = 0
    var duration: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _duration
    }

    private var _isPaused: Bool = true
    var isPaused: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isPaused
    }

    private var _hwdecCurrent: String = "unknown"
    var hwdecCurrent: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _hwdecCurrent
    }

    private var _volume: Double
    var volume: Double {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _volume
        }
        set {
            let clamped = min(100, max(0, newValue))
            stateLock.lock()
            _volume = clamped
            stateLock.unlock()
            setDoublePropertyAsync("volume", value: clamped)
        }
    }

    private var _speed: Double
    var speed: Double {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _speed
        }
        set {
            let clamped = min(4, max(0.25, newValue))
            stateLock.lock()
            _speed = clamped
            stateLock.unlock()
            setDoublePropertyAsync("speed", value: clamped)
        }
    }

    private(set) var initError: String?

    init(videoView: NSView, initialVolume: Double = 100, initialSpeed: Double = 1, initialSubtitleDelay: Double = 0) {
        self.videoView = videoView
        self._volume = min(100, max(0, initialVolume))
        self._speed = min(4, max(0.25, initialSpeed))
        createHandle(initialSubtitleDelay: initialSubtitleDelay)
    }

    deinit {
        shutdown()
    }

    /// Cleanly stop the event loop and destroy the libmpv handle.
    func shutdown() {
        stateLock.lock()
        if isShutDown {
            stateLock.unlock()
            return
        }
        isShutDown = true
        eventThreadRunning = false
        let currentHandle = handle
        stateLock.unlock()

        if let currentHandle {
            mpv_wakeup(currentHandle)
        }
        _ = eventGroup.wait(timeout: .now() + 2.0)

        commandQueue.sync {
            if let h = self.handle {
                self.handle = nil
                mpv_terminate_destroy(h)
            }
        }
    }

    // MARK: - Setup

    private func createHandle(initialSubtitleDelay: Double) {
        setlocale(LC_NUMERIC, "C")

        guard let handle = mpv_create() else {
            let msg = "播放引擎初始化失败（mpv_create 返回空）"
            NSLog("MacPlayer: mpv_create failed")
            initError = msg
            notifyError(msg)
            return
        }
        self.handle = handle

        // Video output / rendering: vo=gpu only, with the context pinned to
        // the native Cocoa OpenGL path. gpu-next does not reliably render
        // into an embedded wid view (black screen with audio still
        // playing), and without MoltenVK it fell back to gpu anyway.
        // hwdec=videotoolbox,videotoolbox-copy lets mpv fall back during
        // decoder creation for the current file instead of waiting for the
        // next.
        setOption("vo", "gpu")
        setOption("gpu-api", "opengl")
        setOption("gpu-context", "mac")
        setOption("hwdec", "videotoolbox,videotoolbox-copy")
        setOption("hwdec-codecs", "all")

        // Audio, sync, lean cache, subtitles.
        setOption("ao", "coreaudio")
        setOption("audio-channels", "auto-safe")
        setOption("video-sync", "display-resample")
        setOption("cache", "yes")
        setOption("demuxer-max-bytes", "150MiB")
        setOption("demuxer-max-back-bytes", "50MiB")
        setOption("demuxer-readahead-secs", "20")
        setOption("sub-auto", "fuzzy")
        setOption("sub-file-paths", "sub:subtitles")
        setOption("sub-ass-override", "yes")
        setOption("sub-codepage", "auto")
        setOption("tone-mapping", "bt.2390")
        setOption("hdr-compute-peak", "yes")

        // Restore persisted playback preferences.
        setOption("volume", String(format: "%.1f", _volume))
        setOption("speed", String(format: "%.2f", _speed))
        if initialSubtitleDelay != 0 {
            setOption("sub-delay", String(format: "%.1f", initialSubtitleDelay))
        }

        // Write mpv's own log to a file as well, so a black screen can be
        // diagnosed from a normal Finder launch (no Terminal needed):
        // ~/Library/Logs/MacPlayer/mpv.log
        let mpvLogURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MacPlayer/mpv.log")
        try? FileManager.default.createDirectory(
            at: mpvLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        setOption("log-file", mpvLogURL.path)

        setOption("osd-level", "0")
        setOption("input-default-bindings", "no")
        setOption("keep-open", "no")

        var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(videoView).toOpaque()))
        let widResult = withUnsafePointer(to: &wid) { ptr in
            mpv_set_option(handle, "wid", MPV_FORMAT_INT64, UnsafeMutableRawPointer(mutating: ptr))
        }
        if widResult < 0 {
            NSLog("MacPlayer: mpv_set_option wid failed: \(errorString(widResult))")
        }
        NSLog("MacPlayer: video view frame \(videoView.frame), in window: \(videoView.window != nil)")

        let initResult = mpv_initialize(handle)
        if initResult < 0 {
            let msg = "播放引擎初始化失败：\(errorString(initResult))"
            NSLog("MacPlayer: mpv_initialize failed: \(errorString(initResult))")
            mpv_terminate_destroy(handle)
            self.handle = nil
            initError = msg
            notifyError(msg)
            return
        }

        // Forward mpv's own log messages to NSLog, otherwise a failed video
        // output leaves no trace at all (that is why the first black-screen
        // log contained no mpv lines).
        let logResult = mpv_request_log_messages(handle, "v")
        if logResult < 0 {
            NSLog("MacPlayer: mpv_request_log_messages failed: \(errorString(logResult))")
        }

        observe("time-pos", format: MPV_FORMAT_DOUBLE)
        observe("duration", format: MPV_FORMAT_DOUBLE)
        observe("pause", format: MPV_FORMAT_FLAG)
        observe("volume", format: MPV_FORMAT_DOUBLE)
        observe("speed", format: MPV_FORMAT_DOUBLE)
        observe("hwdec-current", format: MPV_FORMAT_STRING)
        startEventLoop()
    }

    // MARK: - Playback

    func load(url: URL) {
        if let err = initError {
            notifyError(err)
            return
        }
        stateLock.lock()
        _currentURL = url
        _time = 0
        _duration = 0
        lastNotifiedTime = -1
        stateLock.unlock()
        commandAsync(["loadfile", url.path, "replace"])
    }

    func play() { setPropertyAsync("pause", "no") }
    func pause() { setPropertyAsync("pause", "yes") }

    func togglePlayPause() {
        if isPaused { play() } else { pause() }
    }

    func seek(to seconds: Double) {
        let dur = duration
        guard dur > 0 else { return }
        let clamped = min(dur, max(0, seconds))
        stateLock.lock()
        _time = clamped
        stateLock.unlock()
        setDoublePropertyAsync("time-pos", value: clamped)
    }

    func seekBy(seconds: Double) {
        let dur = duration
        let target = max(0, time + seconds)
        let clamped = dur > 0 ? min(dur, target) : target
        stateLock.lock()
        _time = clamped
        stateLock.unlock()
        setDoublePropertyAsync("time-pos", value: clamped)
    }

    func setSpeed(_ value: Double) { speed = value }
    func setVolume(_ value: Double) { volume = value }

    func addSubtitle(url: URL) {
        commandAsync(["sub-add", url.path, "select"])
    }

    func disableSubtitle() {
        setPropertyAsync("sid", "no")
    }

    func setSubtitleDelay(_ seconds: Double) {
        setDoublePropertyAsync("sub-delay", value: seconds)
    }

    @discardableResult
    func screenshot(to url: URL) -> Bool {
        let result = commandSync(["screenshot-to-file", url.path])
        return result >= 0
    }

    /// Read the active hardware decoder reported by libmpv (`hwdec-current`).
    /// Fallback from `videotoolbox` to `videotoolbox-copy` is handled natively
    /// by libmpv via `hwdec=videotoolbox,videotoolbox-copy` during decoder init.
    /// The property is unavailable (nil/empty) when no video decoder is
    /// active, e.g. video output failed: report "no" (software) instead of
    /// silently returning, so the UI never stays stuck on "待检测".
    func checkHardwareDecode() {
        let current = getStringProperty("hwdec-current") ?? ""
        let normalized = current.isEmpty ? "no" : current
        stateLock.lock()
        _hwdecCurrent = normalized
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.player(self, didUpdateHardwareDecode: normalized)
        }
    }

    // MARK: - libmpv helpers

    private func setOption(_ name: String, _ value: String) {
        guard let handle else { return }
        let result = mpv_set_option_string(handle, name, value)
        if result < 0 {
            NSLog("MacPlayer: mpv_set_option_string \(name)=\(value) failed: \(errorString(result))")
        }
    }

    private func observe(_ name: String, format: mpv_format) {
        guard let handle else { return }
        let result = mpv_observe_property(handle, 0, name, format)
        if result < 0 {
            NSLog("MacPlayer: mpv_observe_property \(name) failed: \(errorString(result))")
        }
    }

    private func commandAsync(_ args: [String]) {
        commandQueue.async { [weak self] in
            guard let self, let handle = self.handle else { return }
            let result = self.withCStrings(args) { cArgs in
                mpv_command(handle, cArgs)
            }
            if result < 0 {
                NSLog("MacPlayer: mpv_command \(args.first ?? "") failed: \(self.errorString(result))")
            }
        }
    }

    @discardableResult
    private func commandSync(_ args: [String]) -> Int32 {
        var result: Int32 = -1
        commandQueue.sync {
            guard let handle = self.handle else { return }
            result = self.withCStrings(args) { cArgs in
                mpv_command(handle, cArgs)
            }
        }
        if result < 0 {
            NSLog("MacPlayer: mpv_command \(args.first ?? "") failed: \(errorString(result))")
        }
        return result
    }

    private func setPropertyAsync(_ name: String, _ value: String) {
        commandQueue.async { [weak self] in
            guard let self, let handle = self.handle else { return }
            let result = mpv_set_property_string(handle, name, value)
            if result < 0 {
                NSLog("MacPlayer: mpv_set_property_string \(name) failed: \(self.errorString(result))")
            }
        }
    }

    private func setDoublePropertyAsync(_ name: String, value: Double) {
        commandQueue.async { [weak self] in
            guard let self, let handle = self.handle else { return }
            var v = value
            let result = mpv_set_property(handle, name, MPV_FORMAT_DOUBLE, &v)
            if result < 0 {
                NSLog("MacPlayer: mpv_set_property \(name) failed: \(self.errorString(result))")
            }
        }
    }

    private func getStringProperty(_ name: String) -> String? {
        var cString: UnsafeMutablePointer<CChar>?
        commandQueue.sync {
            guard let handle = self.handle else { return }
            cString = mpv_get_property_string(handle, name)
        }
        guard let cString else { return nil }
        defer { mpv_free(cString) }
        return String(cString: cString)
    }

    private func errorString(_ code: Int32) -> String {
        guard let cString = mpv_error_string(code) else { return "error \(code)" }
        return String(cString: cString)
    }

    private func withCStrings<T>(_ args: [String], _ body: (UnsafeMutablePointer<UnsafePointer<CChar>?>) -> T) -> T {
        var cStrings: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cStrings.append(nil)
        defer { cStrings.forEach { if let p = $0 { free(UnsafeMutablePointer(mutating: p)) } } }
        return cStrings.withUnsafeMutableBufferPointer { buffer in
            body(buffer.baseAddress!)
        }
    }

    // MARK: - Event loop

    private func isRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return eventThreadRunning && !isShutDown
    }

    private func startEventLoop() {
        stateLock.lock()
        guard let handle, !eventThreadRunning, !isShutDown else {
            stateLock.unlock()
            return
        }
        eventThreadRunning = true
        stateLock.unlock()

        eventGroup.enter()
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            defer {
                if let self {
                    self.stateLock.lock()
                    self.eventThreadRunning = false
                    self.stateLock.unlock()
                    self.eventGroup.leave()
                }
            }
            while let self, self.isRunning() {
                guard let event = mpv_wait_event(handle, 0.5) else { continue }
                let eventID = event.pointee.event_id
                if eventID == MPV_EVENT_NONE { continue }
                if eventID == MPV_EVENT_SHUTDOWN { break }
                if eventID == MPV_EVENT_PROPERTY_CHANGE {
                    self.handlePropertyChange(event)
                } else if eventID == MPV_EVENT_FILE_LOADED {
                    self.checkHardwareDecode()
                    self.logFileLoadedDiagnostics()
                } else if eventID == MPV_EVENT_LOG_MESSAGE {
                    self.handleLogMessage(event)
                } else if eventID == MPV_EVENT_END_FILE {
                    self.handleEndFile(event)
                }
            }
        }
    }

    /// Log what mpv thinks about the loaded file: codec, size, whether
    /// video output is actually configured. This is the first thing to
    /// check when the picture stays black while audio plays.
    private func logFileLoadedDiagnostics() {
        let codec = getStringProperty("video-codec") ?? "-"
        let width = getStringProperty("width") ?? "-"
        let height = getStringProperty("height") ?? "-"
        let voConfigured = getStringProperty("vo-configured") ?? "-"
        let hwdec = getStringProperty("hwdec-current") ?? ""
        NSLog("MacPlayer: file loaded: video-codec=\(codec) size=\(width)x\(height) vo-configured=\(voConfigured) hwdec-current=\(hwdec.isEmpty ? "-" : hwdec)")
    }

    private func handleLogMessage(_ event: UnsafeMutablePointer<mpv_event>) {
        guard let raw = event.pointee.data else { return }
        let msg = raw.assumingMemoryBound(to: mpv_event_log_message.self).pointee
        guard let prefix = msg.prefix, let text = msg.text else { return }
        let textStr = String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !textStr.isEmpty else { return }
        NSLog("MacPlayer: mpv [\(String(cString: prefix))] \(textStr)")
    }

    private func handleEndFile(_ event: UnsafeMutablePointer<mpv_event>) {
        guard let raw = event.pointee.data else { return }
        let endFile = raw.assumingMemoryBound(to: mpv_event_end_file.self).pointee
        if endFile.reason == MPV_END_FILE_REASON_EOF {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.playerDidFinishFile(self)
            }
        } else if endFile.reason == MPV_END_FILE_REASON_ERROR {
            let errText = errorString(endFile.error)
            NSLog("MacPlayer: playback error: \(errText)")
            notifyError("无法播放文件：\(errText)")
        }
    }

    private func handlePropertyChange(_ event: UnsafeMutablePointer<mpv_event>) {
        guard let raw = event.pointee.data else { return }
        let property = raw.assumingMemoryBound(to: mpv_event_property.self).pointee
        guard let nameCString = property.name else { return }
        let name = String(cString: nameCString)
        guard let propData = property.data else { return }

        switch name {
        case "time-pos":
            if property.format == MPV_FORMAT_DOUBLE {
                let value = propData.assumingMemoryBound(to: Double.self).pointee
                stateLock.lock()
                _time = value
                let shouldNotify = abs(value - lastNotifiedTime) >= 0.2 || value < 0.1
                if shouldNotify { lastNotifiedTime = value }
                let dur = _duration
                stateLock.unlock()
                if shouldNotify { notifyTime(value, dur) }
            }
        case "duration":
            if property.format == MPV_FORMAT_DOUBLE {
                let dur = propData.assumingMemoryBound(to: Double.self).pointee
                stateLock.lock()
                _duration = dur
                let t = _time
                stateLock.unlock()
                notifyTime(t, dur)
            }
        case "pause":
            if property.format == MPV_FORMAT_FLAG {
                let paused = propData.assumingMemoryBound(to: Int32.self).pointee != 0
                stateLock.lock()
                _isPaused = paused
                stateLock.unlock()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.delegate?.player(self, didChangePaused: paused)
                }
            }
        case "volume":
            if property.format == MPV_FORMAT_DOUBLE {
                let vol = propData.assumingMemoryBound(to: Double.self).pointee
                stateLock.lock()
                _volume = vol
                stateLock.unlock()
            }
        case "speed":
            if property.format == MPV_FORMAT_DOUBLE {
                let spd = propData.assumingMemoryBound(to: Double.self).pointee
                stateLock.lock()
                _speed = spd
                stateLock.unlock()
            }
        case "hwdec-current":
            if property.format == MPV_FORMAT_STRING {
                if let cString = propData.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                    let current = String(cString: cString)
                    let normalized = current.isEmpty ? "no" : current
                    stateLock.lock()
                    _hwdecCurrent = normalized
                    stateLock.unlock()
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.delegate?.player(self, didUpdateHardwareDecode: normalized)
                    }
                }
            }
        default:
            break
        }
    }

    private func notifyTime(_ t: Double, _ d: Double) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.player(self, didUpdateTime: t, duration: d)
        }
    }

    private func notifyError(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.player(self, didEncounterError: message)
        }
    }
}
