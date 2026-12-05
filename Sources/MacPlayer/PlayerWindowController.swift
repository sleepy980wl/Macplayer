import AppKit
import Foundation
import OpenGL

// MARK: - Persisted playback preferences

private enum PlaybackPreferences {
    private static let volumeKey = "playbackVolume"
    private static let speedKey = "playbackSpeed"
    private static let subtitleDelayKey = "playbackSubtitleDelay"

    static var volume: Double {
        get {
            guard UserDefaults.standard.object(forKey: volumeKey) != nil else { return 100 }
            return min(100, max(0, UserDefaults.standard.double(forKey: volumeKey)))
        }
        set { UserDefaults.standard.set(min(100, max(0, newValue)), forKey: volumeKey) }
    }

    static var speed: Double {
        get {
            guard UserDefaults.standard.object(forKey: speedKey) != nil else { return 1.0 }
            return min(4.0, max(0.25, UserDefaults.standard.double(forKey: speedKey)))
        }
        set { UserDefaults.standard.set(min(4.0, max(0.25, newValue)), forKey: speedKey) }
    }

    static var subtitleDelay: Double {
        get { UserDefaults.standard.double(forKey: subtitleDelayKey) }
        set { UserDefaults.standard.set(newValue, forKey: subtitleDelayKey) }
    }
}

// MARK: - Video view (plain NSView + explicit NSOpenGLContext)
//
// The video is rendered by mpv's Render API (OpenGL backend) into
// this view's framebuffer — see MPVPlayer.renderFrame(). The GL
// context is an NSOpenGLContext created here on first use and
// attached with setView(_:); the render API only needs a CGL
// context current on the rendering thread, it does not care who
// owns it.
//
// This used to be an NSOpenGLView (v1.1.1). That crashed at launch
// on Carol's Mac (MacBookAir10,1, macOS 13.7.8, crash report
// 2026-11-29 00:32 +0800): EXC_BREAKPOINT in
// VideoView.init(frame:pixelFormat:) — NSOpenGLView's failable
// designated initializer failing inside the non-failable
// init(frame:) path, before any window, player or mpv code ran.
// So the view is a plain NSView now and the context is created
// explicitly; every failure here degrades to a black view with a
// log line, never a launch crash.
//
// Do NOT set wantsLayer on this view or on the window's content
// view: an OpenGL context attached to a layer-backed view renders
// black.

final class VideoView: NSView {
    var onDropURLs: (([URL]) -> Void)?
    /// Called from draw(_:) so AppKit-driven redraws (resize, expose)
    /// re-render the current frame. Set by ensurePlayer().
    var onDraw: (() -> Void)?

    private var glContext: NSOpenGLContext?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    /// Create the view's OpenGL context on first use and make it
    /// current. Called only after the view is in a window (rendering
    /// starts in showWindow), so setView(_:) binds a live drawable.
    /// Returns nil when no context could be created — callers must
    /// treat nil as "show black", never as a crash. (The PFA
    /// constants are imported as Int, hence the explicit
    /// NSOpenGLPixelFormatAttribute conversions.)
    func currentGLContext() -> NSOpenGLContext? {
        if glContext == nil {
            glContext = Self.makeGLContext(for: self)
        }
        guard let ctx = glContext else { return nil }
        ctx.update()
        ctx.makeCurrentContext()
        return ctx
    }

    func flushGL() {
        glContext?.flushBuffer()
    }

