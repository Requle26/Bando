import Accelerate
import AppKit
import CoreImage
import CoreText
import OSLog
import QuartzCore

final class MenuBarAudioVisualizer: NSObject {
    private static let equalizerSize = CGSize(width: 100, height: 24)
    private static let inwardOffset = MenuBarSpace.inwardOffset
    private static let equalizerNotchOffset: CGFloat = 5
    private static let minimumLyricWidth = CGFloat(MenuBarSpace.minimumLyricWidth)
    private static let notchNookBundleID = "com.getnotchnook.NotchNookPro"
    private static let playbackEntranceDuration = 0.52
    private static let playbackExitDuration = 0.32
    private static let playbackSlideDistance: CGFloat = 40
    private static let swipeThreshold: CGFloat = 20

    private let logger = Logger(subsystem: "local.bando.preview", category: "audio")
    private let statusIcon = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Bando")
    private weak var statusItem: NSStatusItem?
    private let lyricPanel = makePanel(title: "Bando Lyrics")
    private let equalizerPanel = makePanel(title: "Bando Equalizer")
    private let lyrics = LyricsView()
    private let statusLyrics = LyricsView()
    private let spectrum = SpectrumView()
    private let statusSpectrum = NSImageView()
    private let lyricContainer = NSView()
    private let equalizerContainer = NSView()
    private let statusLyricContainer = StatusSlideContainer()
    private let statusSpectrumContainer = StatusSlideContainer()
    private let audio = SystemAudioMeter()
    private let music = MusicPlaybackObserver()
    private let audioQueue = DispatchQueue(label: "local.bando.audio.capture")
    private let setAudioStatus: (String) -> Void
    private var capturePending = false
    private var captureRequested = false
    private var captureRetries = 0
    private var retryCaptureAt: CFTimeInterval?
    private var hasReceivedAudio = false
    private var layoutTimer: Timer?
    private var playbackLink: CADisplayLink?
    private var playbackScreen: NSScreen?
    private var lastFrameTime: CFTimeInterval?
    private var sampleStart: CFTimeInterval?
    private var sampleFrames = 0
    private var playbackBlurTimer: Timer?
    private var menuScreen: NSScreen?
    private let menuMonitor = MenuBarMonitor()
    private var displayedSpace: MenuBarSpace?
    private var interactiveSpace: MenuBarSpace?
    private var nookPID: pid_t?
    private var trackingNook = false
    private var presentation = SpacePresentation()
    private var presentationDisplay: NSNumber?
    private var systemFullscreen = false
    private var hiddenMenuByGeometry = false
    private var viewport = LyricViewport.desktop
    private var foldedHover = FoldedHover()
    private var edgeSampling = EdgeSampling()
    private var measuredSpace: MenuBarSpace? {
        guard let scanned = menuMonitor.space else { return interactiveSpace }
        return scanned.panelTargets(hits: interactiveSpace, fullscreen: viewport != .desktop)
    }
    private var lyricAnchor = LyricAnchor()
    private var desktopTransition = DesktopTransition()
    private(set) var placementPaused = UserDefaults.standard.bool(forKey: "placementPaused") {
        didSet { UserDefaults.standard.set(placementPaused, forKey: "placementPaused") }
    }
    var automaticPlacement = UserDefaults.standard.object(forKey: "automaticPlacement") as? Bool
        ?? true {
        didSet {
            UserDefaults.standard.set(automaticPlacement, forKey: "automaticPlacement")
            if automaticPlacement { placementPaused = false }
            updatePosition()
        }
    }
    private var notchNookWindowNumber: Int?
    private var notchHitWindow: Int?
    private var lowerWindows = Set<Int>()
    private var expansion = NotchNookExpansion()
    private var nextExpansionCheck: CFTimeInterval = 0
    private var showingPlayback = false
    private var hiddenBySwipe = false
    private var scrollMonitors: [Any] = []
    private var swipeDelta: CGPoint?
    private var playbackHideTimer: Timer?
    private var currentLyric: String?
    private var currentCue: MusicPlaybackObserver.LyricCue?
    private var settledWidth = MenuBarAudioVisualizer.minimumLyricWidth
    private var preferredWidth = MenuBarAudioVisualizer.minimumLyricWidth

    init(statusItem: NSStatusItem, setAudioStatus: @escaping (String) -> Void) {
        self.statusItem = statusItem
        self.setAudioStatus = setAudioStatus
        super.init()
        lyrics.showsEmptyIndicator = true
        statusLyrics.showsEmptyIndicator = true
        Self.embed(lyrics, in: lyricContainer)
        spectrum.wantsLayer = true
        Self.embed(spectrum, in: equalizerContainer)
        Self.embed(statusLyrics, in: statusLyricContainer)
        Self.embed(statusSpectrum, in: statusSpectrumContainer)
        statusSpectrum.contentTintColor = .labelColor
        statusSpectrum.imageScaling = .scaleNone
        if let button = statusItem.button {
            for container in [statusLyricContainer, statusSpectrumContainer] {
                container.frame = button.bounds
                container.autoresizingMask = [.width, .height]
                container.isHidden = true
                button.addSubview(container)
            }
        }
        lyricPanel.contentView = lyricContainer
        equalizerPanel.contentView = equalizerContainer
        slidePlayback(visible: false, duration: 0)
    }

    private static func embed(_ content: NSView, in container: NSView) {
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        content.frame = container.bounds
        content.autoresizingMask = [.width, .height]
        container.addSubview(content)
    }

