import AppKit
import CMPV
import Foundation

// MARK: - Rendering choice (read this before changing it)
//
// MacPlayer renders with the libmpv Render API
// (`mpv_render_context_create`, OpenGL backend), NOT with the `wid`
// option.
//
// `wid` does NOT work on macOS in mpv 0.42: no macOS video code reads
// the WinID at all (grep WinID in mpv's video/out — only android,
// mediacodec_embed, x11 and w32 use it). `vo=gpu`'s MacCommon always
// creates its OWN NSView + NSWindow (video/out/mac/common.swift:
// initView/initWindow), so with `wid` the picture opens in a separate
// window instead of inside the app — the 1.0.18 bug. The render API
// is the only supported embedding path (render.h: "using the render
// API is recommended, because window embedding can cause various
// issues"), and it is also what IINA uses.
//
// So: `vo=libmpv`, and after mpv_initialize we create a render
// context (API_TYPE "opengl", OPENGL_INIT_PARAMS with dlsym-based
// as get_proc_address) and render each new frame into our own video
// view's framebuffer (FBO 0, FLIP_Y=1). The view is a plain NSView
// with an explicitly created NSOpenGLContext attached (see
// VideoView): NSOpenGLView's init crashed at launch in v1.1.1
// (EXC_BREAKPOINT in init(frame:pixelFormat:), before any mpv code
// ran). mpv needs a CGL context current on the calling thread for
// call (render_gl.h: "macOS: CGL is required"). VideoToolbox
// zero-copy hwdec works through the render API as well
// (`hwdec=videotoolbox`, videotoolbox-copy fallback).
//
// MoltenVK is NOT needed anymore (the render API uses OpenGL, not
// Vulkan) and was removed in v1.1.1: no bundled libMoltenVK.dylib,
// no VK_ICD_FILENAMES. vo=gpu + macvk is gone with it — do NOT
// bring back `wid` or `vo=gpu` expecting embedding to work.

// C callbacks for the render API. They must be plain global functions
// (no captures) so Swift can pass them as C function pointers.

/// mpv_render_context_set_update_callback target: mpv has a new frame.
/// Runs on an mpv thread — never render here, just ask the main thread
/// to draw (rendering from inside this callback is forbidden by the
/// render API's threading rules).
private func mpvRenderUpdateCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let player = Unmanaged<MPVPlayer>.fromOpaque(ctx).takeUnretainedValue()
    DispatchQueue.main.async { player.requestRender() }
}

/// mpv_opengl_init_params.get_proc_address: hand mpv the OpenGL entry
/// points it needs (dlsym over the linked OpenGL framework; see shim.h).
private func mpvGLGetProcAddress(_ ctx: UnsafeMutableRawPointer?, _ name: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard let name else { return nil }
    return macplayer_gl_get_proc_address(name)
}

/// Events the UI needs from the engine. All callbacks arrive on the main queue.
protocol MPVPlayerDelegate: AnyObject {
    func player(_ player: MPVPlayer, didUpdateTime time: Double, duration: Double)
    func player(_ player: MPVPlayer, didChangePaused paused: Bool)
    func playerDidFinishFile(_ player: MPVPlayer)
    func player(_ player: MPVPlayer, didUpdateHardwareDecode hwdec: String)
    func player(_ player: MPVPlayer, didEncounterError message: String)
    /// The auto-select heuristic switched to a louder audio track
    /// (see selectBestAudioTrack), e.g. a screen recording whose
    /// first track is near-silent.
    func player(_ player: MPVPlayer, didSwitchAudioTrackTo trackID: Int, bitrateKbps: Int)
}

/// One audio track of the loaded file, for the Audio menu and the
/// auto-select heuristic.
struct AudioTrackInfo {
    let id: Int
    let codec: String
    /// Demuxer bitrate in kbps, nil when the demuxer reports none.
    let bitrateKbps: Int?
    let lang: String
    let isSelected: Bool

    var label: String {
        var parts = ["音轨 \(id)"]
        if !codec.isEmpty { parts.append(codec) }
        if let kbps = bitrateKbps { parts.append("\(kbps) kbps") }
        if !lang.isEmpty { parts.append(lang) }
        return parts.joined(separator: " · ")
    }
}