    private static func makeGLContext(for view: NSView) -> NSOpenGLContext? {
        let attrs: [NSOpenGLPixelFormatAttribute] = [
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAAccelerated),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAColorSize), NSOpenGLPixelFormatAttribute(24),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFADoubleBuffer),
            NSOpenGLPixelFormatAttribute(0),
        ]
        // Lenient fallback: drop the accelerated requirement.
        let format = NSOpenGLPixelFormat(attributes: attrs)
            ?? NSOpenGLPixelFormat(attributes: [
                NSOpenGLPixelFormatAttribute(NSOpenGLPFAColorSize), NSOpenGLPixelFormatAttribute(24),
                NSOpenGLPixelFormatAttribute(NSOpenGLPFADoubleBuffer),
                NSOpenGLPixelFormatAttribute(0),
            ])
        guard let format else {
            NSLog("MacPlayer: no OpenGL pixel format")
            return nil
        }
        guard let ctx = NSOpenGLContext(format: format, share: nil) else {
            NSLog("MacPlayer: could not create NSOpenGLContext")
            return nil
        }
        // ObjC's setView: is imported as the `view` property setter.
        ctx.view = view
        return ctx
    }

    override func draw(_ dirtyRect: NSRect) {
        if let onDraw {
            onDraw()
        } else {
            // No player yet (window shown before ensurePlayer ran).
            NSColor.black.setFill()
            dirtyRect.fill()
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] else { return false }
        onDropURLs?(urls)
        return true
    }
}

// MARK: - Main window

final class PlayerWindowController: NSWindowController, NSWindowDelegate, MPVPlayerDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSplitViewDelegate {
    private static let playlistCellID = NSUserInterfaceItemIdentifier("PlaylistCell")
    private static let speedValues: [Double] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    private let videoView = VideoView(frame: .zero)
    private let playlistTable = NSTableView()
    private let playlistScrollView = NSScrollView()
    private var splitView: NSSplitView?
    private var playlistVisible = true
    private var playlistWidth: CGFloat = 220
    private let playlistButton = NSButton(title: "隐藏列表", target: nil, action: nil)
    private let playPauseButton = NSButton(title: "▶", target: nil, action: nil)
    private let prevButton = NSButton(title: "⏮", target: nil, action: nil)
    private let nextButton = NSButton(title: "⏭", target: nil, action: nil)
    private let seekSlider = NSSlider(value: 0, minValue: 0, maxValue: 1000, target: nil, action: nil)
    private let timeLabel = NSTextField(labelWithString: "00:00 / 00:00")
    private let volumeButton = NSButton(title: "🔊", target: nil, action: nil)
    private let volumeSlider = NSSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let volumePercentLabel = NSTextField(labelWithString: "100%")
    private var volumePopover: NSPopover?
    private let speedPopup = NSPopUpButton()
    private let audioButton = NSButton(title: "音频", target: nil, action: nil)
    private let subtitleButton = NSButton(title: "字幕", target: nil, action: nil)
    private let screenshotButton = NSButton(title: "截图", target: nil, action: nil)
    private let fullscreenButton = NSButton(title: "全屏", target: nil, action: nil)
    private let openButton = NSButton(title: "打开", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "就绪")
    private let hwdecLabel = NSTextField(labelWithString: "硬解：待检测")
    private let subtitleDelayLabel = NSTextField(labelWithString: "字幕延迟 0.0s")