    static func makePanel(title: String) -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = title
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary,
                                    .stationary, .ignoresCycle]
        return panel
    }

    func start() {
        statusItem?.button?.image = statusIcon
        setAudioStatus("재생 대기 중")
        music.onPlaybackChange = { [weak self] in self?.playbackChanged() }
        music.onTimelineReset = { [weak self] in
            guard let self else { return }
            self.currentLyric = nil
            self.currentCue = nil
            self.preferredWidth = Self.minimumLyricWidth
            self.settledWidth = Self.minimumLyricWidth
            self.lyrics.resetForNewTimeline()
            self.statusLyrics.resetForNewTimeline()
            if self.showingPlayback { self.placeLyrics() }
        }
        music.onTrackChange = { [weak self] in
            guard let self, self.isNotchNookRunning else { return }
            self.brieflyBlurPlayback()
        }
        updatePosition()
        let timer = Timer(timeInterval: 0.5, target: self, selector: #selector(updatePosition),
                          userInfo: nil, repeats: true)
        layoutTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        NotificationCenter.default.addObserver(
            self, selector: #selector(displayChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        if let window = statusItem?.button?.window {
            NotificationCenter.default.addObserver(self, selector: #selector(statusItemMoved),
                                                   name: NSWindow.didMoveNotification, object: window)
        }
        menuMonitor.onUserStop = { [weak self] in
            guard let self else { return }
            self.placementPaused = true
            self.stopMenuMonitor()
            self.updatePosition()
        }
        music.startObservingPlayerChanges()
    }

    private func startScrollMonitoring() {
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            self?.handleScroll(event)
        }) {
            scrollMonitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            self?.handleScroll(event)
            return event
        }) {
            scrollMonitors.append(monitor)
        }
    }

    private func stopScrollMonitoring() {
        scrollMonitors.forEach(NSEvent.removeMonitor)
        scrollMonitors.removeAll()
        swipeDelta = nil
    }

    func stop() {
        layoutTimer?.invalidate()
        layoutTimer = nil
        retryCaptureAt = nil
        playbackHideTimer?.invalidate()
        playbackHideTimer = nil
        stopScrollMonitoring()
        lyrics.finishLyricTransition()
        statusLyrics.finishLyricTransition()
        music.onPlaybackChange = nil
        music.onTimelineReset = nil
        music.onTrackChange = nil
        music.stop()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        hidePlayback()
        // An unanswered system permission prompt should not delay quitting.
        if capturePending {
            audioQueue.async { [audio] in audio.stop() }
        } else {
            audioQueue.sync { audio.stop() }
        }
    }

    func reconnectAudio() {
        guard music.isPlaying, !capturePending else { return }
        captureRetries = 0
        retryCaptureAt = nil
        captureRequested = false
        updateAudioCapture()
    }

    private func updateAudioCapture() {
        let shouldCapture = music.isPlaying
        guard !capturePending, captureRequested != shouldCapture else { return }
        captureRequested = shouldCapture
        capturePending = true
        hasReceivedAudio = false
        setAudioStatus(shouldCapture ? "시스템 오디오 연결 중…" : "재생 대기 중")
        audioQueue.async { [weak self, audio] in
            audio.stop()
            var failure: String?
            if shouldCapture {
                do {
                    try audio.start()
                } catch {
                    failure = error.localizedDescription
                }
            }
            let failed = failure != nil
            let status = failure ?? (shouldCapture ? "시스템 오디오 연결됨" : "재생 대기 중")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.logger.notice("\(status, privacy: .public)")
                self.capturePending = false
                self.setAudioStatus(status)
                if failed && self.music.isPlaying {
                    // Retry transient device failures without looping on a denied permission.
                    let delays: [Double] = [2, 5, 15]
                    if self.captureRetries < delays.count {
                        self.retryCaptureAt = CACurrentMediaTime() + delays[self.captureRetries]
                        self.captureRetries += 1
                    }
                    return
                }
                self.captureRetries = 0
                self.updateAudioCapture()
            }
        }
    }

    @objc private func updatePosition() {
        music.refresh()
        if let retryCaptureAt, music.isPlaying, CACurrentMediaTime() >= retryCaptureAt {
            self.retryCaptureAt = nil
            captureRequested = false
            updateAudioCapture()
        }
        guard showingPlayback else { return }
        if !desktopTransition.active || finishDesktopTransition() {
            updatePanelPositions()
        }
        if !hiddenBySwipe { startBarUpdates() }
    }

    private func updatePanelPositions() {
        guard !desktopTransition.active else { return }
        let screen = NSScreen.screens.first { $0.auxiliaryTopRightArea != nil }
        nookPID = NSRunningApplication.runningApplications(withBundleIdentifier: Self.notchNookBundleID).first?.processIdentifier
        let windows = screen == nil ? [] :
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [NSDictionary] ?? []
        trackingNook = automaticPlacement && nookPID != nil
        let options = NSApp.currentSystemPresentationOptions
        let fullscreen = screen.map { display in
            // Presentation options belong to the active application. A second
            // display with its own desktop must keep its regular layout.
            let activeHere = NSScreen.screens.count == 1 || display == NSScreen.main
            // A notched display can still reserve the camera strip with the menu hidden.
            let topInset = display.frame.maxY - display.visibleFrame.maxY
            return activeHere && (options.contains(.fullScreen) || options.contains(.hideMenuBar) ||
                (options.contains(.autoHideMenuBar) && topInset <= display.safeAreaInsets.top + 1) ||
                !NSMenu.menuBarVisible())
        } ?? false
        systemFullscreen = fullscreen
        hiddenMenuByGeometry = false
        let displayID = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        if !fullscreen, let screen, let id = displayID {
            hiddenMenuByGeometry = Self.hasFullscreenWindow(
                windows, display: CGDisplayBounds(id.uint32Value), topInset: screen.safeAreaInsets.top)
            if !hiddenMenuByGeometry {
                systemFullscreen = Self.hasFullscreenToolbar(windows, display: CGDisplayBounds(id.uint32Value),
                                                            topInset: screen.safeAreaInsets.top)
            }
        }
        if displayID != presentationDisplay {
            presentationDisplay = displayID
            presentation = SpacePresentation()
        }
        menuScreen = screen
        updateMenuMonitor()
        updateViewport()
        let level = Self.panelLevel(for: viewport)
        notchNookWindowNumber = nil
        let notch = screen.flatMap { notchNookWindow(on: $0, windows: windows) }
        notchHitWindow = notch?.number
        // Only strictly lower levels can terminate a probe. Same-level overlays
        // may reorder between snapshots, so keep walking through them.
        lowerWindows.removeAll(keepingCapacity: true)
        if let notch {
            for window in windows {
                guard let level = window[kCGWindowLayer as String] as? Int,
                      level < notch.level, level < NSWindow.Level.statusBar.rawValue,
                      let number = window[kCGWindowNumber as String] as? Int else { continue }
                lowerWindows.insert(number)
            }
        }
        // Never lower fullscreen panels behind the menu when NotchNook
        // remains at status-bar level. Its expanded state hides both separately.
        if let notch, notch.level == level.rawValue {
            notchNookWindowNumber = notch.number
        }
        let levelChanged = lyricPanel.level != level
        if levelChanged {
            lyricPanel.level = level
            equalizerPanel.level = level
            if notchNookWindowNumber == nil {
                if lyricPanel.isVisible { lyricPanel.orderFrontRegardless() }
                if equalizerPanel.isVisible { equalizerPanel.orderFrontRegardless() }
            }
        }
        if let notchNookWindowNumber,
           let notchIndex = windows.firstIndex(where: { $0[kCGWindowNumber as String] as? Int == notchNookWindowNumber }) {
            for panel in [lyricPanel, equalizerPanel] where panel.isVisible {
                let panelIndex = windows.firstIndex { $0[kCGWindowNumber as String] as? Int == panel.windowNumber }
                if levelChanged || (panelIndex ?? 0) < notchIndex {
                    panel.order(.below, relativeTo: notchNookWindowNumber)
                }
            }
        }
        checkNotchNookExpansion()
        placePlaybackPanels(checkSpace: true)
    }

    // At launch the front app can report desktop presentation options even
    // in a fullscreen Space. Use on-screen bounds until the clock scan arrives.
    static func hasFullscreenWindow(_ windows: [NSDictionary], display: CGRect, topInset: CGFloat) -> Bool {
        var content = display
        content.origin.y += topInset
        content.size.height -= topInset
        var found = false
        for window in windows {
            guard let layer = window[kCGWindowLayer as String] as? Int,
                  layer == CGWindowLevelForKey(.normalWindow) || layer == CGWindowLevelForKey(.mainMenuWindow),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            if layer == CGWindowLevelForKey(.mainMenuWindow) {
                if frame.minY == display.minY && frame.minX == display.minX &&
                    frame.width == display.width { return false }
            } else if frame == display || frame == content {
                found = true
            }
        }
        return found
    }

    // Some fullscreen apps reserve the camera strip plus a one-point divider.
    // A separate retractable toolbar overlaps the content at its top edge.
    // Require the same owner and origin so a maximized window alone cannot match.
    static func hasFullscreenToolbar(_ windows: [NSDictionary], display: CGRect, topInset: CGFloat) -> Bool {
        var content = Set<Int>()
        var toolbar = Set<Int>()
        for window in windows {
            guard window[kCGWindowLayer as String] as? Int == 0,
                  let owner = window[kCGWindowOwnerPID as String] as? Int,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.minX == display.minX, frame.width == display.width,
                  frame.minY == display.minY + topInset + 1 else { continue }
            if frame.maxY == display.maxY { content.insert(owner) }
            if (20...100).contains(frame.height) { toolbar.insert(owner) }
        }
        return !content.isDisjoint(with: toolbar)
    }

    static func panelLevel(for viewport: LyricViewport) -> NSWindow.Level {
        viewport == .desktop ? .statusBar : .popUpMenu
    }

    private func updateViewport() {
        let previous = viewport
        if let area = menuScreen?.auxiliaryTopRightArea {
            let end = menuMonitor.space?.right.upperBound
            var clock = menuMonitor.clock
            if clock.visible == nil && hiddenMenuByGeometry { clock.visible = false }
            viewport = presentation.resolve(fullscreen: systemFullscreen, clock: clock,
                                scanEnd: end, scanWidth: Int(floor(area.midX) - area.minX),
                                systemMenuVisible: systemFullscreen && end == nil && NSMenu.menuBarVisible())
        } else {
            viewport = .desktop
        }
        if previous != viewport {
            logger.notice("Menu mode \(String(describing: self.viewport), privacy: .public)")
        }
        Self.applyColors(viewport, lyrics: lyrics, statusLyrics: statusLyrics, spectrum: spectrum)
    }

    static func applyColors(_ viewport: LyricViewport, lyrics: LyricsView,
                            statusLyrics: LyricsView, spectrum: SpectrumView) {
        let white = viewport != .desktop
        lyrics.forceWhite = white
        statusLyrics.forceWhite = white
        spectrum.forceWhite = white
    }

    private func sampleEdges(at now: CFTimeInterval, force: Bool = false) {
        guard trackingNook, !placementPaused, !expansion.expanded,
              force || edgeSampling.due(at: now), let window = notchHitWindow,
              let screen = menuScreen, let area = screen.auxiliaryTopRightArea,
              let left = screen.auxiliaryTopLeftArea else { return }
        let hits = Self.interactiveSpace(left: left, right: area, previous: interactiveSpace,
                                         target: window, lowerWindows: lowerWindows) { point, below in
            NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: below)
        }
        edgeSampling.sampled(at: now, previous: interactiveSpace, current: hits)
        interactiveSpace = hits
    }

    static func interactiveSpace(left: CGRect, right: CGRect, previous: MenuBarSpace?,
                                 target: Int, lowerWindows: Set<Int>,
                                 nextWindow: (CGPoint, Int) -> Int) -> MenuBarSpace {
        // Confirm window ordering with a real hit inside the previous wing.
        // This hint lives only for this synchronous pair of edge scans.
        var above = 0
        let leftWidth = Int(left.width / 2)
        let probe = (previous?.left.lowerBound ?? MenuBarSpace.foldedGap) - 1
        var cachedHit: Bool?
        if probe >= MenuBarSpace.foldedGap && probe < leftWidth {
            let point = CGPoint(x: left.maxX - CGFloat(probe), y: right.midY)
            let found = hitStackContains(target, lowerWindows: lowerWindows) { below in
                above = below
                return nextWindow(point, below)
            }
            if !found { above = 0 }
            cachedHit = found
        }
        func hitsNook(_ x: CGFloat) -> Bool {
            let point = CGPoint(x: x, y: right.midY)
            return hitStackContains(target, lowerWindows: lowerWindows, startingBelow: above) {
                nextWindow(point, $0)
            }
        }
        // Still test every outer bracket so a newly detached cover is detected.
        let l = MenuBarSpace.interactiveRange(width: leftWidth, previousEdge: previous?.left.lowerBound) {
            if $0 == probe, let cachedHit { return cachedHit }
            return hitsNook(left.maxX - CGFloat($0))
        }
        let r = MenuBarSpace.interactiveRange(width: Int(right.width / 2), previousEdge: previous?.right.lowerBound) {
            hitsNook(right.minX + CGFloat($0))
        }
        return MenuBarSpace(left: l, right: r)
    }

    private func checkNotchNookExpansion() {
        let now = CACurrentMediaTime()
        guard now >= nextExpansionCheck else {
            sampleEdges(at: now)
            return
        }
        nextExpansionCheck = now + 1.0 / 20
        let previousViewport = viewport
        updateViewport()
        if viewport != previousViewport { placeLyrics() }
        let mouse = trackingNook ? NSEvent.mouseLocation : nil
        if let mouse, trackingNook, !placementPaused, let screen = menuScreen,
           let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            foldedHover.sample(mouse, left: left, right: right)
        }
        let wasExpanded = expansion.expanded
        if let window = notchHitWindow, let screen = menuScreen, let area = screen.auxiliaryTopRightArea {
            // NotchNook's window frame includes transparent space. Hit testing follows
            // its actual interactive area, even without Screen Recording permission.
            let point = CGPoint(x: screen.frame.midX, y: area.minY - expansion.probeDepth)
            let hit = self.windowIsHit(window, at: point)
            expansion.update(hit: hit, at: now)
            sampleEdges(at: now, force: wasExpanded && !expansion.expanded)
        } else {
            expansion = NotchNookExpansion()
            interactiveSpace = nil
        }
        guard wasExpanded != expansion.expanded else { return }
        swipeDelta = nil
        let hidden = expansion.expanded
        if !hidden {
            resetPlacement()
            placePlaybackPanels()
        }
        let opacity: CGFloat = hidden ? 0 : 1
        NSAnimationContext.runAnimationGroup { context in
            context.duration = hidden || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            lyricPanel.animator().alphaValue = opacity
            equalizerPanel.animator().alphaValue = opacity
            statusItem?.button?.animator().alphaValue = opacity
        }
    }

    private func updateMenuMonitor() {
        guard trackingNook, !placementPaused, showingPlayback, !hiddenBySwipe,
              let screen = menuScreen, let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            stopMenuMonitor()
            return
        }
        let start = ceil(left.midX)
        let end = floor(right.midX)
        // Keep the existing edge scan unchanged and sample the clock in the same frame.
        let strip = CGRect(x: start - screen.frame.minX, y: 0, width: floor(right.maxX) - start,
                           height: floor(right.height))
        menuMonitor.watch(.init(displayID: id.uint32Value, menuRect: strip,
                                leftWidth: Int(left.maxX - start), rightWidth: Int(end - right.minX),
                                scanWidth: Int(end - start)))
        if playbackLink == nil { resetPlacement() }
    }

    func reconnectPlacement() {
        guard automaticPlacement else { return }
        placementPaused = false
        menuMonitor.watch(nil)
        edgeSampling = EdgeSampling()
        updatePosition()
    }

    var placementStatusText: String {
        if placementPaused { return "화면 공유 중단됨 · 화면 감지 재개를 선택하세요" }
        if let space = menuMonitor.space {
            return "화면으로 감지 중 · 가사 간격 " + String(space.right.lowerBound) + "pt"
        }
        if !CGPreflightScreenCaptureAccess() { return "가사 기본 위치 · 커버 감지에 화면 기록 권한 필요" }
        return interactiveSpace == nil ? "자동 감지 대기 중" : "가사 기본 위치 · 화면 연결 대기 중"
    }

    private func stopMenuMonitor() {
        menuMonitor.watch(nil)
        interactiveSpace = nil
        foldedHover = FoldedHover()
        edgeSampling = EdgeSampling()
        displayedSpace = nil
        lyricAnchor = LyricAnchor()
    }

    private func resetPlacement() {
        displayedSpace = measuredSpace
        if let space = displayedSpace {
            lyricAnchor.update(space, at: CACurrentMediaTime(), animated: false)
        }
    }

    private func adjustPlaybackSpace(at now: CFTimeInterval, elapsed: CFTimeInterval) {
        guard !expansion.expanded else { return }
        let previous = displayedSpace
        let measurement = measuredSpace
        let layoutChanged = previous != measurement || lyricAnchor.isMoving
        let folded = measurement?.right.lowerBound == 0 && measurement?.left.lowerBound == 0
        let hoverChanged = foldedHover.advance(folded: folded, elapsed: elapsed,
                                               animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        guard layoutChanged else {
            if hoverChanged { placePlaybackPanels() }
            return
        }
        let oldPosition = lyricAnchor.position
        if let target = measurement {
            let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let boundary = target.lyricBoundary(interactiveEdge: interactiveSpace?.right.lowerBound)
            lyricAnchor.update(target, at: now, animated: animate, boundary: boundary)
            if let previous, animate, previous.left != target.left || previous.leftOffset != 0 {
                let moved = target.moving(from: previous, minimumLeft: Int(ceil(SpectrumView.compactSpan)) + 6,
                                          minimumRight: Int(Self.minimumLyricWidth), elapsed: elapsed)
                displayedSpace = MenuBarSpace(left: moved.left, right: target.right,
                                              hasCover: target.hasCover, leftOffset: moved.leftOffset,
                                              leftVelocity: moved.leftVelocity)
            } else {
                displayedSpace = target
            }
        } else {
            displayedSpace = nil
            lyricAnchor = LyricAnchor()
        }
        if hoverChanged || previous?.left != displayedSpace?.left || previous?.leftOffset != displayedSpace?.leftOffset {
            placeEqualizer()
        }
        if hoverChanged || previous?.right != displayedSpace?.right || oldPosition != lyricAnchor.position
            || previous?.hasCover != displayedSpace?.hasCover {
            placeLyrics()
        }
    }

    private func placePlaybackPanels(checkSpace: Bool = false) {
        guard showingPlayback else { return }
        placeEqualizer(checkSpace: checkSpace)
        placeLyrics(checkSpace: checkSpace)
    }

    private func placeEqualizer(checkSpace: Bool = false) {
        let frame = menuScreen?.auxiliaryTopLeftArea.flatMap { equalizerFrame(in: $0) }
        if equalizerPanel.isVisible != (frame != nil), let scan = menuMonitor.space {
            let hit = interactiveSpace?.left.lowerBound ?? -1
            let room = displayedSpace?.left.count ?? -1
            logger.notice("Waveform visible=\(frame != nil) hit=\(hit) scan=\(scan.left.lowerBound)...\(scan.left.upperBound) room=\(room)")
        }
        place(equalizerPanel, at: frame, checkSpace: checkSpace)
        updateStatusSpectrum()
    }

    @objc private func displayChanged() {
        desktopTransition = DesktopTransition()
        stopMenuMonitor()
        lyrics.needsDisplay = true
        statusLyrics.needsDisplay = true
        updatePosition()
    }

    @objc private func activeSpaceChanged() {
        presentation = SpacePresentation()
        // Both panels already join every Space. Reordering them here would briefly
        // route the current lyric through the fallback status item.
        guard showingPlayback else { return }
        swipeDelta = nil
        desktopTransition.begin(at: CACurrentMediaTime(), space: measuredSpace)
    }

    private func finishDesktopTransition() -> Bool {
        guard desktopTransition.finishIfStable(at: CACurrentMediaTime(), space: measuredSpace) else { return false }
        nextExpansionCheck = 0
        edgeSampling = EdgeSampling()
        return true
    }

    private func notchNookWindow(on screen: NSScreen, windows: [NSDictionary]) -> (number: Int, level: Int)? {
        guard let nookPID,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let menuArea = screen.auxiliaryTopRightArea else { return nil }
        let display = CGDisplayBounds(displayID.uint32Value)
        let menuStrip = CGRect(x: display.minX, y: display.minY, width: display.width, height: menuArea.height)
        // Window Server lists front to back. Use the lowest NotchNook window along this menu bar.
        for window in windows.reversed() {
            guard window[kCGWindowOwnerPID as String] as? pid_t == nookPID,
                  let level = window[kCGWindowLayer as String] as? Int, level >= NSWindow.Level.statusBar.rawValue,
                  let number = window[kCGWindowNumber as String] as? Int,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.intersects(menuStrip) else { continue }
            return (number, level)
        }
        return nil
    }

    private func windowIsHit(_ targetWindow: Int, at point: CGPoint) -> Bool {
        Self.hitStackContains(targetWindow, lowerWindows: lowerWindows) {
            NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: $0)
        }
    }

    static func hitStackContains(_ targetWindow: Int, lowerWindows: Set<Int> = [],
                                 startingBelow: Int = 0, nextWindowBelow: (Int) -> Int) -> Bool {
        var belowWindow = startingBelow
        var seen = Set<Int>()
        while true {
            let hit = nextWindowBelow(belowWindow)
            if hit == targetWindow { return true }
            guard hit != 0, !lowerWindows.contains(hit), seen.insert(hit).inserted else { return false }
            belowWindow = hit
        }
    }

    private var isNotchNookRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.notchNookBundleID).isEmpty
    }

    private var notchGap: CGFloat {
        // NotchNook can extend beyond the physical cutout even when collapsed.
        nookPID != nil ? CGFloat(MenuBarSpace.notchGap) - Self.inwardOffset : 10
    }

    @objc private func statusItemMoved() {
        guard showingPlayback, lyricPanel.isVisible else { return }
        placeLyrics()
    }

    private func placeLyrics(checkSpace: Bool = false) {
        guard !desktopTransition.active else { return }
        lyrics.fitsEntireLine = viewport == .menuHidden
        lyrics.alignVisibleEdge = viewport != .desktop || displayedSpace?.hasCover == true || displayedSpace?.right.lowerBound == 0
        let frame = menuScreen?.auxiliaryTopRightArea.flatMap {
            lyricFrame(in: $0, width: preferredWidth)
        }
        place(lyricPanel, at: frame, checkSpace: checkSpace)
        if frame == nil {
            lyrics.finishLyricTransition()
            if !music.isPlaying, let currentLyric {
                setStatusLyricsVisible(true)
                statusLyrics.update(.init(lyric: currentLyric), cue: currentCue)
            }
        } else {
            setStatusLyricsVisible(false)
        }
    }

    private func place(_ panel: NSPanel, at frame: CGRect?, checkSpace: Bool) {
        guard let frame else {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        // Round once at the display boundary, keeping fractional progress in displayedSpace.
        let scale = menuScreen?.backingScaleFactor ?? 1
        var aligned = frame
        aligned.origin.y = (frame.minY * scale).rounded() / scale
        aligned.origin.x = (frame.minX * scale).rounded() / scale
        let current = panel.frame
        if current.size != aligned.size {
            panel.setFrame(aligned, display: true)
        } else if current.origin != aligned.origin {
            panel.setFrameOrigin(aligned.origin)
        }
        // Query WindowServer on layout and Space changes, outside animation frames.
        if !panel.isVisible || (checkSpace && !panel.isOnActiveSpace) {
            if let notchNookWindowNumber {
                panel.order(.below, relativeTo: notchNookWindowNumber)
            } else {
                panel.orderFrontRegardless()
            }
        }
    }

    private func equalizerFrame(in menuArea: CGRect) -> CGRect? {
        let placement = Self.equalizerPlacement(in: menuArea, notchGap: notchGap,
                                                space: displayedSpace, hover: foldedHover.offset)
        spectrum.compact = placement.compact
        if let frame = placement.frame, let edge = measuredSpace?.left.lowerBound {
            let lastBar = frame.midX + spectrum.visibleSpan / 2
            spectrum.overlap = max(0, lastBar - (menuArea.maxX - CGFloat(edge) - 1))
        } else {
            spectrum.overlap = 0
        }
        return placement.frame
    }

    static func equalizerPlacement(in menuArea: CGRect, notchGap: CGFloat, space: MenuBarSpace?,
                                   hover: CGFloat = 0) -> (frame: CGRect?, compact: Bool) {
        let size = equalizerSize
        if let space {
            guard let mode = space.spectrumSize(regularWidth: Int(ceil(SpectrumView.barSpan)),
                                               compactWidth: Int(ceil(SpectrumView.compactSpan))) else {
                return (nil, false)
            }
            let compact = mode == .compact
            let span = compact ? SpectrumView.compactSpan : SpectrumView.barSpan
            let gap = space.spectrumGap(span: span, hover: hover)
            let x = menuArea.maxX - gap - (size.width + span) / 2
            guard x >= menuArea.midX else { return (nil, compact) }
            let frame = CGRect(origin: CGPoint(x: x, y: menuArea.midY - size.height / 2), size: size)
            return (frame, compact)
        }
        let x = menuArea.maxX - notchGap - size.width + equalizerNotchOffset
        guard x >= menuArea.midX else { return (nil, false) }
        let frame = CGRect(origin: CGPoint(x: x, y: menuArea.midY - size.height / 2), size: size)
        return (frame, false)
    }

    private func lyricFrame(in menuArea: CGRect, width requested: CGFloat) -> CGRect? {
        let gap: CGFloat
        if trackingNook, menuMonitor.space != nil, let space = displayedSpace {
            let placement = space.lyricPlacement(at: lyricAnchor.position, viewport: viewport)
            lyrics.leadingClip = placement.clip
            gap = max(placement.origin, foldedHover.offset) - Self.inwardOffset
        } else {
            lyrics.leadingClip = 0
            gap = trackingNook ? CGFloat(MenuBarSpace.notchGap) - Self.inwardOffset : notchGap
        }
        let leftEdge = menuArea.minX + gap
        // Click-only ranges have no information about the other status items.
        let detectedEnd = menuMonitor.space.map { menuArea.minX + CGFloat($0.right.upperBound) }
        var iconStart: CGFloat?
        if let button = statusItem?.button, let window = button.window {
            let icon = window.convertToScreen(button.convert(button.bounds, to: nil))
            if menuArea.intersects(icon) {
                // Ignore extra width from our fallback lyrics to avoid a layout feedback loop.
                let iconWidth = statusLyricContainer.isHidden ? icon.width : NSStatusBar.system.thickness
                iconStart = icon.maxX - iconWidth
            }
        }
        let width = viewport.width(in: menuArea, from: leftEdge, requested: requested,
                                             iconStart: iconStart, detectedEnd: detectedEnd)
        guard width >= Self.minimumLyricWidth else { return nil }
        let height = menuArea.height
        return CGRect(x: leftEdge, y: menuArea.midY - height / 2, width: width, height: height)
    }

    private func brieflyBlurPlayback() {
        guard music.isPlaying else { return }
        edgeSampling = EdgeSampling()
        if playbackBlurTimer == nil {
            lyrics.setPlaybackBlur(true)
            spectrum.setPlaybackBlur(true)
        }
        playbackBlurTimer?.invalidate()
        let timer = Timer(timeInterval: 2.5, target: self, selector: #selector(restorePanelSharpness),
                          userInfo: nil, repeats: false)
        playbackBlurTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func restorePanelSharpness() {
        playbackBlurTimer?.invalidate()
        playbackBlurTimer = nil
        lyrics.setPlaybackBlur(false)
        spectrum.setPlaybackBlur(false)
    }

    private func setStatusLyricsVisible(_ visible: Bool) {
        guard let statusItem else { return }
        if visible {
            let width = min(preferredWidth, MenuBarSpace.regularLyricWidth)
            if statusItem.length != width { statusItem.length = width }
        } else if !statusLyricContainer.isHidden {
            statusItem.length = NSStatusItem.squareLength
        }
        guard statusLyricContainer.isHidden == visible else { return }
        statusLyricContainer.isHidden = !visible
        updateStatusSpectrum()
        if !visible {
            statusLyrics.finishLyricTransition()
            statusLyrics.update(.init())
        }
    }

    private func updateStatusSpectrum(refresh: Bool = false) {
        let visible = showingPlayback && !equalizerPanel.isVisible && statusLyricContainer.isHidden
        if visible && (refresh || statusSpectrumContainer.isHidden) {
            statusSpectrum.image = spectrum.statusImage()
        }
        statusSpectrumContainer.isHidden = !visible
        let image = visible || !statusLyricContainer.isHidden ? nil : statusIcon
        if statusItem?.button?.image !== image { statusItem?.button?.image = image }
    }

    @objc private func updateBars(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let elapsed = max(0, now - (lastFrameTime ?? link.timestamp))
        lastFrameTime = now
        if sampleFrames < 120 {
            if let start = sampleStart {
                sampleFrames += 1
                if sampleFrames == 120, now > start {
                    let rate = Int((Double(sampleFrames) / (now - start)).rounded())
                    logger.notice("Playback display link averaged \(rate, privacy: .public) fps")
                }
            } else {
                sampleStart = now
            }
        }
        // Track the notch until the panels disappear, even when the lyric is paused.
        guard showingPlayback, !hiddenBySwipe else { return }
        if desktopTransition.active {
            if finishDesktopTransition() { updatePanelPositions() }
        } else {
            checkNotchNookExpansion()
            adjustPlaybackSpace(at: now, elapsed: elapsed)
        }
        guard music.isPlaying else { return }
        music.checkPosition(at: now)
        let levels = audio.currentLevels()
        if !capturePending, !hasReceivedAudio, levels.max() >= 0.02 {
            hasReceivedAudio = true
            logger.notice("System audio signal reached the visualizer")
        }
        guard !expansion.expanded else { return }
        let waveformChanged = spectrum.update(levels, elapsed: elapsed)
        let visibleLyrics = lyricPanel.isVisible ? lyrics : statusLyrics
        var (display, cue) = music.currentDisplay()
        if display.ending != nil || !visibleLyrics.isLyricTransitionActive {
            let lyric = display.lyric
            let changed = lyric != currentLyric
            var width = settledWidth
            if changed {
                currentLyric = lyric
                settledWidth = lyric.map {
                    max(Self.minimumLyricWidth, LyricsView.width(for: $0))
                } ?? Self.minimumLyricWidth
                // Keep enough room for both lines until the outgoing one is fully offscreen.
                width = max(preferredWidth, settledWidth)
            }
            currentCue = cue
            if preferredWidth != width || changed {
                preferredWidth = width
                placeLyrics()
            }
        } else {
            display.lyric = currentLyric
            cue = currentCue
        }
        lyrics.update(display, cue: cue)
        guard !lyricPanel.isVisible, !desktopTransition.active else { return }
        if currentLyric != nil || music.isLoadingLyrics { setStatusLyricsVisible(true) }
        statusLyrics.update(display, cue: cue)
        if currentLyric == nil && !music.isLoadingLyrics && !statusLyrics.isLyricTransitionActive {
            setStatusLyricsVisible(false)
            if waveformChanged { updateStatusSpectrum(refresh: true) }
        }
    }

    private func handleScroll(_ event: NSEvent) {
        guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else { return }
        let direction: CGFloat = event.isDirectionInvertedFromDevice ? -1 : 1
        let targetPID = event.cgEvent?.getIntegerValueField(.eventTargetUnixProcessID)
        trackSwipe(phase: event.phase, delta: CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY * direction),
                   at: NSEvent.mouseLocation, targetPID: targetPID.flatMap(pid_t.init(exactly:)))
    }

    private func trackSwipe(phase: NSEvent.Phase, delta: CGPoint, at point: CGPoint, targetPID: pid_t? = nil) {
        guard music.isPlaying, showingPlayback, !expansion.expanded else { return }
        let begins = phase.contains(.began)
        guard begins || swipeDelta != nil else { return }
        guard phase.intersection([.ended, .cancelled]).isEmpty,
              isOverPlayback(at: point),
              !Self.isNotchNookProcess(targetPID) else {
            swipeDelta = nil
            return
        }
        var distance = begins ? .zero : swipeDelta ?? .zero
        distance.x += delta.x
        distance.y += delta.y
        swipeDelta = distance
        guard abs(distance.y) >= Self.swipeThreshold, abs(distance.y) > abs(distance.x) else { return }
        swipeDelta = nil
        let hide = distance.y > 0
        guard hide != hiddenBySwipe else { return }
        hiddenBySwipe = hide
        updateMenuMonitor()
        slidePlayback(visible: !hide, duration: hide ? Self.playbackExitDuration : Self.playbackEntranceDuration)
        if hide {
            stopBarUpdates()
        } else {
            startBarUpdates()
        }
    }

    private static func isNotchNookProcess(_ pid: pid_t?) -> Bool {
        guard let pid, pid > 0 else { return false }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == notchNookBundleID
    }

    private func isOverPlayback(at point: CGPoint) -> Bool {
        // Leave the transparent padding beside NotchNook outside the gesture targets.
        let lyricArea = lyricPanel.frame.insetBy(dx: LyricsView.lyricInset, dy: 0)
        if lyricPanel.isVisible && lyricArea.contains(point) { return true }
        let equalizerArea = equalizerPanel.frame.insetBy(
            dx: max(0, (equalizerPanel.frame.width - spectrum.visibleSpan) / 2), dy: 0
        )
        if equalizerPanel.isVisible && equalizerArea.contains(point) { return true }
        guard !statusLyricContainer.isHidden || !statusSpectrumContainer.isHidden,
              let button = statusItem?.button, let window = button.window, window.isVisible else { return false }
        return window.convertToScreen(button.convert(button.bounds, to: nil)).contains(point)
    }

    private func stopBarUpdates() {
        playbackLink?.invalidate()
        playbackLink = nil
        playbackScreen = nil
        lastFrameTime = nil
        sampleStart = nil
        sampleFrames = 0
    }

    private func startBarUpdates() {
        guard let screen = menuScreen ?? statusItem?.button?.window?.screen ?? NSScreen.main else {
            stopBarUpdates()
            return
        }
        let fps = Float(min(music.isPlaying ? 120 : 60, max(1, screen.maximumFramesPerSecond)))
        if playbackScreen == screen, let playbackLink {
            if playbackLink.preferredFrameRateRange.maximum != fps {
                playbackLink.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
            }
            return
        }
        stopBarUpdates()
        let link = screen.displayLink(target: self, selector: #selector(updateBars(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        link.add(to: .main, forMode: .common)
        playbackScreen = screen
        playbackLink = link
    }

    private func playbackChanged() {
        retryCaptureAt = nil
        captureRetries = 0
        updateAudioCapture()
        if music.isPlaying {
            playbackHideTimer?.invalidate()
            playbackHideTimer = nil
            showingPlayback = true
            updatePanelPositions()
            startScrollMonitoring()
            if !hiddenBySwipe {
                slidePlayback(visible: true, duration: Self.playbackEntranceDuration)
                startBarUpdates()
            }
        } else {
            if !hiddenBySwipe { startBarUpdates() }
            stopScrollMonitoring()
            spectrum.reset()
            updateStatusSpectrum(refresh: true)
            let timer = Timer(timeInterval: 10, target: self, selector: #selector(beginPlaybackExit),
                              userInfo: nil, repeats: false)
            playbackHideTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func slidePlayback(visible: Bool, duration: TimeInterval) {
        let animate = duration > 0 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let key = "sublayerTransform.translation.y"
        // Moving the entire text layer through a masked container clips the first line.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animate ? duration : 0
            for container in [lyricContainer, statusLyricContainer] {
                container.animator().alphaValue = visible ? 1 : 0
            }
        }
        for container in [equalizerContainer, statusSpectrumContainer] {
            guard let layer = container.layer else { continue }
            let target: CGFloat = visible ? 0 : (layer.isGeometryFlipped ? -1 : 1) * Self.playbackSlideDistance
            let current = layer.sublayerTransform.m42
            let start = layer.presentation()?.sublayerTransform.m42 ?? current
            if !animate { layer.removeAnimation(forKey: key) }
            guard current != target else { continue }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayerTransform = CATransform3DMakeTranslation(0, target, 0)
            if animate {
                let slide = CABasicAnimation(keyPath: key)
                slide.fromValue = start
                slide.toValue = target
                slide.duration = duration
                slide.timingFunction = CAMediaTimingFunction(name: visible ? .easeOut : .easeIn)
                layer.add(slide, forKey: key)
            }
            CATransaction.commit()
        }
    }

    @objc private func beginPlaybackExit() {
        playbackHideTimer = nil
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            hidePlayback()
            return
        }
        slidePlayback(visible: false, duration: Self.playbackExitDuration)
        let timer = Timer(timeInterval: Self.playbackExitDuration, target: self, selector: #selector(hidePlayback),
                          userInfo: nil, repeats: false)
        playbackHideTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func hidePlayback() {
        showingPlayback = false
        stopBarUpdates()
        desktopTransition = DesktopTransition()
        expansion = NotchNookExpansion()
        nextExpansionCheck = 0
        lyricPanel.alphaValue = 1
        equalizerPanel.alphaValue = 1
        statusItem?.button?.alphaValue = 1
        stopMenuMonitor()
        hiddenBySwipe = false
        swipeDelta = nil
        playbackHideTimer = nil
        lyricPanel.orderOut(nil)
        equalizerPanel.orderOut(nil)
        slidePlayback(visible: false, duration: 0)
        lyrics.update(.init())
        lyrics.finishLyricTransition()
        setStatusLyricsVisible(false)
        updateStatusSpectrum()
        currentLyric = nil
        currentCue = nil
        settledWidth = Self.minimumLyricWidth
        preferredWidth = settledWidth
        restorePanelSharpness()
    }
}

private final class StatusSlideContainer: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private extension NSView {
    func setPlaybackBlur(_ enabled: Bool) {
        let isBlurred = !contentFilters.isEmpty
        guard enabled != isBlurred else { return }
        if enabled, let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.5]) {
            wantsLayer = true
            contentFilters = [blur]
        } else {
            contentFilters = []
        }
    }
}

