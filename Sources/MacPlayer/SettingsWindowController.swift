import AppKit
import Foundation

/// Settings window: default player (one-click), subtitle API keys
/// (Keychain), preferred languages, and subtitle behaviour.
final class SettingsWindowController: NSWindowController {
    private let openSubtitlesField = NSSecureTextField()
    private let assrtField = NSSecureTextField()
    private let subdlField = NSSecureTextField()
    private let languagesField = NSTextField()
    private let autoSearchCheckbox = NSButton(checkboxWithTitle: "打开视频时自动在线搜索字幕（无本地字幕时）", target: nil, action: nil)
    private let loadFirstCheckbox = NSButton(checkboxWithTitle: "找到唯一精确匹配（hash）时自动加载", target: nil, action: nil)
    private let defaultPlayerStatusLabel = NSTextField(labelWithString: "")

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 560, height: 540),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "MacPlayer 设置"
        window.center()
        super.init(window: window)
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    private func labeledRow(label: String, field: NSTextField, hint: String) -> NSStackView {
        let title = NSTextField(labelWithString: label)
        title.font = .boldSystemFont(ofSize: 12)
        let help = NSTextField(labelWithString: hint)
        help.textColor = .secondaryLabelColor
        help.font = .systemFont(ofSize: 11)
        let stack = NSStackView(views: [title, field, help])
        stack.orientation = .vertical
        stack.spacing = 4
        return stack
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        openSubtitlesField.stringValue = SubtitleSettings.openSubtitlesApiKey ?? ""
        assrtField.stringValue = SubtitleSettings.assrtToken ?? ""
        subdlField.stringValue = SubtitleSettings.subdlApiKey ?? ""
        languagesField.stringValue = SubtitleSettings.preferredLanguages.joined(separator: ", ")
        autoSearchCheckbox.state = SubtitleSettings.autoSearchOnline ? .on : .off
        loadFirstCheckbox.state = SubtitleSettings.loadFirstFound ? .on : .off

        let saveButton = NSButton(title: "保存", target: self, action: #selector(save(_:)))
        saveButton.bezelStyle = .rounded
        let note = NSTextField(labelWithString: "字幕源顺序：本地同名 → OpenSubtitles.com → Assrt（含中文时启用）→ SubDL。\nZimuku / SubHD 没有公开接口，不在默认源里；射手网、Subscene 已停运，不列入。\n密钥只存在本机钥匙串，不会写入仓库或上传。")
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: 11)

        // Default player (v1.1.4): one click sets MacPlayer as the
        // default handler for every supported video/audio format, so
        // double-clicking a file in Finder opens it here and Finder
        // shows the MacPlayer icon on those files.
        let defaultTitle = NSTextField(labelWithString: "默认播放器")
        defaultTitle.font = .boldSystemFont(ofSize: 12)
        defaultPlayerStatusLabel.stringValue = DefaultPlayer.statusText()
        defaultPlayerStatusLabel.textColor = .secondaryLabelColor
        defaultPlayerStatusLabel.font = .systemFont(ofSize: 11)
        let setDefaultButton = NSButton(title: "设为默认播放器", target: self, action: #selector(setAsDefaultPlayer(_:)))
        setDefaultButton.bezelStyle = .rounded
        let defaultHint = NSTextField(labelWithString: "一键把 mp4、mov、mkv 等格式的默认打开方式设为 MacPlayer；\n设置后访达里这些文件会显示 MacPlayer 图标。图标刷新可能需要几秒，必要时重新打开访达窗口。")
        defaultHint.textColor = .secondaryLabelColor
        defaultHint.font = .systemFont(ofSize: 11)
        let defaultSection = NSStackView(views: [defaultTitle, defaultPlayerStatusLabel, setDefaultButton, defaultHint])
        defaultSection.orientation = .vertical
        defaultSection.spacing = 4
        defaultSection.alignment = .leading

        let stack = NSStackView(views: [
            defaultSection,
            labeledRow(label: "OpenSubtitles.com API Key", field: openSubtitlesField, hint: "在 opensubtitles.com 注册为 API 消费者后获取"),
            labeledRow(label: "Assrt（伪射手网）Token", field: assrtField, hint: "在 assrt.net 注册后，在用户中心获取 32 位 token"),
            labeledRow(label: "SubDL API Key", field: subdlField, hint: "在 subdl.com 账号面板获取免费 key"),
            labeledRow(label: "首选字幕语言", field: languagesField, hint: "按优先级逗号分隔，例如：zh-Hans, zh-Hant, en"),
            autoSearchCheckbox, loadFirstCheckbox, note, saveButton,
        ])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
    }

    @objc private func setAsDefaultPlayer(_ sender: Any?) {
        let failed = DefaultPlayer.setAsDefault()
        defaultPlayerStatusLabel.stringValue = DefaultPlayer.statusText()
        guard !failed.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "部分格式设置失败"
        alert.informativeText = "以下格式未能设为默认：\(failed.joined(separator: "、"))。\n也可以在访达里右键一个该格式的文件 → 显示简介 → 打开方式 → 选择 MacPlayer → 全部更改。"
        alert.runModal()
    }

    @objc private func save(_ sender: Any?) {
        var failedKeys: [String] = []
        if !SubtitleSettings.saveOpenSubtitlesApiKey(openSubtitlesField.stringValue) {
            failedKeys.append("OpenSubtitles.com API Key")
        }
        if !SubtitleSettings.saveAssrtToken(assrtField.stringValue) {
            failedKeys.append("Assrt Token")
        }
        if !SubtitleSettings.saveSubdlApiKey(subdlField.stringValue) {
            failedKeys.append("SubDL API Key")
        }

        let langs = languagesField.stringValue
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        SubtitleSettings.preferredLanguages = langs.isEmpty ? ["zh-Hans", "en"] : langs
        SubtitleSettings.autoSearchOnline = autoSearchCheckbox.state == .on
        SubtitleSettings.loadFirstFound = loadFirstCheckbox.state == .on

        if !failedKeys.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "部分密钥写入钥匙串失败"
            alert.informativeText = "以下项目未能保存到系统钥匙串：\(failedKeys.joined(separator: "、"))。\n请检查钥匙串权限后重试。"
            alert.runModal()
            return
        }
        window?.close()
    }
}