/// Clean-room libmpv wrapper. No IINA code is used; only the public
/// libmpv C API is called.
final class MPVPlayer {
    weak var delegate: MPVPlayerDelegate?

    private let videoView: VideoView
    private var handle: OpaquePointer?
    /// Render context for the OpenGL backend (created once, after
    /// mpv_initialize; must be freed before the mpv core is destroyed).
    private var renderContext: OpaquePointer?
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

    init(videoView: VideoView, initialVolume: Double = 100, initialSpeed: Double = 1, initialSubtitleDelay: Double = 0) {
        self.videoView = videoView
        self._volume = min(100, max(0, initialVolume))
        self._speed = min(4, max(0.25, initialSpeed))
        createHandle(initialSubtitleDelay: initialSubtitleDelay)
    }

    deinit {
        shutdown()
    }

    /// Cleanly stop the event loop and destroy the libmpv handle.
    /// Safe to call from the main thread (e.g. windowWillClose).
    func shutdown() {
        stateLock.lock()
        if isShutDown {
            stateLock.unlock()
            return
        }
        isShutDown = true
        eventThreadRunning = false
        let currentHandle = handle
        let currentRenderContext = renderContext
        handle = nil
        renderContext = nil
        stateLock.unlock()

        if let currentHandle {
            mpv_wakeup(currentHandle)
        }
        _ = eventGroup.wait(timeout: .now() + 2.0)

        // Free the render context on the MAIN thread with the GL context
        // current (the render API requires a current CGL context for
        // every mpv_render_* call). Freeing it also stops the update
        // callbacks, so no frame can be requested after this point.
        if let rc = currentRenderContext {
            mpv_render_context_set_update_callback(rc, nil, nil)
            _ = videoView.currentGLContext()
            mpv_render_context_free(rc)
        }

        // Destroy the mpv core on a BACKGROUND queue, never with a
        // synchronous call from the main thread: mpv_terminate_destroy
        // tears down the video output, and (in the vo=gpu days) that
        // ran MacCommon.uninit on mpv's vo thread, which dispatch_sync's
        // to the MAIN queue. A synchronous destroy from the main thread
        // deadlocked — main waited for the vo thread while the vo thread
        // waited for main — and the app hung on every window close
        // (1.0.18 hang report: 32 s unresponsive, force-quit).
        // The async destroy keeps main free, so any main-queue work
        // mpv needs during teardown can run. The process may exit
        // before the destroy finishes; that is fine.
        if let h = currentHandle {
            commandQueue.async {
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

        // Video output / rendering: vo=libmpv, i.e. the Render API —
        // see the header comment. There is no `wid` option anymore:
        // mpv 0.42 ignores it on macOS and opens its own window.
        // hwdec=videotoolbox,videotoolbox-copy lets mpv fall back during
        // decoder creation for the current file instead of waiting for the
        // next.
        setOption("vo", "libmpv")
        setOption("hwdec", "videotoolbox,videotoolbox-copy")
        setOption("hwdec-codecs", "all")

        // Audio, sync, lean cache, subtitles.
        setOption("ao", "coreaudio")
        setOption("audio-channels", "auto-safe")
        // Explicit audio defaults (v1.1.4): MOV files were reported
        // silent while other formats played sound. Nothing in the app
        // sets mute or aid, but an explicit `mute=no` + `aid=auto`
        // rules out a stale muted / track-less state, and the
        // FILE_LOADED diagnostics below now log the audio side so a
        // silent file can be diagnosed from one log line.
        setOption("mute", "no")
        setOption("aid", "auto")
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
        createRenderContext()
        startEventLoop()
    }

    // MARK: - Render API (OpenGL)

    /// Create the render context that makes mpv draw into our own
    /// video view instead of opening its own window. Must run after
    /// mpv_initialize and BEFORE any file is loaded: without a render
    /// context, video init "will revert to a VO that creates its own
    /// window" (render.h). Runs on the main thread (createHandle is
    /// called from ensurePlayer on main), which is also where every
    /// later render happens.
    private func createRenderContext() {
        guard let handle else { return }
        // currentGLContext() creates the view's NSOpenGLContext on
        // first use and makes it current; nil means no GL at all.
        guard videoView.currentGLContext() != nil else {
            let msg = "播放引擎初始化失败：无法创建 OpenGL 上下文"
            NSLog("MacPlayer: no NSOpenGLContext for video view")
            initError = msg
            notifyError(msg)
            return
        }
        // Every mpv_render_* call needs a CGL context current on the
        // calling thread, and it must be the same context every time.
        var renderCtx: OpaquePointer?
        let result: Int32 = "opengl".withCString { apiTypePtr in
            var glParams = mpv_opengl_init_params(
                get_proc_address: mpvGLGetProcAddress,
                get_proc_address_ctx: nil
            )
            // The param structs only hold pointers to glParams / the
            // API-type string, so those must stay alive for the whole
            // create call: build the array inside the withUnsafe scope.
            return withUnsafeMutablePointer(to: &glParams) { glParamsPtr in
                var params: [mpv_render_param] = [
                    mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: apiTypePtr)),
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: glParamsPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                ]
                return params.withUnsafeMutableBufferPointer { buf in
                    mpv_render_context_create(&renderCtx, handle, buf.baseAddress)
                }
            }
        }
        if result < 0 {
            let msg = "播放引擎初始化失败：\(errorString(result))"
            NSLog("MacPlayer: mpv_render_context_create failed: \(errorString(result))")
            initError = msg
            notifyError(msg)
            return
        }
        guard let renderCtx else {
            NSLog("MacPlayer: mpv_render_context_create returned no context")
            return
        }
        renderContext = renderCtx
        mpv_render_context_set_update_callback(
            renderCtx, mpvRenderUpdateCallback,
            Unmanaged.passUnretained(self).toOpaque())
        NSLog("MacPlayer: render context created (OpenGL)")
    }