// Reuse single-channel buffers. The vertical tent filter averages adjacent
// pixels without drawing copies of the text or blurring the menu behind it.
private final class LyricBlurMask {
    let input: CGContext
    private let output: CGContext
    private let blended: CGContext

    init?(width: Int, height: Int) {
        func buffer() -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
        }
        guard let input = buffer(), let output = buffer(), let blended = buffer() else { return nil }
        self.input = input
        self.output = output
        self.blended = blended
    }

    func image(bounds: CGRect, radius: Int, strength: CGFloat, render: (CGContext) -> Void) -> CGImage? {
        input.saveGState()
        input.scaleBy(x: CGFloat(input.width) / bounds.width, y: CGFloat(input.height) / bounds.height)
        input.translateBy(x: -bounds.minX, y: -bounds.minY)
        input.setFillColor(gray: 0, alpha: 1)
        input.fill(bounds)
        input.setFillColor(gray: 1, alpha: 1)
        render(input)
        input.restoreGState()
        // Keep the same text rasterization when motion ends. Skip both filters
        // once the blur contribution is below the mask's precision.
        if strength < 0.5 / 1024 { return input.makeImage() }

        func pixels(_ bitmap: CGContext) -> vImage_Buffer {
            vImage_Buffer(data: bitmap.data, height: vImagePixelCount(bitmap.height),
                          width: vImagePixelCount(bitmap.width), rowBytes: bitmap.bytesPerRow)
        }
        var src = pixels(input)
        var dst = pixels(output)
        let flags = vImage_Flags(kvImageBackgroundColorFill | kvImageDoNotTile)
        let length = UInt32(2 * radius + 1)
        let result = vImageTentConvolve_Planar8(&src, &dst, nil, 0, 0, length, 1, 0, flags)
        guard result == kvImageNoError else { return nil }
        // Blend the two aligned masks, keeping total coverage constant.
        let weight = Int16((strength * 1024).rounded())
        let weights: [Int16] = [1024 - weight, weight]
        var mix = pixels(blended)
        let status = withUnsafePointer(to: &src) { sharp in
            withUnsafePointer(to: &dst) { blurred in
                withUnsafePointer(to: &mix) { destination in
                    var sources: [UnsafePointer<vImage_Buffer>?] = [sharp, blurred]
                    var target: UnsafePointer<vImage_Buffer>? = destination
                    return vImageMatrixMultiply_Planar8(&sources, &target, 2, 1, weights,
                                                1024, nil, nil, vImage_Flags(kvImageDoNotTile))
                }
            }
        }
        return status == kvImageNoError ? blended.makeImage() : nil
    }
}

