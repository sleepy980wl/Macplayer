import AppKit
import Foundation

/// Application delegate: owns the main window and the menu bar.
/// No document model, no SwiftUI scene, no network work at launch.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: PlayerWindowController?
    private var pendingURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("MacPlayer: applicationDidFinishLaunching")
        let controller = PlayerWindowController()
        self.windowController = controller
        buildMenu()
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSLog("MacPlayer: window shown")
        if !pendingURLs.isEmpty {
            let urls = pendingURLs
            pendingURLs.removeAll()
            controller.open(urls: urls)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        windowController?.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    // Never re-add the plural `openFiles: [String]` form — on macOS 13
    // AppKit can deliver NSURL elements, aborting before our code runs.
    func application(_ sender: NSApplication, open urls: [URL]) {
        guard let controller = windowController else {
            pendingURLs.append(contentsOf: urls)
            return
        }
        controller.open(urls: urls)
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        let url = URL(fileURLWithPath: filename)
        guard let controller = windowController else {
            pendingURLs.append(url)
            return true
        }
        controller.open(urls: [url])
        return true
    }

    // MARK: - Menu

    private func buildMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "关于 MacPlayer", action: #selector(showAbout), keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "设置…", action: #selector(showSettings), keyEquivalent: ","))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "退出 MacPlayer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(NSMenuItem(title: "打开文件…", action: #selector(PlayerWindowController.openFile(_:)), keyEquivalent: "o"))
        fileMenu.addItem(NSMenuItem(title: "打开文件夹…", action: #selector(PlayerWindowController.openFolder(_:)), keyEquivalent: "O"))
        fileMenu.addItem(.separator())
        fileMenu.addItem(NSMenuItem(title: "清空播放列表", action: #selector(PlayerWindowController.clearPlaylist(_:)), keyEquivalent: ""))
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let subtitleMenuItem = NSMenuItem()
        let subtitleMenu = NSMenu(title: "字幕")
        subtitleMenu.addItem(NSMenuItem(title: "在线搜索字幕…", action: #selector(PlayerWindowController.searchSubtitlesOnline(_:)), keyEquivalent: ""))
        subtitleMenu.addItem(NSMenuItem(title: "加载本地字幕…", action: #selector(PlayerWindowController.loadLocalSubtitle(_:)), keyEquivalent: ""))
        subtitleMenu.addItem(NSMenuItem(title: "关闭字幕", action: #selector(PlayerWindowController.disableSubtitle(_:)), keyEquivalent: ""))
        subtitleMenu.addItem(.separator())
        subtitleMenu.addItem(NSMenuItem(title: "字幕延迟 -0.1s (Z)", action: #selector(PlayerWindowController.decreaseSubtitleDelay(_:)), keyEquivalent: ""))
        subtitleMenu.addItem(NSMenuItem(title: "字幕延迟 +0.1s (X)", action: #selector(PlayerWindowController.increaseSubtitleDelay(_:)), keyEquivalent: ""))
        subtitleMenu.addItem(NSMenuItem(title: "重置字幕延迟 (Shift+Z)", action: #selector(PlayerWindowController.resetSubtitleDelay(_:)), keyEquivalent: ""))
        subtitleMenuItem.submenu = subtitleMenu
        mainMenu.addItem(subtitleMenuItem)

        NSApplication.shared.mainMenu = mainMenu
    }

    @objc private func showAbout() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.13"
        let alert = NSAlert()
        alert.messageText = "MacPlayer \(version)"
        alert.informativeText = "基于 LGPL 构建的 libmpv 的开源播放器（Apple Silicon arm64，macOS 13.0+）。\n与 PotPlayer / Kakao 无任何关联。"
        alert.runModal()
    }

    @objc private func showSettings() {
        windowController?.showSettings()
    }
}
