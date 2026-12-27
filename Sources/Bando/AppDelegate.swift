import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let placementStatus = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var visualizer: MenuBarAudioVisualizer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else { return }
        button.toolTip = "Bando 오디오 비주얼라이저"

        let menu = NSMenu()
        menu.delegate = self
        let audioStatus = NSMenuItem(title: "시스템 오디오 연결 중…", action: nil, keyEquivalent: "")
        menu.addItem(audioStatus)
        addItem("오디오 다시 연결", action: #selector(reconnectAudio), to: menu)
        menu.addItem(.separator())
        let placement = NSMenuItem(title: "노치눅 옆 빈 공간 자동 감지", action: #selector(togglePlacement(_:)), keyEquivalent: "")
        placement.target = self
        placement.tag = 101
        menu.addItem(placement)
        menu.addItem(placementStatus)
        let reconnect = NSMenuItem(title: "화면 감지 다시 연결", action: #selector(reconnectPlacement), keyEquivalent: "")
        reconnect.target = self
        reconnect.tag = 102
        menu.addItem(reconnect)
        addItem("앨범 커버 감지용 화면 기록 권한 설정…", action: #selector(openScreenSettings), to: menu)
        addItem("시스템 오디오 권한 설정…", action: #selector(openAudioSettings), to: menu)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Bando 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        item.menu = menu
        let info = Bundle.main.infoDictionary
        if let version = info?["CFBundleShortVersionString"] as? String,
           let build = info?["CFBundleVersion"] as? String {
            menu.insertItem(NSMenuItem(title: "Bando \(version) (빌드 \(build))", action: nil, keyEquivalent: ""), at: 0)
        }
        statusItem = item

        let visualizer = MenuBarAudioVisualizer(statusItem: item) { title in
            audioStatus.title = title
        }
        self.visualizer = visualizer
        placement.state = visualizer.automaticPlacement ? .on : .off
        visualizer.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        visualizer?.stop()
    }

    private func addItem(_ title: String, action: Selector, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard let visualizer else { return }
        menu.item(withTag: 101)?.state = visualizer.automaticPlacement ? .on : .off
        menu.item(withTag: 102)?.title = visualizer.placementPaused ? "화면 감지 재개" : "화면 감지 다시 연결"
        menu.item(withTag: 102)?.isHidden = !visualizer.automaticPlacement
        placementStatus.isHidden = !visualizer.automaticPlacement
        placementStatus.title = visualizer.placementStatusText
    }

    @objc private func openScreenSettings() {
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        openPrivacySettings("Privacy_ScreenCapture")
    }

    @objc private func togglePlacement(_ item: NSMenuItem) {
        guard let visualizer else { return }
        visualizer.automaticPlacement.toggle()
        item.state = visualizer.automaticPlacement ? .on : .off
    }

    @objc private func reconnectPlacement() {
        visualizer?.reconnectPlacement()
    }

    @objc private func reconnectAudio() {
        visualizer?.reconnectAudio()
    }

    @objc private func openAudioSettings() {
        openPrivacySettings("Privacy_ScreenCapture")
    }

    private func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