    /// Called on the main thread when mpv has a new frame (via the
    /// update callback). Renders directly instead of going through
    /// setNeedsDisplay, so the frame shows with no AppKit coalescing
    /// delay. Also called from VideoView.draw(_:) for AppKit-driven
    /// redraws (resize, expose).
    func renderFrame() {
        guard !isShutDown, let renderCtx = renderContext else { return }
        guard videoView.currentGLContext() != nil else { return }
        let size = videoView.convertToBacking(videoView.bounds).size
        var fbo = mpv_opengl_fbo(
            fbo: 0,
            w: Int32(size.width), h: Int32(size.height),
            internal_format: 0)
        var flip: Int32 = 1
        // The param structs only hold pointers to fbo / flip, so those
        // must stay alive for the whole render call: build the array
        // inside the withUnsafe scopes.
        _ = withUnsafeMutablePointer(to: &fbo) { fboPtr in
            withUnsafeMutablePointer(to: &flip) { flipPtr in
                var params: [mpv_render_param] = [
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: fboPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: flipPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                ]
                return params.withUnsafeMutableBufferPointer { buf in
                    mpv_render_context_render(renderCtx, buf.baseAddress)
                }
            }
        }
        videoView.flushGL()
    }

    /// Update-callback entry point (already on the main queue).
    fileprivate func requestRender() {
        renderFrame()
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

    /// Audio tracks of the loaded file (for the Audio menu).
    func audioTracks() -> [AudioTrackInfo] {
        guard let countStr = getStringProperty("track-list/count"),
              let count = Int(countStr), count > 0 else { return [] }
        var tracks: [AudioTrackInfo] = []
        for i in 0..<count {
            guard getStringProperty("track-list/\(i)/type") == "audio" else { continue }
            guard let idStr = getStringProperty("track-list/\(i)/id"),
                  let id = Int(idStr) else { continue }
            let codec = getStringProperty("track-list/\(i)/codec") ?? ""
            // demux-bitrate is bits per second (mpv 0.42
            // player/command.c); it is unavailable when <= 0.
            let bitrate = Int(getStringProperty("track-list/\(i)/demux-bitrate") ?? "")
            let lang = getStringProperty("track-list/\(i)/lang") ?? ""
            let selected = getStringProperty("track-list/\(i)/selected") == "yes"
            tracks.append(AudioTrackInfo(
                id: id, codec: codec,
                bitrateKbps: bitrate.map { $0 / 1000 },
                lang: lang, isSelected: selected))
        }
        return tracks
    }

    /// Switch to an audio track by id (mpv `aid`).
    func setAudioTrack(id: Int) {
        setPropertyAsync("aid", String(id))
    }

    /// Turn audio off (mpv `aid=no`).
    func disableAudioTrack() {
        setPropertyAsync("aid", "no")
    }

    /// Auto-select the audio track that actually carries sound.
    ///
    /// Root cause of the silent MOV reports (v1.1.4 log,
    /// Maclip_2026-12-05_18-51-52_702.mov): a screen recording with
    /// TWO audio tracks — aid=1 AAC 2 kbps (near-silent, probably an
    /// empty mic track) and aid=2 AAC 107 kbps (the real audio).
    /// mpv's `aid=auto` picks the first track when both are marked
    /// default, so it played the silent one while the output, volume
    /// and mute state were all fine. The fix: when the selected track
    /// is near-silent (< 10 kbps) and another track clearly carries
    /// the audio (>= 32 kbps and >= 5x the selected one), switch to
    /// it. When both tracks are real (e.g. commentary vs main) the
    /// bitrates are comparable and mpv's choice is left alone.
    private func selectBestAudioTrack() {
        let tracks = audioTracks()
        guard tracks.count > 1 else { return }
        guard let current = tracks.first(where: { $0.isSelected }),
              let currentKbps = current.bitrateKbps, currentKbps > 0,
              let best = tracks.max(by: { ($0.bitrateKbps ?? 0) < ($1.bitrateKbps ?? 0) }),
              let bestKbps = best.bitrateKbps,
              best.id != current.id,
              currentKbps < 10, bestKbps >= 32, bestKbps >= currentKbps * 5 else { return }
        NSLog("MacPlayer: audio track \(current.id) is near-silent (\(currentKbps) kbps); switching to track \(best.id) (\(bestKbps) kbps)")
        setPropertyAsync("aid", String(best.id))
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.player(self, didSwitchAudioTrackTo: best.id, bitrateKbps: bestKbps)
        }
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
                    self.selectBestAudioTrack()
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
    /// The audio line (v1.1.4) is the counterpart for silent files:
    /// it shows whether mpv found an audio track at all (audio-codec),
    /// its layout (channels/samplerate), whether an audio output
    /// opened (ao-configured), which track is selected (aid), and the
    /// volume/mute state — so a MOV with no sound can be told apart
    /// from a muted player or a file with no audio track.
    private func logFileLoadedDiagnostics() {
        let codec = getStringProperty("video-codec") ?? "-"
        let width = getStringProperty("width") ?? "-"
        let height = getStringProperty("height") ?? "-"
        let voConfigured = getStringProperty("vo-configured") ?? "-"
        let hwdec = getStringProperty("hwdec-current") ?? ""
        let audioCodec = getStringProperty("audio-codec") ?? "-"
        let audioChannels = getStringProperty("audio-params/channel-count") ?? "-"
        let audioRate = getStringProperty("audio-params/samplerate") ?? "-"
        let aoConfigured = getStringProperty("ao-configured") ?? "-"
        let aid = getStringProperty("aid") ?? "-"
        let volume = getStringProperty("volume") ?? "-"
        let mute = getStringProperty("mute") ?? "-"
        NSLog("MacPlayer: file loaded: video-codec=\(codec) size=\(width)x\(height) vo-configured=\(voConfigured) hwdec-current=\(hwdec.isEmpty ? "-" : hwdec)")
        NSLog("MacPlayer: file loaded: audio-codec=\(audioCodec) channels=\(audioChannels) samplerate=\(audioRate) ao-configured=\(aoConfigured) aid=\(aid) volume=\(volume) mute=\(mute)")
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
