import AppKit

// Answer the same get-property event locally, without controlling the user's player.
@MainActor private final class TestPlayer: NSObject {
    var playing = true
    @objc func position(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        let specifier = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
        precondition(specifier?.descriptorType == typeObjectSpecifier)
        let property = specifier!.coerce(toDescriptorType: typeAERecord)!
        let code = property.forKeyword(AEKeyword(keyAEKeyData))!.typeCodeValue
        let result: NSAppleEventDescriptor
        switch code {
        case 0x70506F73: result = .init(double: 45.125)
        case 0x70506C53: result = .init(enumCode: playing ? 0x6B505350 : 0x6B505370)
        case 0x7054726B: result = specifier!
        default:
            precondition(property.forKeyword(AEKeyword(keyAEContainer))?.descriptorType == typeObjectSpecifier)
            switch code {
            case 0x70447572: result = .init(double: 180.5)
            case 0x706E616D: result = .init(string: "테스트")
            case 0x70417274: result = .init(string: "Artist")
            case 0x70416C62: result = .init(string: "Album")
            case 0x7054724E: result = .init(int32: 4)
            case 0x7044734E: result = .init(int32: 1)
            default: preconditionFailure()
            }
        }
        reply.setParam(result, forKeyword: AEKeyword(keyDirectObject))
    }
}