    private var player: MPVPlayer?
    private var currentIndex: Int?
    private var isSeeking = false
    private var seekHoldUntil: Date = .distantPast
    private var subtitleDelay: Double = PlaybackPreferences.subtitleDelay
    private var settingsController: SettingsWindowController?
    private var subtitleSearchController: SubtitleSearchController?
    private var autoSubtitleTask: Task<Void, Never>?
    private var openGeneration: UInt64 = 0
    private var isClosed = false
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private var pendingSingleClick: DispatchWorkItem?

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 960, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "MacPlayer"
        window.minSize = NSSize(width: 960, height: 600)
        window.backgroundColor = NSColor(white: 0.08, alpha: 1)
        window.center()
        window.setFrameAutosaveName("MacPlayerMainWindow")
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        shutdown()
    }

    func shutdown() {
        isClosed = true
        openGeneration &+= 1
        autoSubtitleTask?.cancel()
        autoSubtitleTask = nil
        pendingSingleClick?.cancel()
        pendingSingleClick = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        player?.shutdown()
        player = nil
    }

    func windowWillClose(_ notification: Notification) {
        shutdown()
    }

    override func showWindow(_ sender: Any?) {
        // Reopening after a close must clear the closed flag set by
        // shutdown()/windowWillClose, otherwise open() stays blocked.
        isClosed = false
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
        NSLog("MacPlayer: window ordered front")
        ensurePlayer()
        installKeyMonitor()
        installMouseMonitor()
    }

    // MARK: - UI

    private func buildUI() {
        guard let window, let content = window.contentView else { return }
        // Do NOT set wantsLayer on the content view: the video view
        // renders through an NSOpenGLContext attached to it, and an
        // OpenGL-backed view inside a layer-backed hierarchy renders
        // black (see VideoView above).

        // Playlist sidebar (left).
        let scroll = playlistScrollView
        scroll.hasVerticalScroller = true
        scroll.documentView = playlistTable
        playlistTable.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("title")))
        playlistTable.headerView = nil
        playlistTable.dataSource = self
        playlistTable.delegate = self
        playlistTable.target = self
        playlistTable.doubleAction = #selector(playlistDoubleClicked(_:))
        playlistTable.backgroundColor = NSColor(white: 0.12, alpha: 1)
        playlistTable.registerForDraggedTypes([.fileURL])

        videoView.onDropURLs = { [weak self] urls in self?.open(urls: urls) }

        // Controls.
        playlistButton.target = self; playlistButton.action = #selector(togglePlaylist(_:))
        playPauseButton.target = self; playPauseButton.action = #selector(togglePlayPause(_:))
        prevButton.target = self; prevButton.action = #selector(playPrevious(_:))
        nextButton.target = self; nextButton.action = #selector(playNext(_:))
        seekSlider.isContinuous = true
        seekSlider.target = self; seekSlider.action = #selector(seekSliderChanged(_:))
        volumeButton.target = self; volumeButton.action = #selector(toggleVolumePopover(_:))
        volumeSlider.isVertical = true
        volumeSlider.isContinuous = true
        volumeSlider.doubleValue = PlaybackPreferences.volume
        volumeSlider.target = self; volumeSlider.action = #selector(volumeChanged(_:))
        volumePercentLabel.alignment = .center
        volumePercentLabel.font = .systemFont(ofSize: 11)
        volumePercentLabel.textColor = .lightGray
        updateVolumeButton()
        speedPopup.addItems(withTitles: ["0.25x", "0.5x", "0.75x", "1x", "1.25x", "1.5x", "1.75x", "2x"])
        let savedSpeed = PlaybackPreferences.speed
        let speedIndex = Self.speedValues.firstIndex(where: { abs($0 - savedSpeed) < 0.01 }) ?? 3
        speedPopup.selectItem(at: speedIndex)
        speedPopup.target = self; speedPopup.action = #selector(speedChanged(_:))
        audioButton.target = self; audioButton.action = #selector(showAudioMenu(_:))
        subtitleButton.target = self; subtitleButton.action = #selector(searchSubtitlesOnline(_:))
        screenshotButton.target = self; screenshotButton.action = #selector(takeScreenshot(_:))
        fullscreenButton.target = self; fullscreenButton.action = #selector(toggleFullscreen(_:))
        openButton.target = self; openButton.action = #selector(openFile(_:))

        subtitleDelayLabel.stringValue = subtitleDelay == 0
            ? "字幕延迟 0.0s"
            : String(format: "字幕延迟 %+.1fs", subtitleDelay)

        for label in [timeLabel, statusLabel, hwdecLabel, subtitleDelayLabel] {
            label.textColor = .lightGray
            label.font = .systemFont(ofSize: 12)
        }
        timeLabel.alignment = .right
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Full-width progress bar on its own row, so it is always visible
        // and easy to drag (it used to share the crowded controls row).
        let seekRow = NSStackView(views: [seekSlider, timeLabel])
        seekRow.orientation = .horizontal
        seekRow.spacing = 8
        seekSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let controls = NSStackView(views: [playlistButton, playPauseButton, prevButton, nextButton, volumeButton, speedPopup, audioButton, subtitleButton, screenshotButton, fullscreenButton, openButton])
        controls.orientation = .horizontal
        controls.spacing = 8
        controls.alignment = .centerY

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let statusRow = NSStackView(views: [statusLabel, spacer, hwdecLabel, subtitleDelayLabel])
        statusRow.orientation = .horizontal
        statusRow.spacing = 16

        let rightColumn = NSStackView(views: [videoView, seekRow, controls, statusRow])
        rightColumn.orientation = .vertical
        rightColumn.spacing = 8
        rightColumn.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)

        let split = NSSplitView()
        split.isVertical = true
        split.delegate = self
        splitView = split
        split.addArrangedSubview(scroll)
        split.addArrangedSubview(rightColumn)
        split.setPosition(220, ofDividerAt: 0)
        split.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.topAnchor.constraint(equalTo: content.topAnchor),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        videoView.heightAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, window.isKeyWindow else { return event }
            if window.firstResponder is NSTextView || window.firstResponder is NSTextField { return event }
            if event.modifierFlags.contains(.command) { return event }

            switch event.keyCode {
            case 49: // Space
                self.togglePlayPause(nil); return nil
            case 51, 117: // Backspace / Forward Delete on playlist
                if window.firstResponder === self.playlistTable {
                    self.removeSelectedPlaylistItems()
                    return nil
                }
            case 123: // Left arrow
                self.player?.seekBy(seconds: -5); return nil
            case 124: // Right arrow
                self.player?.seekBy(seconds: 5); return nil
            case 126: // Up arrow
                let nextVol = min(100, (self.player?.volume ?? PlaybackPreferences.volume) + 5)
                self.player?.setVolume(nextVol)
                PlaybackPreferences.volume = nextVol
                self.volumeSlider.doubleValue = nextVol
                self.updateVolumeButton()
                return nil
            case 125: // Down arrow
                let nextVol = max(0, (self.player?.volume ?? PlaybackPreferences.volume) - 5)
                self.player?.setVolume(nextVol)
                PlaybackPreferences.volume = nextVol
                self.volumeSlider.doubleValue = nextVol
                self.updateVolumeButton()
                return nil
            default:
                break
            }
            if let chars = event.charactersIgnoringModifiers {
                switch chars {
                case "f", "F": self.toggleFullscreen(nil); return nil
                case "s", "S": self.takeScreenshot(nil); return nil
                case "n", "N": self.playNext(nil); return nil
                case "p", "P": self.playPrevious(nil); return nil
                case "z": self.decreaseSubtitleDelay(nil); return nil
                case "Z": self.resetSubtitleDelay(nil); return nil
                case "x", "X": self.increaseSubtitleDelay(nil); return nil
                default: break
                }
            }
            return event
        }
    }

    // Clicks on the picture: single click toggles play/pause, double click
    // toggles fullscreen. A local event monitor is used instead of
    // overriding mouseDown in VideoView, because libmpv's own rendering
    // subview sits on top of VideoView and would swallow the clicks.
    // Only clicks landing inside the video area are handled; clicks on
    // buttons, sliders or the playlist pass through untouched.
    private func installMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, let window = self.window, window.isKeyWindow else { return event }
            guard event.clickCount == 1 || event.clickCount == 2 else { return event }
            let videoRect = self.videoView.convert(self.videoView.bounds, to: nil)
            guard videoRect.contains(event.locationInWindow) else { return event }
            if event.clickCount == 2 {
                self.pendingSingleClick?.cancel()
                self.pendingSingleClick = nil
                self.toggleFullscreen(nil)
            } else {
                // Wait one double-click interval: if a second click arrives
                // it cancels this and becomes a fullscreen toggle instead.
                let work = DispatchWorkItem { [weak self] in
                    self?.togglePlayPause(nil)
                    self?.pendingSingleClick = nil
                }
                self.pendingSingleClick = work
                DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
            }
            return event
        }
    }

    private func removeSelectedPlaylistItems() {
        let selected = playlistTable.selectedRowIndexes
        guard !selected.isEmpty else { return }
        PlaylistStore.shared.remove(itemsAt: selected)
        if let url = player?.currentURL {
            currentIndex = PlaylistStore.shared.index(of: PlaylistItem(url: url))
        } else {
            currentIndex = nil
        }
        playlistTable.reloadData()
    }

    // MARK: - Player

    private func ensurePlayer() {
        guard player == nil else { return }
        // Make sure the video view has its real frame before mpv binds to
        // it: creating the player before first layout can leave mpv with
        // a zero-size view, which some video outputs never recover from.
        window?.layoutIfNeeded()
        let mpv = MPVPlayer(
            videoView: videoView,
            initialVolume: PlaybackPreferences.volume,
            initialSpeed: PlaybackPreferences.speed,
            initialSubtitleDelay: subtitleDelay
        )
        mpv.delegate = self
        player = mpv
        // AppKit-driven redraws (resize, expose) re-render the frame.
        videoView.onDraw = { [weak mpv] in mpv?.renderFrame() }
        if let err = mpv.initError {
            statusLabel.stringValue = err
        }
    }

    func open(urls: [URL]) {
        guard !urls.isEmpty else { return }
        // showWindow resets isClosed (see above), so it must run before
        // any closed-state check; otherwise a reopened window can never
        // open a file again.
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSLog("MacPlayer: opening %d path(s)", urls.count)
        ensurePlayer()
        statusLabel.stringValue = "正在扫描媒体文件…"

        openGeneration &+= 1
        let generation = openGeneration

        // Scan folders asynchronously off the main thread so large directories
        // never freeze the UI; discard stale completions if another open()
        // started or the window closed before scanning finished.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let mediaFiles = MediaTypes.resolveMediaFiles(from: urls)
            DispatchQueue.main.async {
                guard let self, !self.isClosed, self.openGeneration == generation else { return }
                guard !mediaFiles.isEmpty else {
                    self.statusLabel.stringValue = "未找到可播放的媒体文件"
                    return
                }
                let added = PlaylistStore.shared.addResolvedFiles(mediaFiles)
                self.playlistTable.reloadData()
                let first = added.first ?? mediaFiles.first
                if let first { self.play(url: first) }
            }
        }
    }

    private func play(url: URL) {
        ensurePlayer()
        autoSubtitleTask?.cancel()
        autoSubtitleTask = nil
        currentIndex = PlaylistStore.shared.index(of: PlaylistItem(url: url))
        playlistTable.reloadData()
        player?.load(url: url)
        player?.play()
        window?.title = "MacPlayer — \(url.lastPathComponent)"
        statusLabel.stringValue = "正在播放：\(url.lastPathComponent)"
        maybeAutoSearchSubtitles(for: url)
    }

    private func maybeAutoSearchSubtitles(for url: URL) {
        guard SubtitleSettings.autoSearchOnline else { return }
        guard SubtitleDownloader.shared.localSubtitles(for: url).isEmpty else { return }
        autoSubtitleTask = Task { [weak self] in
            guard let self else { return }
            let results = await SubtitleDownloader.shared.searchAll(for: url)
            guard !Task.isCancelled else { return }
            let stillSameVideo = await MainActor.run { self.player?.currentURL == url }
            guard stillSameVideo else { return }

            // Only auto-download when "load first found" is enabled AND there is
            // a single unambiguous exact hash match (matches the Settings label).
            let exactHashMatches = results.filter { $0.hashMatch }
            guard SubtitleSettings.loadFirstFound, exactHashMatches.count == 1, let match = exactHashMatches.first else {
                if !results.isEmpty {
                    await MainActor.run {
                        guard self.player?.currentURL == url else { return }
                        self.statusLabel.stringValue = "找到 \(results.count) 个在线字幕，点击“字幕”查看"
                    }
                }
                return
            }
            if let saved = try? await SubtitleDownloader.shared.downloadAndSave(match, for: url) {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.player?.currentURL == url else { return }
                    self.player?.addSubtitle(url: saved)
                    self.statusLabel.stringValue = "已自动加载精确匹配字幕：\(saved.lastPathComponent)"
                }
            }
        }
    }

    // MARK: - MPVPlayerDelegate

    func player(_ player: MPVPlayer, didUpdateTime time: Double, duration: Double) {
        if let url = player.currentURL, duration > 0 {
            let previousDur = currentIndex.flatMap { PlaylistStore.shared.item(at: $0)?.duration }
            PlaylistStore.shared.updateDuration(duration, for: url)
            if previousDur == nil {
                playlistTable.reloadData()
            }
        }
        guard !isSeeking, Date() >= seekHoldUntil else { return }
        if duration > 0 {
            seekSlider.doubleValue = time / duration * 1000
        }
        timeLabel.stringValue = "\(formatTime(time, includeHours: duration >= 3600)) / \(formatTime(duration, includeHours: duration >= 3600))"
    }

    func player(_ player: MPVPlayer, didChangePaused paused: Bool) {
        playPauseButton.title = paused ? "▶" : "⏸"
    }

    func playerDidFinishFile(_ player: MPVPlayer) {
        playNext(nil)
    }

    func player(_ player: MPVPlayer, didUpdateHardwareDecode hwdec: String) {
        hwdecLabel.stringValue = hwdec == "no" ? "硬解：软解" : "硬解：\(hwdec)"
    }

    func player(_ player: MPVPlayer, didSwitchAudioTrackTo trackID: Int, bitrateKbps: Int) {
        statusLabel.stringValue = "主音轨无声，已自动切换到音轨 \(trackID)（\(bitrateKbps) kbps）"
    }

    func player(_ player: MPVPlayer, didEncounterError message: String) {
        statusLabel.stringValue = message
    }

    private func formatTime(_ seconds: Double, includeHours: Bool) -> String {
        guard seconds.isFinite, seconds >= 0 else { return includeHours ? "0:00:00" : "00:00" }
        let total = Int(seconds)
        if includeHours || total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    // MARK: - Actions

    @objc func togglePlayPause(_ sender: Any?) { ensurePlayer(); player?.togglePlayPause() }

    @objc func playPrevious(_ sender: Any?) {
        guard !PlaylistStore.shared.isEmpty else { return }
        let targetIndex: Int
        if let index = currentIndex, let prev = PlaylistStore.shared.previousIndex(before: index) {
            targetIndex = prev
        } else {
            targetIndex = PlaylistStore.shared.count - 1
        }
        if let item = PlaylistStore.shared.item(at: targetIndex) {
            play(url: item.url)
        }
    }

    @objc func playNext(_ sender: Any?) {
        guard !PlaylistStore.shared.isEmpty else { return }
        let targetIndex: Int
        if let index = currentIndex, let next = PlaylistStore.shared.nextIndex(after: index) {
            targetIndex = next
        } else {
            targetIndex = 0
        }
        if let item = PlaylistStore.shared.item(at: targetIndex) {
            play(url: item.url)
        }
    }

    @objc func seekSliderChanged(_ sender: Any?) {
        guard let player else { return }
        let dur = player.duration
        let targetTime = dur * seekSlider.doubleValue / 1000
        let eventType = NSApp.currentEvent?.type
        if eventType == .leftMouseDown || eventType == .leftMouseDragged {
            isSeeking = true
            timeLabel.stringValue = "\(formatTime(targetTime, includeHours: dur >= 3600)) / \(formatTime(dur, includeHours: dur >= 3600))"
            return
        }
        isSeeking = false
        seekHoldUntil = Date().addingTimeInterval(0.35)
        player.seek(to: targetTime)
        timeLabel.stringValue = "\(formatTime(targetTime, includeHours: dur >= 3600)) / \(formatTime(dur, includeHours: dur >= 3600))"
    }

    @objc func volumeChanged(_ sender: Any?) {
        let vol = volumeSlider.doubleValue
        PlaybackPreferences.volume = vol
        player?.setVolume(vol)
        updateVolumeButton()
    }

    @objc func speedChanged(_ sender: Any?) {
        let idx = speedPopup.indexOfSelectedItem
        guard Self.speedValues.indices.contains(idx) else { return }
        let spd = Self.speedValues[idx]
        PlaybackPreferences.speed = spd
        player?.setSpeed(spd)
    }

    @objc func toggleFullscreen(_ sender: Any?) {
        window?.toggleFullScreen(sender)
    }

    @objc func togglePlaylist(_ sender: Any?) {
        guard let split = splitView else { return }
        playlistVisible.toggle()
        if playlistVisible {
            split.setPosition(playlistWidth, ofDividerAt: 0)
            playlistButton.title = "隐藏列表"
        } else {
            let current = playlistScrollView.frame.width
            if current > 0 { playlistWidth = current }
            split.setPosition(0, ofDividerAt: 0)
            playlistButton.title = "显示列表"
        }
    }

    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        subview === playlistScrollView
    }

    @objc func toggleVolumePopover(_ sender: Any?) {
        if let popover = volumePopover, popover.isShown {
            popover.close()
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        let controller = NSViewController()
        controller.preferredContentSize = NSSize(width: 56, height: 180)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 56, height: 180))
        volumeSlider.translatesAutoresizingMaskIntoConstraints = false
        volumePercentLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(volumeSlider)
        container.addSubview(volumePercentLabel)
        NSLayoutConstraint.activate([
            volumeSlider.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            volumeSlider.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            volumeSlider.widthAnchor.constraint(equalToConstant: 20),
            volumeSlider.heightAnchor.constraint(equalToConstant: 130),
            volumePercentLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            volumePercentLabel.topAnchor.constraint(equalTo: volumeSlider.bottomAnchor, constant: 8),
        ])
        controller.view = container
        popover.contentViewController = controller
        volumePopover = popover
        updateVolumeButton()
        popover.show(relativeTo: volumeButton.bounds, of: volumeButton, preferredEdge: .maxY)
    }

    private func updateVolumeButton() {
        let vol = volumeSlider.doubleValue
        volumeButton.title = vol <= 0 ? "🔇" : "🔊"
        volumePercentLabel.stringValue = "\(Int(vol))%"
    }

    @objc func takeScreenshot(_ sender: Any?) {
        statusLabel.stringValue = "正在截图…"
        Screenshot.capture(from: player) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let url):
                self.statusLabel.stringValue = "截图已保存：\(url.lastPathComponent)"
            case .failure(let error):
                self.statusLabel.stringValue = "截图失败：\(error.localizedDescription)"
            }
        }
    }

    @objc func openFile(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedFileTypes = Array(MediaTypes.allExtensions)
        if panel.runModal() == .OK { open(urls: panel.urls) }
    }

    @objc func openFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { open(urls: panel.urls) }
    }

    @objc func clearPlaylist(_ sender: Any?) {
        PlaylistStore.shared.clear()
        currentIndex = nil
        playlistTable.reloadData()
        statusLabel.stringValue = "播放列表已清空"
    }

    @objc func searchSubtitlesOnline(_ sender: Any?) {
        guard let url = player?.currentURL else {
            statusLabel.stringValue = "先打开一个视频再搜索字幕"
            return
        }
        let controller = SubtitleSearchController(videoURL: url, player: player)
        subtitleSearchController = controller
        controller.showWindow(nil)
    }

    /// Audio track menu (v1.1.5): a file can carry several audio
    /// tracks (a Maclip recording has two — a near-silent mic track
    /// and the real one), and mpv's auto-select picks the first. The
    /// menu lists every track with codec/bitrate so the wrong pick
    /// can be corrected by hand; the auto-select in MPVPlayer already
    /// switches away from a near-silent track on load.
    @objc func showAudioMenu(_ sender: Any?) {
        guard let player else {
            statusLabel.stringValue = "先打开一个视频再切换音轨"
            return
        }
        let tracks = player.audioTracks()
        let menu = NSMenu()
        if tracks.isEmpty {
            let item = NSMenuItem(title: "当前文件没有音轨", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            for track in tracks {
                let item = NSMenuItem(title: track.label, action: #selector(selectAudioTrack(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = track.id as NSNumber
                item.state = track.isSelected ? .on : .off
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let off = NSMenuItem(title: "关闭音频", action: #selector(disableAudioTrack(_:)), keyEquivalent: "")
            off.target = self
            menu.addItem(off)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: audioButton.bounds.height), in: audioButton)
    }

    @objc func selectAudioTrack(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? NSNumber else { return }
        player?.setAudioTrack(id: id.intValue)
        statusLabel.stringValue = "已切换到音轨 \(id.intValue)"
    }

    @objc func disableAudioTrack(_ sender: Any?) {
        player?.disableAudioTrack()
        statusLabel.stringValue = "音频已关闭"
    }

    @objc func loadLocalSubtitle(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowedFileTypes = ["srt", "ass", "ssa", "vtt"]
        if panel.runModal() == .OK, let url = panel.urls.first {
            player?.addSubtitle(url: url)
            statusLabel.stringValue = "已加载字幕：\(url.lastPathComponent)"
        }
    }

    @objc func disableSubtitle(_ sender: Any?) {
        player?.disableSubtitle()
        statusLabel.stringValue = "字幕已关闭"
    }

    @objc func decreaseSubtitleDelay(_ sender: Any?) {
        adjustSubtitleDelay(by: -0.1)
    }

    @objc func increaseSubtitleDelay(_ sender: Any?) {
        adjustSubtitleDelay(by: 0.1)
    }

    @objc func resetSubtitleDelay(_ sender: Any?) {
        subtitleDelay = 0
        PlaybackPreferences.subtitleDelay = 0
        player?.setSubtitleDelay(0)
        subtitleDelayLabel.stringValue = "字幕延迟 0.0s"
    }

    private func adjustSubtitleDelay(by delta: Double) {
        subtitleDelay = (subtitleDelay + delta).rounded(toPlaces: 1)
        PlaybackPreferences.subtitleDelay = subtitleDelay
        player?.setSubtitleDelay(subtitleDelay)
        subtitleDelayLabel.stringValue = String(format: "字幕延迟 %+.1fs", subtitleDelay)
    }

    func showSettings() {
        let controller = SettingsWindowController()
        settingsController = controller
        controller.showWindow(nil)
    }

    // MARK: - Playlist table

    func numberOfRows(in tableView: NSTableView) -> Int {
        PlaylistStore.shared.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = PlaylistStore.shared.item(at: row)
        let cell: NSTextField
        if let reused = tableView.makeView(withIdentifier: Self.playlistCellID, owner: self) as? NSTextField {
            cell = reused
        } else {
            cell = NSTextField(labelWithString: "")
            cell.identifier = Self.playlistCellID
            cell.lineBreakMode = .byTruncatingTail
        }
        if let item {
            if let dur = item.duration, dur > 0 {
                cell.stringValue = "\(item.title)  [\(formatTime(dur, includeHours: dur >= 3600))]"
            } else {
                cell.stringValue = item.title
            }
        } else {
            cell.stringValue = ""
        }
        cell.textColor = row == currentIndex ? .systemBlue : .labelColor
        return cell
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil) ? .copy : []
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] else { return false }
        open(urls: urls)
        return true
    }

    @objc func playlistDoubleClicked(_ sender: Any?) {
        let row = playlistTable.clickedRow
        guard let item = PlaylistStore.shared.item(at: row) else { return }
        play(url: item.url)
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { true }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let divisor = pow(10.0, Double(places))
        return (self * divisor).rounded() / divisor
    }
}