final class LyricsView: NSView {
    private static let lyricFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let lyricInset = CGFloat(MenuBarSpace.lyricInset)
    private static let dotCueDuration = 0.30
    private static let lineTransitionDuration = 0.30
    // Fixed exposure keeps motion blur consistent across 60 and 120 Hz displays.
    private static let exposure = 1.0 / 24
    private var blurMask: LyricBlurMask?
    private static let dotExitDuration = 0.28
    var showsEmptyIndicator = false
    var leadingClip: CGFloat = 0 {
        didSet { if leadingClip != oldValue { needsDisplay = true } }
    }
    var fitsEntireLine = false {
        didSet {
            guard fitsEntireLine != oldValue else { return }
            lyricLayouts.removeAll(keepingCapacity: true)
            needsDisplay = true
        }
    }
    var alignVisibleEdge = false {
        didSet { if alignVisibleEdge != oldValue { needsDisplay = true } }
    }

    var forceWhite = false {
        didSet { if forceWhite != oldValue { needsDisplay = true } }
    }

    static func width(for lyric: String) -> CGFloat {
        ceil((lyric as NSString).size(withAttributes: [.font: lyricFont]).width + lyricInset * 2)
    }

    private var lyric: String?
    private var cue: MusicPlaybackObserver.LyricCue?
    private var countdown: Double?
    private var dotCueElapsed: Double?
    private var ending: SyncedLyrics.Ending?
    private var lyricTransition: LyricTransition?
    private var lyricDisplayLink: CADisplayLink?
    private var layoutWidth: CGFloat = 0
    private var lyricLayouts: [String: LyricLayout] = [:]