// Exercise the actual AppKit views without connecting to Music or requesting capture.
@main
struct PanelTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        let panel = MenuBarAudioVisualizer.makePanel(title: "Bando layout test")
        panel.alphaValue = 0
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let area = NSScreen.screens.compactMap(\.auxiliaryTopRightArea).first ??
            CGRect(x: 0, y: 0, width: 790, height: 38)
        let scan = MenuBarSpace(left: 37..<300, right: 30..<395)
        let target = scan.panelTargets(hits: nil, fullscreen: true)
        let start = area.minX + CGFloat(target.right.lowerBound) - MenuBarSpace.inwardOffset
        let text = String(repeating: "가사 위치 Panel test 123 ", count: 12)
        let lyrics = LyricsView()
        lyrics.forceWhite = true
        lyrics.alignVisibleEdge = true
        lyrics.update(.init(lyric: text))
        panel.contentView = lyrics
        panel.orderFrontRegardless()
        var widths = [CGFloat]()
        var firstInk = [Int]()
        var lastInk = [Int]()
        var presentation = SpacePresentation()
        let wavePanel = MenuBarAudioVisualizer.makePanel(title: "Test waveform")
        wavePanel.alphaValue = 0
        wavePanel.isReleasedWhenClosed = false
        defer { wavePanel.close() }
        let wave = SpectrumView(frame: CGRect(x: 0, y: 0, width: 100, height: 24))
        wave.wantsLayer = true
        wavePanel.contentView = wave
        wavePanel.setFrame(CGRect(x: 650, y: area.minY, width: 100, height: 24), display: true)
        wavePanel.orderFrontRegardless()
        wavePanel.appearance = NSAppearance(named: .aqua)
        panel.appearance = NSAppearance(named: .aqua)
        let status = LyricsView()
        for clock in [false, true, false] {
            // Even a bright-looking scan with no AppKit fullscreen flag must
            // leave both panels white and above the level-25 system menu.
            let viewport = presentation.resolve(fullscreen: false, clock: .init(visible: clock, blackBackground: !clock),
                scanEnd: 314, scanWidth: 395, systemMenuVisible: true)
            precondition(viewport == (clock ? .menuVisible : .menuHidden))
            MenuBarAudioVisualizer.applyColors(viewport, lyrics: lyrics, statusLyrics: status, spectrum: wave)
            for testPanel in [panel, wavePanel] {
                testPanel.level = MenuBarAudioVisualizer.panelLevel(for: viewport)
                precondition(testPanel.level.rawValue > NSWindow.Level.statusBar.rawValue)
            }
            wave.updateLayer()
            precondition(wave.layer!.sublayers!.count == AudioSpectrumAnalyzer.barCount)
            precondition(wave.layer!.sublayers!.allSatisfy { $0.backgroundColor == CGColor.white })
            lyrics.fitsEntireLine = viewport == .menuHidden
            let width = viewport.width(in: area, from: start, requested: LyricsView.width(for: text),
                                                iconStart: start + 210, detectedEnd: start + 185)
            panel.setFrame(CGRect(x: start, y: area.minY, width: width, height: area.height), display: true)
            panel.displayIfNeeded()
            precondition(panel.isVisible && panel.frame.minX == start && lyrics.bounds.width == width)
            let bitmap = lyrics.bitmapImageRepForCachingDisplay(in: lyrics.bounds)!
            lyrics.cacheDisplay(in: lyrics.bounds, to: bitmap)
            let columns = (0..<bitmap.pixelsWide).filter { x in
                (0..<bitmap.pixelsHigh).contains { y in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.2 }
            }
            precondition(!columns.isEmpty && columns.first! > 0 && columns.last! < bitmap.pixelsWide - 1)
            let whiteInk = (0..<bitmap.pixelsHigh).contains { y in
                guard let pixel = bitmap.colorAt(x: columns.first!, y: y) else { return false }
                return pixel.alphaComponent > 0.2 && pixel.redComponent > 0.95
            }
            precondition(whiteInk)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
            let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as! [NSDictionary]
            for testPanel in [panel, wavePanel] {
                let record = windows.first { $0[kCGWindowNumber as String] as? Int == testPanel.windowNumber }
                precondition(record?[kCGWindowLayer as String] as? Int == NSWindow.Level.popUpMenu.rawValue, "actual \(String(describing: record?[kCGWindowLayer as String]))")
            }
            print("Verified", viewport, "WindowServer levels", panel.level.rawValue, wavePanel.level.rawValue, "white lyrics and waveform")
            widths.append(width)
            firstInk.append(columns.first!)
            lastInk.append(columns.last!)
        }
        presentation = SpacePresentation()
        let desktop = presentation.resolve(fullscreen: false, clock: .init(visible: true),
            scanEnd: 314, scanWidth: 395, systemMenuVisible: true)
        precondition(desktop == .desktop && MenuBarAudioVisualizer.panelLevel(for: desktop) == .statusBar)
        panel.level = .statusBar
        precondition(widths[0] > widths[1] && widths[0] == widths[2])
        precondition(start + widths[0] == area.maxX)
        // A compressed first glyph can start a pixel earlier.
        precondition(firstInk[0] == firstInk[2] && abs(firstInk[0] - firstInk[1]) <= 2)
        precondition(lastInk[0] > lastInk[1] && lastInk[0] == lastInk[2])
        print("AppKit lyric panel widths", widths, "first ink pixels", firstInk)

        // When both menus have enough space, keep the same hit-tested position.
        let menuBarArea = CGRect(x: 1010, y: 1131, width: 790, height: 38)
        let foldedNook = MenuBarSpace(left: 13..<395, right: 13..<395)
        let expandedNook = MenuBarSpace(left: 80..<395, right: 80..<395)
        let visibleScan = MenuBarSpace(left: 45..<250, right: 43..<314)
        let visibleMenuPlacement = MenuBarAudioVisualizer.equalizerPlacement(
            in: menuBarArea, notchGap: 42, space: visibleScan.panelTargets(hits: expandedNook, fullscreen: true)
        )
        let hiddenMenuPlacement = MenuBarAudioVisualizer.equalizerPlacement(
            in: menuBarArea, notchGap: 42, space: scan.panelTargets(hits: expandedNook, fullscreen: true)
        )
        let expandedNookPlacement = MenuBarAudioVisualizer.equalizerPlacement(
            in: menuBarArea, notchGap: 42, space: expandedNook
        )
        precondition(visibleMenuPlacement.frame == hiddenMenuPlacement.frame)
        precondition(visibleMenuPlacement.compact == hiddenMenuPlacement.compact)
        precondition(visibleMenuPlacement.frame == expandedNookPlacement.frame)
        let resting = MenuBarAudioVisualizer.equalizerPlacement(in: menuBarArea, notchGap: 42, space: foldedNook)
        precondition(resting.frame != expandedNookPlacement.frame)
        precondition(!visibleMenuPlacement.compact && !expandedNookPlacement.compact)
        let narrowNook = MenuBarSpace(left: 13..<42, right: 13..<395)
        let compactPlacement = MenuBarAudioVisualizer.equalizerPlacement(
            in: menuBarArea, notchGap: 42, space: narrowNook
        )
        precondition(compactPlacement.frame != nil && compactPlacement.compact)
        // A fullscreen menu can appear and disappear without moving the notch.
        for fullscreen in [false, true] {
            for (hits, edge) in [(foldedNook, 0), (expandedNook, 80)] {
                let minimum = edge == 0 ? 24 : 80
                for room in [200, minimum, minimum - 1, 0, -2, 200] {
                    let end = max(3, edge + room)
                    let measured = MenuBarSpace(left: 3..<end, right: 13..<314)
                    let target = measured.panelTargets(hits: hits, fullscreen: fullscreen)
                    let placement = MenuBarAudioVisualizer.equalizerPlacement(
                        in: menuBarArea, notchGap: 42, space: target, hover: edge == 0 ? 6 : 0)
                    precondition((placement.frame != nil) == (room >= minimum))
                    if let frame = placement.frame {
                        let span = placement.compact ? SpectrumView.compactSpan : SpectrumView.barSpan
                        precondition(frame.midX - span / 2 >= menuBarArea.maxX - CGFloat(end) + 3)
                    }
                    precondition(target.right.upperBound == 314)
                }
            }
        }
        // Render the final Resolve menu title at the screenshot's ~21pt clearance.
        for dark in [false, true] {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 38,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32)!
            let title = NSAttributedString(string: "Color     Fairlight", attributes: [
                .font: NSFont.menuBarFont(ofSize: 13), .foregroundColor: dark ? NSColor.white : NSColor.black
            ])
            for clearance in [150, 21, 8, 150] {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                (dark ? NSColor.black : NSColor.white).setFill()
                NSRect(x: 0, y: 0, width: 1000, height: 38).fill()
                title.draw(at: CGPoint(x: 390 - CGFloat(clearance) - title.size().width,
                                       y: (38 - title.size().height) / 2))
                NSGraphicsContext.restoreGraphicsState()
                let measured = MenuBarSpace.measure(pixels: bitmap.bitmapData!, width: 1000, height: 38,
                    stride: bitmap.bytesPerRow, leftWidth: 390, rightWidth: 390)
                for hits in [foldedNook, nil] {
                    for fullscreen in [false, true] {
                        let target = measured.panelTargets(hits: hits, fullscreen: fullscreen)
                        let placement = MenuBarAudioVisualizer.equalizerPlacement(
                            in: menuBarArea, notchGap: 42, space: target)
                        precondition((placement.frame != nil) == (clearance == 150), "dark=\(dark) clearance=\(clearance) measured=\(measured.left) ink=\(String(describing: measured.leftInk.first)) target=\(target.left)")
                    }
                }
            }
        }
        let layeredWindows = [17, 23, 41]
        var hitIndex = 0
        precondition(MenuBarAudioVisualizer.hitStackContains(41) { belowWindow in
            precondition(belowWindow == (hitIndex == 0 ? 0 : layeredWindows[hitIndex - 1]))
            guard hitIndex < layeredWindows.count else { return 0 }
            defer { hitIndex += 1 }
            return layeredWindows[hitIndex]
        })
        hitIndex = 0
        precondition(!MenuBarAudioVisualizer.hitStackContains(99) { _ in
            guard hitIndex < layeredWindows.count else { return 0 }
            defer { hitIndex += 1 }
            return layeredWindows[hitIndex]
        })

        hitIndex = 0
        precondition(!MenuBarAudioVisualizer.hitStackContains(99, lowerWindows: [23]) { _ in
            defer { hitIndex += 1 }
            return layeredWindows[hitIndex]
        })
        precondition(hitIndex == 2)
        precondition(!MenuBarAudioVisualizer.hitStackContains(99) { _ in 17 })

        // Reuse only a confirmed overlay within one sample. Check the next
        // sample from the front even when the old wing has disappeared.
        let leftArea = CGRect(x: 0, y: 1131, width: 790, height: 38)
        var previousEdges: MenuBarSpace?
        for (edge, overlay, cover) in [(42, 17, false), (42, 17, true), (36, 19, false),
                                       (13, 0, false), (42, 0, true), (48, 23, false)] {
            var probes = 0
            let edges = MenuBarAudioVisualizer.interactiveSpace(left: leftArea, right: menuBarArea,
                previous: previousEdges, target: 41, lowerWindows: [99]) { point, below in
                probes += 1
                if below == 0 && overlay != 0 { return overlay }
                precondition(below == overlay)
                let x = point.x < 900 ? leftArea.maxX - point.x : point.x - menuBarArea.minX
                let tile = point.x >= 900 && cover && (56..<94).contains(Int(x))
                return x < CGFloat(edge) || tile ? 41 : 99
            }
            precondition(edges.left.lowerBound == edge)
            precondition(edges.right.lowerBound == (cover ? 94 : edge))
            if previousEdges?.left.lowerBound == 42 && edge == 42 { precondition(probes < 30) }
            previousEdges = edges
        }

        // Only the part passing under the new tile should be hidden.
        lyrics.leadingClip = 49
        panel.displayIfNeeded()
        let clipped = lyrics.bitmapImageRepForCachingDisplay(in: lyrics.bounds)!
        lyrics.cacheDisplay(in: lyrics.bounds, to: clipped)
        let cutoff = Int(49 * CGFloat(clipped.pixelsWide) / lyrics.bounds.width)
        let visibleColumns = (0..<clipped.pixelsWide).filter { x in
            (0..<clipped.pixelsHigh).contains { y in (clipped.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.2 }
        }
        precondition(visibleColumns.first! >= cutoff && visibleColumns.last == lastInk.last)
        lyrics.leadingClip = 0
        panel.displayIfNeeded()
        let folded = MenuBarSpace(left: 0..<300, right: 0..<314)
        let image = lyrics.bitmapImageRepForCachingDisplay(in: lyrics.bounds)!
        lyrics.cacheDisplay(in: lyrics.bounds, to: image)
        let firstColumn = (0..<image.pixelsWide).first { x in
            (0..<image.pixelsHigh).contains { y in (image.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.2 }
        }!
        let glyphGap = CGFloat(firstColumn) * lyrics.bounds.width / CGFloat(image.pixelsWide) - MenuBarSpace.inwardOffset
        precondition(abs(glyphGap - 7) <= 1)
        print("Folded lyric ink gap", glyphGap)

        // Same panel width, different visibility. A blank gap before the final
        // block distinguishes the full line from an ellipsis in the dense prefix.
        let longLineProbe = String(repeating: "M", count: Int(area.width / 8)) + String(repeating: " ", count: 40) + "█"
        lyrics.update(.init(lyric: longLineProbe))
        lyrics.finishLyricTransition()
        for fit in [false, true, false] {
            lyrics.fitsEntireLine = fit
            let bitmap = lyrics.bitmapImageRepForCachingDisplay(in: lyrics.bounds)!
            lyrics.cacheDisplay(in: lyrics.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / lyrics.bounds.width
            let end = bitmap.pixelsWide - Int(LyricsView.lyricInset * scale)
            func hasInk(_ range: Range<Int>) -> Bool {
                range.contains { x in
                    (0..<bitmap.pixelsHigh).contains { y in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.2 }
                }
            }
            precondition(hasInk((end - Int(40 * scale))..<(end - Int(15 * scale))) == !fit)
            if fit { precondition(hasInk((end - Int(10 * scale))..<end)) }
        }

        let response = ["10.0", "180", "Track A", "Test", "Album", "1", "1"].joined(separator: "\u{1e}")
        let snapshot = MusicPlaybackObserver.Snapshot(reply: response, timestamp: 100)!
        precondition(!snapshot.hasJumped(to: 10.24, at: 100.25))
        precondition(snapshot.hasJumped(to: 45.125, at: 100.25))
        precondition(snapshot.hasJumped(to: 1, at: 100.25))
        for (state, name, changes) in [("Playing", "Track B", true), ("Paused", "Track A", false),
                                       ("Playing", "Track A", false)] {
            precondition(MusicPlaybackObserver.announcesNewTrack(["Name": name, "Player State": state],
                                                                 previous: snapshot.track) == changes)
        }
        lyrics.showsEmptyIndicator = true
        lyrics.update(.init(lyric: "Old line"), cue: .init(track: snapshot.track, lineIndex: 1))
        lyrics.resetForNewTimeline()
        precondition(!lyrics.isLyricTransitionActive)
        let resetImage = lyrics.bitmapImageRepForCachingDisplay(in: lyrics.bounds)!
        lyrics.cacheDisplay(in: lyrics.bounds, to: resetImage)
        var dotPixels = 0
        for x in 0..<resetImage.pixelsWide {
            for y in 0..<resetImage.pixelsHigh where (resetImage.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
                precondition(CGFloat(x) * lyrics.bounds.width / CGFloat(resetImage.pixelsWide) < 36)
                dotPixels += 1
            }
        }
        precondition(dotPixels > 0)
        let player = TestPlayer()
        let events = NSAppleEventManager.shared()
        events.setEventHandler(player, andSelector: #selector(TestPlayer.position(_:reply:)),
                               forEventClass: AEEventClass(kAECoreSuite), andEventID: AEEventID(kAEGetData))
        let probe = DispatchGroup()
        probe.enter()
        DispatchQueue.global().async {
            let position = MusicPlaybackObserver.readPosition(pid: getpid())
            precondition(position == 45.125)
            let fields = MusicPlaybackObserver.playbackFields(pid: getpid())
            precondition(fields == ["45.125", "180.5", "테스트", "Artist", "Album", "4", "1"].joined(separator: "\u{1e}"))
            DispatchQueue.main.sync { player.playing = false }
            precondition(MusicPlaybackObserver.playbackFields(pid: getpid()) == "idle")
            probe.leave()
        }
        let deadline = Date(timeIntervalSinceNow: 1)
        while probe.wait(timeout: .now()) != .success {
            precondition(Date() < deadline)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        events.removeEventHandler(forEventClass: AEEventClass(kAECoreSuite), andEventID: AEEventID(kAEGetData))
        print("Playback notification, seek, Apple event and loading indicator checks passed")

        let spectrum = SpectrumView(frame: CGRect(x: 0, y: 0, width: 100, height: 24))
        spectrum.wantsLayer = true
        panel.contentView = spectrum
        panel.appearance = NSAppearance(named: .aqua)
        let fallback = LyricsView()
        // Launch before the first scan, receive a hidden clock, then leave fullscreen.
        for (system, clock, black, white) in [(false, nil as Bool?, false, false),
            (false, false, true, true), (false, true, true, true), (false, false, true, true),
            (true, true, false, true), (false, true, false, false)] {
            let mode = LyricViewport.resolve(fullscreen: system, clock: .init(visible: clock, blackBackground: black),
                scanEnd: nil, scanWidth: 395, systemMenuVisible: true)
            MenuBarAudioVisualizer.applyColors(mode, lyrics: lyrics, statusLyrics: fallback, spectrum: spectrum)
            spectrum.updateLayer()
            precondition(lyrics.forceWhite == white && fallback.forceWhite == white)
            precondition(spectrum.layer!.sublayers!.allSatisfy {
                $0.backgroundColor == (white ? CGColor.white : CGColor.black)
            })
        }

        let display = CGRect(x: -1800, y: 100, width: 1800, height: 1169)
        func window(_ rect: CGRect, _ level: CGWindowLevelKey = .normalWindow) -> NSDictionary {
            [kCGWindowLayer as String: CGWindowLevelForKey(level),
             kCGWindowBounds as String: rect.dictionaryRepresentation]
        }
        func hidden(_ windows: [NSDictionary]) -> Bool {
            MenuBarAudioVisualizer.hasFullscreenWindow(windows, display: display, topInset: 38)
        }
        func layer(_ height: CGFloat, owner: Int = 123) -> NSDictionary {
            [kCGWindowOwnerPID as String: owner, kCGWindowLayer as String: 0,
             kCGWindowBounds as String: CGRect(x: -1800, y: 139, width: 1800, height: height).dictionaryRepresentation]
        }
        func toolbar(_ windows: [NSDictionary]) -> Bool {
            MenuBarAudioVisualizer.hasFullscreenToolbar(windows, display: display, topInset: 38)
        }
        precondition(toolbar([layer(32), layer(1130)]))
        precondition(!toolbar([layer(1130)]) && !toolbar([layer(32, owner: 456), layer(1130)]))
        precondition(!toolbar([layer(32), layer(900)]))
        let belowNotch = window(CGRect(x: -1800, y: 138, width: 1800, height: 1131))
        let menu = window(CGRect(x: -1800, y: 100, width: 1800, height: 39), .mainMenuWindow)
        precondition(hidden([window(display)]) && hidden([belowNotch]))
        precondition(!hidden([belowNotch, menu]) && !hidden([menu, belowNotch]))
        precondition(!hidden([window(display.offsetBy(dx: 1800, dy: 0))]))
        precondition(!hidden([window(display, .statusWindow)]))
        precondition(!hidden([window(CGRect(x: -1800, y: 139, width: 1800, height: 1130))]))
        for compact in [false, true, false] {
            spectrum.compact = compact
            spectrum.forceWhite = true
            spectrum.setFrameSize(NSSize(width: compact ? 64 : 100, height: 24))
            for value: Float in [0, 1, 0.6, 0] {
                _ = spectrum.update(SIMD32(repeating: value), elapsed: 1)
                spectrum.updateLayer()
                let bars = spectrum.layer!.sublayers!
                precondition(bars.count == AudioSpectrumAnalyzer.barCount)
                for bar in bars {
                    precondition(bar.backgroundColor == CGColor.white)
                    precondition(abs(bar.cornerRadius * 2 - bar.bounds.width) < 0.001)
                    let expected = bar.bounds.width + CGFloat(value) * ((compact ? 12 : 16) - bar.bounds.width)
                    precondition(abs(bar.bounds.height - expected) <= 0.063)
                }
                let distance = folded.spectrumGap(span: spectrum.visibleSpan) +
                    (spectrum.bounds.width + spectrum.visibleSpan) / 2
                let barGap = distance - bars.last!.frame.maxX
                precondition(abs(barGap - 7) < 0.01)
                precondition(abs(bars[bars.count / 2].position.x - spectrum.bounds.midX) < 0.01)
            }
        }
        // Compare each rendered frame with the original attack, decay and
        // quantization, including frames that no longer request a redraw.
        for hz in [60, 120] {
            spectrum.reset()
            spectrum.updateLayer()
            var expected: Float = 0
            var skipped = 0
            for tick in 0..<(hz * 2) {
                let level: Float = tick < hz ? 0.55 : 0
                let dt = 1 / Double(hz)
                let response: Float = 1 - pow(level > expected ? 0.10 : 0.52, Float(dt * 60))
                expected += (level - expected) * response
                if expected < 0.01 { expected = 0 }
                let changed = spectrum.update(SIMD32(repeating: level), elapsed: dt)
                if spectrum.barHeightsChanged {
                    spectrum.updateLayer()
                } else if changed {
                    skipped += 1
                }
                let height = 1.82 + (CGFloat(expected) * (16 - 1.82) * 8).rounded() / 8
                precondition(spectrum.layer!.sublayers!.allSatisfy { abs($0.bounds.height - height) < 0.0001 }, "hz \(hz) tick \(tick) actual \(spectrum.layer!.sublayers!.map { $0.bounds.height }) expected \(height)")
            }
            precondition(skipped > 0)
        }
        spectrum.overlap = 5
        spectrum.updateLayer()
        let capsules = spectrum.layer!.sublayers!
        precondition(capsules.first!.opacity == 1 && capsules.last!.opacity == 0)
        precondition(capsules[capsules.count - 2].opacity > 0 && capsules[capsules.count - 2].opacity < 1)
        spectrum.overlap = 0
        spectrum.updateLayer()
        precondition(capsules.allSatisfy { $0.opacity == 1 })
        print("AppKit spectrum layer checks passed")
    }
}