// MARK: - Online subtitle search window

final class SubtitleSearchController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let videoURL: URL
    private weak var player: MPVPlayer?
    private let table = NSTableView()
    private let statusLabel = NSTextField(labelWithString: "点击“搜索”开始")
    private var results: [SubtitleItem] = []

    init(videoURL: URL, player: MPVPlayer?) {
        self.videoURL = videoURL
        self.player = player
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 640, height: 400),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "在线搜索字幕 — \(videoURL.lastPathComponent)"
        super.init(window: window)
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.center()
        if results.isEmpty {
            search(nil)
        }
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let searchButton = NSButton(title: "搜索", target: self, action: #selector(search(_:)))
        let loadButton = NSButton(title: "下载并加载所选", target: self, action: #selector(loadSelected(_:)))
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        let nameColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameColumn.title = "字幕"
        nameColumn.width = 380
        let providerColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("provider"))
        providerColumn.title = "来源"
        providerColumn.width = 140
        let langColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("language"))
        langColumn.title = "语言"
        langColumn.width = 80
        table.addTableColumn(nameColumn)
        table.addTableColumn(providerColumn)
        table.addTableColumn(langColumn)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(loadSelected(_:))

        let buttons = NSStackView(views: [searchButton, loadButton, statusLabel])
        buttons.orientation = .horizontal
        buttons.spacing = 12
        let stack = NSStackView(views: [scroll, buttons])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
    }

    @objc private func search(_ sender: Any?) {
        statusLabel.stringValue = "搜索中（5 秒超时，失败自动降级）…"
        Task { [weak self] in
            guard let self else { return }
            let found = await SubtitleDownloader.shared.searchAll(for: self.videoURL)
            await MainActor.run {
                self.results = found
                self.table.reloadData()
                self.statusLabel.stringValue = found.isEmpty
                    ? "没有找到字幕：请检查各源的 key 是否已在设置里填写，或换一个片名再试"
                    : "找到 \(found.count) 个，按匹配度排序"
            }
        }
    }

    @objc private func loadSelected(_ sender: Any?) {
        let row = table.selectedRow
        guard results.indices.contains(row) else { return }
        let item = results[row]
        statusLabel.stringValue = "下载中…"
        Task { [weak self] in
            guard let self else { return }
            do {
                guard let saved = try await SubtitleDownloader.shared.downloadAndSave(item, for: self.videoURL) else {
                    await MainActor.run { self.statusLabel.stringValue = "下载失败：该源未返回可用文件" }
                    return
                }
                await MainActor.run {
                    if self.player?.currentURL == self.videoURL {
                        self.player?.addSubtitle(url: saved)
                        self.statusLabel.stringValue = "已加载：\(saved.lastPathComponent)"
                    } else {
                        self.statusLabel.stringValue = "已保存到磁盘：\(saved.lastPathComponent)"
                    }
                }
            } catch {
                await MainActor.run { self.statusLabel.stringValue = "下载失败：\(error.localizedDescription)" }
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = results[row]
        switch tableColumn?.identifier.rawValue {
        case "provider": return NSTextField(labelWithString: item.providerName)
        case "language": return NSTextField(labelWithString: item.language)
        default: return NSTextField(labelWithString: item.name)
        }
    }
}