    private struct LyricTransition {
        let outgoing: String?
        let dotProgress: Double?
        let startedAt: CFTimeInterval
        let duration: CFTimeInterval
    }

    private struct LyricLayout {
        let line: CTLine
        let baselineOffset: CGFloat
        let horizontalScale: CGFloat
        let inkHalfHeight: CGFloat
        let leadingBearing: CGFloat
        let glyphs: [(run: CTRun, range: CFRange, trailingFraction: CGFloat)]
    }

    var isLyricTransitionActive: Bool {
        guard let transition = lyricTransition else { return false }
        return CACurrentMediaTime() - transition.startedAt < transition.duration
    }

    func update(_ display: SyncedLyrics.Display, cue: MusicPlaybackObserver.LyricCue? = nil) {
        let lyric = display.lyric
        if lyric != self.lyric || cue != self.cue {
            if display.ending == nil, !isHiddenOrHasHiddenAncestor, window?.isVisible == true,
                !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let outgoing = ending == nil ? self.lyric : nil
                let visibleDots = ending?.dotEntryProgress == 1 ? 1 : countdown
                let dots = showsEmptyIndicator && self.lyric == nil && lyric != nil ? visibleDots : nil
                lyricTransition = LyricTransition(outgoing: outgoing, dotProgress: dots,
                                                  startedAt: CACurrentMediaTime(), duration: Self.lineTransitionDuration)
                if lyricDisplayLink == nil {
                    let link = displayLink(target: self, selector: #selector(refreshLyricFrame(_:)))
                    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                    link.add(to: .main, forMode: .common)
                    lyricDisplayLink = link
                }
            } else {
                finishLyricTransition()
            }
            self.lyric = lyric
            self.cue = cue
            needsDisplay = true
        }
        if ending != display.ending {
            ending = display.ending
            if ending != nil { finishLyricTransition() }
            needsDisplay = true
        }
        let cueElapsed = display.secondsUntilLyric.flatMap {
            (0...Self.dotCueDuration).contains($0) ? Self.dotCueDuration - $0 : nil
        }
        if countdown != display.countdown || dotCueElapsed != cueElapsed {
            countdown = display.countdown
            dotCueElapsed = cueElapsed
            if lyric == nil && showsEmptyIndicator { needsDisplay = true }
        }
    }

    @objc private func refreshLyricFrame(_ displayLink: CADisplayLink) {
        guard isLyricTransitionActive else {
            finishLyricTransition()
            return
        }
        needsDisplay = true
    }

    // A new song or a seek invalidates the outgoing line as well as the
    // current one. Updating to nil normally animates the old line for 300ms.
    func resetForNewTimeline() {
        finishLyricTransition()
        lyric = nil
        cue = nil
        countdown = nil
        dotCueElapsed = nil
        ending = nil
        needsDisplay = true
    }

    func finishLyricTransition() {
        guard lyricTransition != nil else { return }
        lyricDisplayLink?.invalidate()
        lyricDisplayLink = nil
        lyricTransition = nil
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var isDark: Bool {
        (window?.effectiveAppearance ?? effectiveAppearance).bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    override func draw(_ dirtyRect: NSRect) {
        if leadingClip > 0 {
            guard leadingClip < bounds.width else { return }
            NSBezierPath(rect: CGRect(x: leadingClip, y: 0, width: bounds.width - leadingClip,
                                      height: bounds.height)).addClip()
        }
        let foreground: NSColor = forceWhite || isDark ? .white : .black
        guard lyric != nil || lyricTransition?.outgoing != nil || ending != nil else {
            if showsEmptyIndicator {
                drawEmptyIndicator(color: foreground, progress: countdown, pulse: dotCueElapsed)
            }
            return
        }
        if let ending {
            let fraction = CGFloat(ending.progress)
            let eased = Self.smoothStep(fraction)
            let offset = ending.includesEntry ? 2 * eased - 1 : eased
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let verticalOffset = reduceMotion ? 0 : lyricTravel * offset
            drawContent(lyric, verticalOffset: verticalOffset, foreground: foreground)
            if showsEmptyIndicator && ending.dotEntryProgress > 0 && (!reduceMotion || lyric == nil) {
                let dotOffset = reduceMotion ? 0 : lyricTravel * (Self.smoothStep(CGFloat(ending.dotEntryProgress)) - 1)
                drawEmptyIndicator(color: foreground, progress: nil, verticalOffset: dotOffset)
            }
        } else if let transition = lyricTransition {
            let elapsed = CACurrentMediaTime() - transition.startedAt
            let fraction = CGFloat(min(1, elapsed / transition.duration))
            if let dotProgress = transition.dotProgress {
                if elapsed < Self.dotExitDuration {
                    let dotOffset = lyricTravel * Self.smoothStep(CGFloat(elapsed / Self.dotExitDuration))
                    drawEmptyIndicator(color: foreground, progress: dotProgress,
                                       verticalOffset: dotOffset)
                }
            } else {
                let outgoingOffset = lyricTravel * Self.scrollProgress(fraction)
                let previous = Self.scrollProgress(max(0, fraction - Self.exposure / transition.duration))
                drawContent(transition.outgoing, verticalOffset: outgoingOffset, foreground: foreground,
                            movement: outgoingOffset / lyricTravel - previous)
            }
            drawContent(lyric, verticalOffset: 0, foreground: foreground, reveal: fraction)
        } else {
            drawContent(lyric, verticalOffset: 0, foreground: foreground)
        }
    }

    private func drawEmptyIndicator(color: NSColor, progress: Double?, verticalOffset: CGFloat = 0, pulse: Double? = nil) {
        let diameter: CGFloat = 5.5
        let centerY = bounds.midY + verticalOffset
        let pulse = pulse.flatMap { elapsed in
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : elapsed
        }
        for index in 0..<3 {
            let dotOpacity: CGFloat
            if let progress {
                let fill = min(1, max(0, progress * 3 - Double(index)))
                dotOpacity = 0.20 + 0.68 * CGFloat(fill)
            } else {
                dotOpacity = 0.88
            }
            color.withAlphaComponent(dotOpacity).setFill()
            let centerX = bounds.minX + Self.lyricInset + diameter / 2 + CGFloat(index) * 9
            let growth: CGFloat = pulse.map { elapsed in
                let phase = min(1, max(0, (elapsed - Double(index) * 0.05) / 0.20))
                return CGFloat(sin(.pi * phase))
            } ?? 0
            let size = diameter + growth
            NSBezierPath(ovalIn: CGRect(x: centerX - size / 2, y: centerY - size / 2,
                                       width: size, height: size)).fill()
        }
    }

    private var lyricTravel: CGFloat { bounds.height / 2 + 9 }

    private func drawContent(_ lyric: String?, verticalOffset: CGFloat, foreground: NSColor,
                             reveal: CGFloat? = nil, movement: CGFloat = 0) {
        guard let lyric else { return }
        let lineHeight: CGFloat = 15
        let inset = Self.lyricInset
        let frame = CGRect(x: bounds.minX + inset, y: bounds.midY - lineHeight / 2 + verticalOffset,
                           width: bounds.width - inset * 2, height: lineHeight)
        drawLyric(lyric, in: frame, color: foreground, reveal: reveal, movement: movement)
    }

    private func drawLyric(_ lyric: String, in frame: CGRect, color: NSColor, reveal: CGFloat?, movement: CGFloat) {
        guard frame.width > 0, let context = NSGraphicsContext.current?.cgContext,
              let layout = lyricLayout(for: lyric, width: frame.width) else { return }
        let bearing = alignVisibleEdge ? layout.leadingBearing : 0
        // Slide fully opaque text past either edge of the same clip.
        let halfHeight = bounds.height / 2 - 2
        guard halfHeight > 0 else { return }
        let scale = min(1, halfHeight / max(1, layout.inkHalfHeight))
        let offset = (frame.midY - bounds.midY) / lyricTravel
        let travel = bounds.height / 2 + layout.inkHalfHeight * scale + 1
        let origin = CGPoint(x: -bearing, y: -layout.baselineOffset)
        context.saveGState()
        context.clip(to: bounds)
        func render(in target: CGContext) {
            target.translateBy(x: frame.minX, y: bounds.midY + travel * offset)
            target.scaleBy(x: min(scale, layout.horizontalScale), y: scale)
            // Preserve fractional baselines as the last few frames settle.
            target.setShouldSubpixelPositionFonts(true)
            target.setShouldSubpixelQuantizeFonts(false)
            target.textMatrix = .identity
            if let reveal {
                drawFollowingGlyphs(layout, at: origin, progress: reveal, travel: travel / scale, in: target)
            } else {
                target.textPosition = origin
                CTLineDraw(layout.line, target)
            }
        }

        let strength = reveal.map(Self.entryStrength) ?? min(1, travel * movement * 0.52 / 3.5)
        context.setFillColor(color.cgColor)
        if let mask = motionMask(strength: strength, in: context, render: render) {
            context.clip(to: bounds, mask: mask)
            context.fill(bounds)
        } else {
            render(in: context)
        }
        context.restoreGState()
    }

    private func lyricLayout(for lyric: String, width: CGFloat) -> LyricLayout? {
        if layoutWidth != width {
            layoutWidth = width
            lyricLayouts.removeAll(keepingCapacity: true)
        }
        if let layout = lyricLayouts[lyric] { return layout }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Self.lyricFont,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let fullLine = CTLineCreateWithAttributedString(NSAttributedString(string: lyric, attributes: attributes))
        let line: CTLine
        if !fitsEntireLine && CTLineGetTypographicBounds(fullLine, nil, nil, nil) > width {
            let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
            guard let truncated = CTLineCreateTruncatedLine(fullLine, Double(width), .end, token) else { return nil }
            line = truncated
        } else {
            line = fullLine
        }

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        let glyphs = (CTLineGetGlyphRuns(line) as! [CTRun]).flatMap { run in
            (0..<CTRunGetGlyphCount(run)).map { index in
                let glyph = CFRange(location: index, length: 1)
                var position = CGPoint.zero
                CTRunGetPositions(run, glyph, &position)
                let trailingFraction: CGFloat = min(1, max(0, position.x / max(1, textWidth)))
                return (run: run, range: glyph, trailingFraction: trailingFraction)
            }
        }
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let bearing = ink.isEmpty ? 0 : min(Self.lyricInset, max(0, ink.minX))
        let baselineOffset = ink.isEmpty ? (ascent - descent) / 2 : ink.midY
        let inkHalfHeight = ink.isEmpty ? (ascent + descent) / 2 : ink.height / 2
        let layout = LyricLayout(line: line, baselineOffset: baselineOffset,
                                 horizontalScale: fitsEntireLine ? min(1, width / max(1, textWidth, ink.maxX)) : 1,
                                 inkHalfHeight: inkHalfHeight, leadingBearing: bearing, glyphs: glyphs)
        if lyricLayouts.count >= 3 { lyricLayouts.removeAll(keepingCapacity: true) }
        lyricLayouts[lyric] = layout
        return layout
    }

    private func drawFollowingGlyphs(_ layout: LyricLayout, at origin: CGPoint, progress: CGFloat,
                                     travel: CGFloat, in context: CGContext) {
        let followingProgress = progress - 0.32 * progress * (1 - progress)
        for glyph in layout.glyphs {
            let eased = Self.scrollProgress(followingProgress, trailingFraction: glyph.trailingFraction)
            context.textPosition = CGPoint(x: origin.x, y: origin.y - travel * (1 - eased))
            CTRunDraw(glyph.run, context, glyph.range)
        }
    }

    // Bring sharp detail back throughout the second half of the slide.
    private static func entryStrength(_ progress: CGFloat) -> CGFloat {
        let t = 2 * min(progress, 1 - progress)
        return t * t * t * (10 + t * (6 * t - 15))
    }

    private func motionMask(strength: CGFloat, in context: CGContext,
                            render: (CGContext) -> Void) -> CGImage? {
        // A layer-backed AppKit context can report an identity CTM on Retina.
        // Device space includes the backing scale even in that case.
        let pixels = context.convertToDeviceSpace(bounds)
        let width = Int(ceil(pixels.width))
        let height = Int(ceil(pixels.height))
        guard width > 0, height > 0 else { return nil }
        let density = pixels.height / bounds.height
        if blurMask?.input.width != width || blurMask?.input.height != height {
            blurMask = LyricBlurMask(width: width, height: height)
        }
        let radius = min((height - 1) / 2, Int((3.5 * density).rounded()))
        guard radius > 0, let blurMask else { return nil }
        return blurMask.image(bounds: bounds, radius: radius, strength: strength, render: render)
    }

    private static func scrollProgress(_ progress: CGFloat, trailingFraction: CGFloat = 0) -> CGFloat {
        // Let the later letters visibly follow the first ones, then settle together.
        let time = progress - 0.62 * trailingFraction * progress * (1 - progress)
        let eased = smoothStep(time)
        return eased * (2 - eased)
    }

    private static func smoothStep(_ progress: CGFloat) -> CGFloat {
        progress * progress * (3 - 2 * progress)
    }

}

final class SpectrumView: NSView {
    private static let barSpacing: CGFloat = 4.1
    private static let barWidth: CGFloat = 1.82
    static var barSpan: CGFloat { CGFloat(AudioSpectrumAnalyzer.barCount - 1) * barSpacing + barWidth }
    private static let compactSpacing: CGFloat = 1.05
    private static let compactWidth: CGFloat = 0.8
    var overlap: CGFloat = 0 {
        didSet { if overlap != oldValue { needsDisplay = true } }
    }
    private var renderedOverlap: CGFloat = 0
    var compact = false {
        didSet { if compact != oldValue { needsDisplay = true } }
    }
    static var compactSpan: CGFloat { CGFloat(AudioSpectrumAnalyzer.barCount - 1) * compactSpacing + compactWidth }
    var visibleSpan: CGFloat { compact ? Self.compactSpan : Self.barSpan }
    private var displayed = SIMD32<Float>.zero
    private let bars = (0..<AudioSpectrumAnalyzer.barCount).map { _ in
        let bar = CALayer()
        bar.cornerRadius = SpectrumView.barWidth / 2
        return bar
    }

    func reset() {
        displayed = .zero
        needsDisplay = true
    }

    var forceWhite = false {
        didSet { if forceWhite != oldValue { needsDisplay = true } }
    }

    func update(_ levels: SIMD32<Float>, elapsed: CFTimeInterval) -> Bool {
        // Keep the 60 Hz attack and decay times even on adaptive-refresh displays.
        let frames = Float(elapsed * 60)
        let attack: Float = 1 - pow(0.10, frames)
        let release: Float = 1 - pow(0.52, frames)
        let previous = displayed
        for index in 0..<AudioSpectrumAnalyzer.barCount {
            let response: Float = levels[index] > displayed[index] ? attack : release
            displayed[index] += (levels[index] - displayed[index]) * response
            if displayed[index] < 0.01 { displayed[index] = 0 }
        }
        let changed = displayed != previous
        // Keep integrating every frame, but only invalidate the layer when
        // at least one capsule crosses its existing 1/8 pt rendering step.
        if changed && barHeightsChanged { needsDisplay = true }
        return changed
    }

    var barHeightsChanged: Bool {
        bars.indices.contains { barHeight(at: $0) != renderedHeights[$0] }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }

    private var barLayout: (bounds: CGRect, compact: Bool, white: Bool)?
    private weak var barParent: CALayer?
    private var renderedHeights = SIMD32<Double>.zero

    private func barHeight(at index: Int) -> CGFloat {
        let width = compact ? Self.compactWidth : Self.barWidth
        let extra = CGFloat(displayed[index]) * ((compact ? 12 : 16) - width)
        return width + (extra * 8).rounded() / 8
    }

    override func updateLayer() {
        guard let layer else { return }
        let white = forceWhite || effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let layoutChanged = barParent !== layer || barLayout?.bounds != bounds ||
            barLayout?.compact != compact || barLayout?.white != white
        let color = white ? CGColor.white : CGColor.black
        let spacing = compact ? Self.compactSpacing : Self.barSpacing
        let width = compact ? Self.compactWidth : Self.barWidth
        let center = CGFloat(bars.count - 1) / 2
        // Keep the capsules alive and let the display link control their timing.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            if layoutChanged {
                if bar.superlayer !== layer { layer.addSublayer(bar) }
                bar.backgroundColor = color
                bar.position = CGPoint(x: bounds.midX + (CGFloat(index) - center) * spacing, y: bounds.midY)
                bar.cornerRadius = width / 2
            }
            if layoutChanged || overlap != renderedOverlap {
                // Fade each capsule as it clears the moving shell.
                let clearance = CGFloat(bars.count - 1 - index) * spacing - overlap
                bar.opacity = Float(min(1, max(0, 1 + clearance / width)))
            }
            let height = barHeight(at: index)
            if layoutChanged || renderedHeights[index] != height {
                renderedHeights[index] = height
                bar.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            }
        }
        renderedOverlap = overlap
        if layoutChanged {
            barLayout = (bounds, compact, white)
            barParent = layer
        }
        CATransaction.commit()
    }

    func statusImage() -> NSImage {
        let size = NSSize(width: 18, height: 16)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.black.setFill()
        drawBars(in: CGRect(origin: .zero, size: size), spacing: Self.compactSpacing, width: Self.compactWidth, maxHeight: 12)
        image.unlockFocus()
        image.isTemplate = true
        return image
    }

    private func drawBars(in rect: CGRect, spacing: CGFloat, width: CGFloat, maxHeight: CGFloat) {
        let center = CGFloat(AudioSpectrumAnalyzer.barCount - 1) / 2
        let bars = NSBezierPath()
        for index in 0..<AudioSpectrumAnalyzer.barCount {
            let height = width + CGFloat(displayed[index]) * (maxHeight - width)
            let bar = CGRect(x: rect.midX + (CGFloat(index) - center) * spacing - width / 2,
                             y: rect.midY - height / 2, width: width, height: height)
            bars.appendRoundedRect(bar, xRadius: width / 2, yRadius: width / 2)
        }
        bars.fill()
    }
}
