// Run with swiftc Sources/Bando/MenuBarSpace.swift Tests/MenuBarSpaceTests.swift -o .build/menu-tests && .build/menu-tests
import Foundation

@main
struct MenuBarSpaceTests {
    static func main() {
        let left = 390, right = 395, height = 38
        let width = left + 220 + right
        let stride = width * 4 + 20
        func measure(_ obstacles: [Range<Int>], background: Int = 220,
                     leftEdge: Int = 40, rightEdge: Int = 40, menu: Int = 390, menuWidth: Int = 390) -> MenuBarSpace {
            var pixels = [UInt8](repeating: 0, count: stride * height)
            for y in 0..<height {
                for x in 0..<width {
                    let isLeft = x < left
                    let distance = isLeft ? left - x - 1 : x - (width - right)
                    guard distance >= (isLeft ? leftEdge : rightEdge) else { continue }
                    let occupied = isLeft ? (menu..<(menu + menuWidth)).contains(distance) : obstacles.contains { $0.contains(distance) }
                    let shade = occupied && (9..<28).contains(y) ? 255 - background : background + distance / 40
                    pixels[y * stride + x * 4] = UInt8(shade)
                }
            }
            return MenuBarSpace.measure(pixels: pixels, width: width, height: height, stride: stride,
                                        leftWidth: left, rightWidth: right)
        }

        // Compare the actual reduced buffer with the original full-height
        // input, including row padding and the halo above the first scan row.
        func checkCrop(_ pixels: [UInt8], width: Int, height: Int, stride: Int,
                       left: Int, right: Int) -> MenuBarSpace {
            let region = MenuBarMonitor.Region(displayID: 1,
                menuRect: CGRect(x: 0, y: 0, width: width, height: height),
                leftWidth: left, rightWidth: right, scanWidth: width)
            let original = MenuBarSpace.measure(pixels: pixels, width: width, height: height,
                stride: stride, leftWidth: left, rightWidth: right)
            let first = Int(region.rect.minY)
            let cropped = Array(pixels[(first * stride)..<(Int(region.rect.maxY) * stride)])
            let result = MenuBarSpace.measure(pixels: cropped, width: width, height: height,
                stride: stride, leftWidth: left, rightWidth: right, firstRow: first)
            precondition(original == result)
            let clock = LyricViewport.sampleClock(pixels: pixels, width: width, height: height, stride: stride)
            precondition(clock == LyricViewport.sampleClock(pixels: cropped, width: width,
                height: height, stride: stride, firstRow: first))
            if height == 38 { precondition(first == 6 && region.rect.height == 25) }
            return result
        }

        // Simulate the five display modes, including a detached cover inside 48pt.
        for screenWidth in [1024, 1147, 1352, 1512, 1800] {
            let scale = Double(screenWidth) / 1800
            func scaled(_ value: Int) -> Int { Int((Double(value) * scale).rounded()) }
            let h = scaled(38)
            let side = scaled(395)
            let rowBytes = screenWidth * 4
            func sample(shift: Int, withCover: Bool) -> MenuBarSpace {
                var pixels = [UInt8](repeating: 180, count: rowBytes * h)
                let edge = scaled(40) + shift
                let tile = (scaled(56) + shift)..<(scaled(56) + shift + h)
                for y in 0..<h {
                    for x in 0..<side {
                        if x < edge {
                            let i = y * rowBytes + (side - 1 - x) * 4
                            for c in 0..<3 { pixels[i + c] = 0 }
                        }
                        if x < edge || (withCover && tile.contains(x)) {
                            let i = y * rowBytes + (screenWidth - side + x) * 4
                            for c in 0..<3 { pixels[i + c] = 0 }
                        }
                    }
                }
                return checkCrop(pixels, width: screenWidth, height: h,
                                 stride: rowBytes, left: side, right: side)
            }
            for withCover in [false, true] {
                let rest = sample(shift: 0, withCover: withCover)
                let hover = sample(shift: scaled(3), withCover: withCover)
                precondition(rest.hasCover == withCover && hover.hasCover == withCover)
                precondition(hover.left.lowerBound - rest.left.lowerBound == scaled(3))
                precondition(hover.right.lowerBound - rest.right.lowerBound == scaled(3))
                var anchor = LyricAnchor()
                anchor.update(rest, at: 0, animated: false)
                for (index, target) in [hover, rest].enumerated() {
                    for tick in 0...30 {
                        anchor.update(target, at: Double(index) + Double(tick) / 60, animated: true)
                    }
                    precondition(anchor.position == CGFloat(target.right.lowerBound))
                }
            }
        }

        // Match the 38pt menu bar with a sharing pill before the Bando button.
        let area = CGRect(x: 1010, y: 1131, width: 790, height: 38)
        // A fullscreen Space can look like the desktop to AppKit. An empty
        // clock area must override both a stale status frame and a short scan.
        let fullWidth = width + right
        let rowBytes = fullWidth * 4 + 24
        var strip = [UInt8](repeating: 0, count: rowBytes * height)
        func clock() -> LyricViewport.ClockSample {
            LyricViewport.sampleClock(pixels: strip, width: fullWidth, height: height, stride: rowBytes)
        }
        for icon in [false, true, false] {
            for y in 10..<26 {
                strip[y * rowBytes + (fullWidth - 18) * 4] = 255 // privacy dot
                strip[y * rowBytes + (fullWidth - 72) * 4] = icon ? 255 : 0
            }
            _ = checkCrop(strip, width: fullWidth, height: height, stride: rowBytes, left: left, right: right)
            precondition(clock().visible == icon)
            for presentation in [false, true] {
                let mode = LyricViewport.resolve(fullscreen: presentation, clock: clock(),
                    scanEnd: 314, scanWidth: 395, systemMenuVisible: true)
                precondition(mode == (icon ? .menuVisible : .menuHidden))
                let length = mode.width(in: area, from: 1104, requested: 900, iconStart: 1402, detectedEnd: 1324)
                precondition(1104 + length == (icon ? 1324 : 1800))
            }
        }
        strip = [UInt8](repeating: 145, count: rowBytes * height)
        precondition(clock().visible == nil)
        precondition(LyricViewport.resolve(fullscreen: false, clock: clock(),
            scanEnd: nil, scanWidth: 395, systemMenuVisible: true) == .desktop)
        for y in 10..<26 { strip[y * rowBytes + (fullWidth - 72) * 4] = 255 }
        precondition(clock().visible == true && !clock().blackBackground)
        precondition(LyricViewport.resolve(fullscreen: false, clock: clock(),
            scanEnd: 314, scanWidth: 395, systemMenuVisible: true) == .desktop)
        func limit(_ icon: CGFloat?, _ detected: CGFloat?) -> CGFloat {
            MenuBarSpace.lyricLimit(in: area, iconStart: icon, detectedEnd: detected)
        }
        precondition(limit(1348, nil) == 1290)
        precondition(limit(1308, nil) == 1250)
        precondition(limit(nil, nil) == 1289)
        precondition(limit(1348, 1288) == 1288)
        precondition(limit(1348, 1405) == 1348)
        precondition(MenuBarSpace.lyricWidth(in: area, from: 1104, requested: 560,
                                            iconStart: 1348, detectedEnd: 1288) == 184)
        precondition(MenuBarSpace.lyricWidth(in: area, from: 1104, requested: 900,
                                            iconStart: 1348, detectedEnd: 1288) == 184)
        precondition(MenuBarSpace.lyricWidth(in: area, from: 1104, requested: 100,
                                            iconStart: 1348, detectedEnd: 1288) == 100)
        // Both screenshots have identical NotchNook content. The shorter
        // hidden-menu hit region must not move the first glyph into the shell.
        for (end, hit) in [(395, 31), (314, 42), (395, 31)] {
            let hidden = end == 395
            let mode = LyricViewport.fullscreen(scanEnd: end, scanWidth: 395, systemMenuVisible: hidden)
            precondition(mode == (hidden ? .menuHidden : .menuVisible))
            let raw = MenuBarSpace(left: 37..<300, right: hit..<end)
            let hits = MenuBarSpace(left: 41..<left, right: hit..<right)
            let space = raw.panelTargets(hits: hits, fullscreen: true)
            precondition(space.right.lowerBound == 48 && space.left == 41..<300)
            let placement = space.lyricPlacement(at: 31, viewport: mode)
            precondition(placement.origin == 48 && placement.clip == 0)
            let start = area.minX + placement.origin - MenuBarSpace.inwardOffset
            let length = mode.width(in: area, from: start, requested: 900, iconStart: 1348,
                                    detectedEnd: area.minX + CGFloat(end))
            precondition(start + length == (hidden ? area.maxX : 1324))
            let folded = MenuBarSpace(left: 13..<left, right: 13..<right)
            let blank = MenuBarSpace(left: 48..<left, right: 48..<end)
            precondition(blank.panelTargets(hits: folded, fullscreen: true).right.lowerBound == 0)
            let tile = MenuBarSpace(left: 48..<left, right: 97..<end, hasCover: true)
            let moving = tile.lyricPlacement(at: 42, viewport: mode)
            precondition(moving.origin + moving.clip == 97)
            precondition(raw.panelTargets(hits: hits, fullscreen: false).right.lowerBound == hit)
        }
        precondition(LyricViewport.fullscreen(scanEnd: nil, scanWidth: 395, systemMenuVisible: true) == .menuVisible)
        precondition(LyricViewport.fullscreen(scanEnd: nil, scanWidth: 395, systemMenuVisible: false) == .menuHidden)
        precondition(LyricViewport.menuVisible.width(in: area, from: 1055, requested: 900,
                                                     iconStart: 1450, detectedEnd: nil) == 395)
        let cover = 56..<94
        // The same tile on a light, near-black and completely black menu bar.
        // In the last case only the inset 22pt artwork has a visible boundary.
        for background: UInt8 in [250, 8, 0] {
            var pixels = [UInt8](repeating: background, count: stride * height)
            func rightStart() -> Int {
                MenuBarSpace.measure(pixels: pixels, width: width, height: height, stride: stride,
                                     leftWidth: left, rightWidth: right).right.lowerBound
            }
            precondition(rightStart() == (background == 0 ? 48 : 13))
            for y in 2..<36 {
                for x in cover {
                    let i = y * stride + (width - right + x) * 4
                    let artwork = (64..<86).contains(x) && (8..<30).contains(y)
                    for c in 0..<3 { pixels[i + c] = artwork ? 175 : 0 }
                }
            }
            precondition(rightStart() + MenuBarSpace.lyricInset - cover.upperBound == 13)
            // Change the main island's edge without changing the detached cover.
            if background > 5 {
                for gap in [20, 16, 14, 10, 8] {
                    for y in 0..<height {
                        for x in 0..<(cover.lowerBound - gap) {
                            let i = y * stride + (width - right + x) * 4
                            for c in 0..<3 { pixels[i + c] = 0 }
                        }
                    }
                    precondition(rightStart() + MenuBarSpace.lyricInset - cover.upperBound == max(6, gap - 3))
                }
            }
            pixels = [UInt8](repeating: background, count: stride * height)
            precondition(rightStart() == (background == 0 ? 48 : 13))
        }
        // On a black menu bar the enlarged progress ring reaches into the
        // cover search area. The artwork itself moves 10pt, then stays there.
        func dragScan(shift: Int, menuVisible: Bool) -> MenuBarSpace {
            var pixels = [UInt8](repeating: 0, count: stride * height)
            for y in 0..<height {
                for x in 0..<right {
                    let radius = hypot(Double(x - (21 + shift / 2)), Double(y - (19 + shift / 2)))
                    let outer = 11.0 + Double(shift) / 4
                    let ring = radius <= outer && radius >= outer - 3
                    let art = (64 + shift..<86 + shift).contains(x) && (8..<30).contains(y)
                    let icon = menuVisible && (314..<329).contains(x) && (9..<28).contains(y)
                    if ring || art || icon {
                        pixels[y * stride + (width - right + x) * 4] = ring ? 145 : 210
                    }
                }
            }
            return checkCrop(pixels, width: width, height: height, stride: stride, left: left, right: right)
        }
        var dragAnchor = LyricAnchor()
        var dragPrevious: MenuBarSpace?
        for (step, shift) in [0, 5, 9, 10, 10, 10, 5, 0].enumerated() {
            let raw = dragScan(shift: shift, menuVisible: true)
            precondition(raw.hasCover && raw.right.lowerBound == 97 + shift)
            let hits = MenuBarSpace(left: 41..<left, right: 94..<right)
            let target = raw.trackingNook(hits)
            for tick in 0...42 {
                let time = Double(step) + Double(tick) / 120
                let boundary = target.lyricBoundary(interactiveEdge: 94)
                dragAnchor.update(target, at: time, animated: dragPrevious != nil, boundary: boundary)
                dragPrevious = target
            }
            precondition(!dragAnchor.isMoving && dragAnchor.position == CGFloat(97 + shift))
            precondition(dragPrevious?.right.upperBound == 314)
        }
        // Fold the music wings without quitting NotchNook. Help ends 29pt from the notch.
        let folded = measure([314..<329], leftEdge: 0, rightEdge: 0, menu: 29)
        precondition(folded.left == 3..<29 && folded.right == 13..<314)
        precondition(MenuBarSpace.interactiveRange(width: right) { _ in false } == 13..<right)
        precondition(folded.spectrumSize(regularWidth: 68, compactWidth: 18) == .compact)
        let tight = measure([], leftEdge: 0, rightEdge: 0, menu: 25)
        precondition(tight.spectrumSize(regularWidth: 68, compactWidth: 18) == nil)
        let plain = MenuBarSpace.interactiveRange(width: right) { $0 < 41 }
        precondition(plain == 41..<right)
        let separated = MenuBarSpace.interactiveRange(width: right) { $0 < 41 || cover.contains($0) }
        precondition(separated == 94..<right)
        precondition(MenuBarSpace.interactiveRange(width: right) { $0 < 180 } == 180..<right)
        // A black background: the scanner sees only the default gap.
        let black = MenuBarSpace(left: 48..<300, right: 48..<314)
        var blackLyrics = LyricAnchor()
        var previous = black
        for (index, edge) in [41, 44, 76, 13, 41].enumerated() {
            let hits = MenuBarSpace(left: edge..<left, right: edge..<right)
            let target = black.trackingNook(hits)
            let safeEdge = edge == 13 ? 0 : max(edge, 48)
            precondition(target.left == (edge == 13 ? 0 : edge)..<300 && target.right == safeEdge..<314)
            for frame in 0...60 {
                blackLyrics.update(target, at: Double(index) + Double(frame) / 120, animated: true)
                previous = target.moving(from: previous, minimumLeft: 80, minimumRight: 44, elapsed: 1.0 / 120)
            }
            precondition(blackLyrics.position == CGFloat(safeEdge))
            precondition(previous.left == target.left && previous.leftOffset == 0)
        }
        // A track change moves the left hit region even with identical pixels
        // and no change to the lyric edge. Test both sides of the 48pt fallback.
        for (scan, base) in [(black, 41), (MenuBarSpace(left: 43..<300, right: 48..<314), 43)] {
            func trackTarget(_ edge: Int, _ lyric: Int = 48) -> MenuBarSpace {
                scan.trackingNook(MenuBarSpace(left: edge..<left, right: lyric..<right))
            }
            let rest = trackTarget(base)
            precondition(trackTarget(base, 97).left == rest.left)
            for hz in [60, 120] {
                var wave = rest
                let gap = rest.spectrumGap(span: 67.42)
                for shift in [3, 9, 0] {
                    let target = trackTarget(base + shift)
                    precondition(target.right == rest.right && target.left.upperBound == 300)
                    for tick in 0..<hz / 4 {
                        wave = target.moving(from: wave, minimumLeft: 24, minimumRight: 44,
                                             elapsed: 1 / Double(hz))
                        if shift == 3 && tick == 0 {
                            let first = wave.spectrumGap(span: 67.42)
                            precondition(first > gap && first < gap + 3)
                        }
                    }
                    precondition(wave.spectrumGap(span: 67.42) == gap + CGFloat(shift))
                }
            }
            precondition(trackTarget(340).left.isEmpty)
        }
        let tile = MenuBarSpace(left: 48..<300, right: 97..<314, hasCover: true)
        let compact = MenuBarSpace(left: 13..<left, right: 13..<right)
        let onlyCover = MenuBarSpace(left: 3..<300, right: 97..<314, hasCover: true)
        precondition(onlyCover.trackingNook(compact).left == onlyCover.left)
        precondition(tile.trackingNook(compact).right == 97..<314)
        // The visible text and final bar, not the transparent window edges,
        // should be 7pt from the cutout with either menu style.
        let light = measure([314..<329], leftEdge: 0, rightEdge: 0)
        for scan in [light, black] {
            let target = scan.trackingNook(compact)
            precondition(target.left.upperBound == scan.left.upperBound)
            precondition(target.right.upperBound == scan.right.upperBound)
            precondition(target.spectrumGap(span: 67.42) == 7)
            let textGap = CGFloat(target.right.lowerBound + MenuBarSpace.lyricInset) - MenuBarSpace.inwardOffset
            precondition(textGap == 7)
        }
        precondition(black.trackingNook(nil).right.lowerBound == 48)
        precondition(tile.trackingNook(compact).right.lowerBound == 97)
        precondition(black.trackingNook(black).left.lowerBound == 48)
        // A short final menu title can leave a much wider gap on its far side.
        for fullscreen in [false, true] {
            for background in [0, 220] {
                for edge in [0, 41, 80] {
                    let hit = max(edge, MenuBarSpace.foldedGap)
                    let hits = MenuBarSpace(left: hit..<left, right: hit..<right)
                    for remaining in [16, 0, 100, 12, 100] {
                        let menu = edge + remaining
                        let scan = measure([], background: background, leftEdge: edge, rightEdge: edge,
                                           menu: menu, menuWidth: 42)
                        let target = scan.panelTargets(hits: hits, fullscreen: fullscreen)
                        let mode = target.spectrumSize(regularWidth: 68, compactWidth: 18)
                        precondition((mode != nil) == (remaining == 100),
                                     "background=\(background) edge=\(edge) menu=\(menu) scan=\(scan.left) target=\(target.left)")
                        if let mode { precondition(mode == .regular) }
                    }
                }
            }
        }
        // The visible rounded shell extends a few points beyond its hit area.
        for fullscreen in [false, true] {
            let hits = MenuBarSpace(left: 51..<390, right: 98..<395)
            let shell = MenuBarSpace(left: 58..<240, right: 98..<314, hasCover: true,
                                     leftInk: IndexSet(integersIn: 47..<56))
            let free = shell.panelTargets(hits: hits, fullscreen: fullscreen)
            precondition(free.left == 51..<240)
            var busy = MenuBarSpace(left: 170..<390, right: shell.right, leftInk: shell.leftInk)
            busy.leftInk.insert(integersIn: 72..<108)
            precondition(busy.panelTargets(hits: hits, fullscreen: fullscreen).left == 51..<72)
        }
        let narrow = folded.trackingNook(compact)
        precondition(narrow.spectrumSize(regularWidth: 68, compactWidth: 18) == .compact)
        precondition(narrow.spectrumGap(span: 17.6) == 5)
        // Use the same pointer coordinates, including a brief excursion into the enlarged edge.
        let leftArea = CGRect(x: 0, y: area.minY, width: 790, height: area.height)
        let resting = black.trackingNook(compact)
        let enlarged = measure([], leftEdge: 6, rightEdge: 6).trackingNook(compact)
        precondition(enlarged.left.lowerBound == 0 && enlarged.right.lowerBound == 0)
        for hz in [60, 120] {
            var hover = FoldedHover()
            let dt = 1 / Double(hz)
            let center = CGPoint(x: 900, y: area.maxY)
            hover.sample(center, left: leftArea, right: area)
            precondition(!hover.advance(folded: false, elapsed: dt, animated: true))
            let frames = Int(0.35 * Double(hz))
            for tick in 0..<frames {
                let old = hover.offset
                hover.advance(folded: true, elapsed: dt, animated: true)
                precondition(hover.offset >= old && hover.offset <= 6)
                if tick < frames - 1 { precondition(hover.offset > 0 && hover.offset < 6) }
                precondition(enlarged.spectrumGap(span: 67.42, hover: hover.offset) == 7 + hover.offset)
            }
            precondition(hover.offset == 6)
            hover.sample(CGPoint(x: area.minX + 3, y: area.midY), left: leftArea, right: area)
            precondition(!hover.advance(folded: true, elapsed: dt, animated: true))
            hover.sample(CGPoint(x: area.minX + 20, y: area.midY), left: leftArea, right: area)
            for tick in 0..<frames {
                let old = hover.offset
                hover.advance(folded: true, elapsed: dt, animated: true)
                precondition(hover.offset < old)
                if tick < frames - 1 { precondition(hover.offset > 0) }
            }
            precondition(hover.offset == 0 && resting.spectrumGap(span: 67.42, hover: hover.offset) == 7)
            hover.sample(center, left: leftArea, right: area)
            hover.advance(folded: true, elapsed: dt, animated: false)
            precondition(hover.offset == 6)
            hover.advance(folded: false, elapsed: dt, animated: true)
            precondition(hover.offset == 0)
        }
        // The same placement is used in all three modes. Only the width changes.
        let crowdedSpace = MenuBarSpace(left: 48..<70, right: 48..<80)
        let wide = MenuBarSpace(left: 90..<left, right: 110..<right)
        precondition(crowdedSpace.trackingNook(wide).right.isEmpty)
        let shared = black.trackingNook(MenuBarSpace(left: plain, right: plain))
        var anchorForWidth = LyricAnchor()
        anchorForWidth.update(shared, at: 0, animated: false)
        let origin = shared.lyricPlacement(at: anchorForWidth.position).origin
        let x = area.minX + origin - MenuBarSpace.inwardOffset
        precondition(x == 1055)
        precondition(MenuBarSpace.lyricWidth(in: area, from: x, requested: 900,
                                            iconStart: 1500, detectedEnd: area.midX) == 320)
        precondition(MenuBarSpace.lyricWidth(in: area, from: 1055, requested: 900,
                                            iconStart: 1400, detectedEnd: 1390) == 320)
        precondition(MenuBarSpace.lyricWidth(in: area, from: 1055, requested: 900,
                                            iconStart: 1350, detectedEnd: nil) == 237)
        precondition(tile.lyricBoundary(interactiveEdge: 41) == 97)
        for previous in [13, 40, 41, 48, 94, 150] {
            for edge in 13...150 {
                let withHint = MenuBarSpace.interactiveRange(width: right, previousEdge: previous) { $0 < edge }
                precondition(withHint.lowerBound == edge)
            }
            let detachedTile = MenuBarSpace.interactiveRange(width: right, previousEdge: previous) {
                $0 < 41 || cover.contains($0)
            }
            precondition(detachedTile == separated)
        }
        var returning = MenuBarSpace(left: plain, right: separated)
        for _ in 0..<24 {
            returning = MenuBarSpace(left: plain, right: plain).moving(from: returning, minimumLeft: 80, minimumRight: 44)
        }
        precondition(returning.right == plain)
        let icons = [314..<329, 351..<364, 382..<395]
        for shade in [220, 10] {
            precondition(measure([cover] + icons, background: shade).right == 97..<314)
            precondition(measure(icons, background: shade).right == 43..<314)
            precondition(measure([cover], background: shade).right == 97..<395)
            precondition(measure([], background: shade).right == 43..<395)
            // Hover expands both wings by 3pt, then restores their resting edges.
            for edge in [40, 41, 42, 43, 42, 41, 40, 46, 47, 48, 49] {
                let space = measure(icons, background: shade, leftEdge: edge, rightEdge: edge)
                precondition(space.left.lowerBound == edge + 3)
                precondition(space.right.lowerBound == edge + 3)
                precondition(MenuBarSpace.interactiveRange(width: right) { $0 < edge }.lowerBound == edge)
            }
            for edge in [52, 88, 152, 211] {
                let space = measure(icons, background: shade, leftEdge: edge, rightEdge: edge + 6, menu: 306)
                precondition(space.left == (edge + 3)..<306)
                precondition(space.right == (edge + 9)..<314)
            }
        }
        for x in [220, 260, 284] {
            let pill = x..<(x + 46)
            precondition(measure([cover, pill]).right == 97..<x)
            precondition(measure([pill]).right == 43..<x)
        }
        let crowded = (48..<395).map { $0..<$0 + 1 }.filter { $0.lowerBound.isMultiple(of: 12) }
        precondition(measure(crowded).right.count < 44)
        let closed = measure([])
        precondition(closed.spectrumSize(regularWidth: 68, compactWidth: 18) == .regular)
        var folding = LyricAnchor()
        folding.update(closed, at: 0, animated: false)
        folding.update(folded, at: 0.1, animated: true)
        folding.update(folded, at: 0.18, animated: true)
        folding.update(folded, at: 0.34, animated: true)
        precondition(folding.position == 13)
        folding.update(closed, at: 0.4, animated: true)
        folding.update(closed, at: 0.66, animated: true)
        precondition(folding.position == 43)
        let open = measure([], leftEdge: 138, rightEdge: 160)
        var displayed = open.moving(from: closed, minimumLeft: 80, minimumRight: 44)
        precondition(displayed.left.lowerBound > closed.left.lowerBound &&
                     displayed.left.lowerBound < closed.left.lowerBound + 12)
        precondition(displayed.right.lowerBound >= open.right.lowerBound - 5)
        for _ in 0..<18 { displayed = open.moving(from: displayed, minimumLeft: 80, minimumRight: 44) }
        precondition(displayed == open)
        let wider = MenuBarSpace(left: 58..<300, right: 58..<314)
        let rest = MenuBarSpace(left: 43..<300, right: 43..<314)
        var sampling = EdgeSampling()
        sampling.sampled(at: 0, previous: nil, current: rest)
        precondition(!sampling.due(at: 0.05) && sampling.due(at: 0.10))
        sampling.sampled(at: 0.10, previous: rest, current: wider)
        precondition(!sampling.due(at: 0.12) && sampling.due(at: 0.134))
        sampling.sampled(at: 0.30, previous: wider, current: wider)
        precondition(!sampling.due(at: 0.35) && sampling.due(at: 0.40))
        for hz in [60, 120] {
            var wave = rest
            var line = LyricAnchor()
            line.update(rest, at: 0, animated: false)
            line.update(wider, at: 0, animated: true)
            for tick in 1...hz / 4 {
                let before = wave.spectrumGap(span: 67.42)
                wave = wider.moving(from: wave, minimumLeft: 24, minimumRight: 44, elapsed: 1 / Double(hz))
                line.update(wider, at: Double(tick) / Double(hz), animated: true)
                let gap = wave.spectrumGap(span: 67.42)
                precondition(gap >= before && gap - before < 3)
                precondition(abs(gap - 7 - line.position) <= 0.21)
                if tick == 1 { precondition(gap - before < 1.6) }
            }
            precondition(wave == wider)
        }
        // A detached 38pt island appears while the 40pt main extension stays in place.
        let detached = measure([56..<94] + icons, leftEdge: 40, rightEdge: 40)
        let first = detached.moving(from: closed, minimumLeft: 80, minimumRight: 44)
        precondition(first.right.lowerBound + 10 > 94 && first.left == closed.left)
        // Sweep a growing island in 4pt increments as the neighbouring app menu moves.
        var moving = closed
        for edge in Swift.stride(from: 48, through: 180, by: 4) {
            let frame = measure(icons, leftEdge: edge, rightEdge: edge + 8, menu: 280)
            let prior = moving.spectrumGap(span: 67.42)
            moving = frame.moving(from: moving, minimumLeft: 80, minimumRight: 44)
            let nextGap = moving.spectrumGap(span: 67.42)
            precondition(nextGap > prior && nextGap - prior < 5 && moving.left.upperBound <= 280)
            precondition(moving.right.lowerBound + 10 > edge + 8 && moving.right.upperBound <= 314)
        }
        for _ in 0..<24 {
            let next = closed.moving(from: displayed, minimumLeft: 80, minimumRight: 44)
            precondition(next.left.lowerBound <= displayed.left.lowerBound)
            precondition(next.right.lowerBound <= displayed.right.lowerBound)
            displayed = next
        }
        precondition(displayed == closed)
        // Match the travel distance over the same elapsed time on 60 and 120 Hz displays.
        var at60 = open
        var at120 = open
        for _ in 0..<24 {
            at60 = closed.moving(from: at60, minimumLeft: 80, minimumRight: 44, elapsed: 1.0 / 60)
            for _ in 0..<2 {
                at120 = closed.moving(from: at120, minimumLeft: 80, minimumRight: 44, elapsed: 1.0 / 120)
            }
            precondition(abs(at60.right.lowerBound - at120.right.lowerBound) <= 3)
        }
        precondition(at60 == closed && at120 == closed)
        // A 4pt update from a 24Hz scan should still be moving on the fifth 120Hz tick.
        var small = closed
        let goal = MenuBarSpace(left: closed.left, right: (closed.right.lowerBound + 4)..<closed.right.upperBound)
        for _ in 0..<5 {
            let next = goal.moving(from: small, minimumLeft: 80, minimumRight: 44, elapsed: 1.0 / 120)
            let x = CGFloat(next.right.lowerBound) + next.rightOffset
            precondition(x > CGFloat(small.right.lowerBound) + small.rightOffset && x < CGFloat(goal.right.lowerBound))
            small = next
        }
        // Moving status icons change the width without resetting the anchor.
        var anchor = LyricAnchor()
        anchor.update(closed, at: 0, animated: false)
        for frame in 0...30 {
            let tile = MenuBarSpace(left: plain, right: (97 - frame % 3)..<(314 - frame), hasCover: true)
            let before = anchor.position
            anchor.update(tile, at: Double(frame) / 120, animated: true)
            precondition(anchor.destination == 97 && anchor.position >= before)
            if frame == 15 { precondition(anchor.position > 48 && anchor.position < 97) }
        }
        precondition(anchor.position == 97 && !anchor.isMoving)
        anchor.update(closed, at: 0.30, animated: true)
        anchor.update(detached, at: 0.36, animated: true)
        precondition(anchor.position == 97 && !anchor.isMoving)
        anchor.update(closed, at: 0.40, animated: true)
        anchor.update(closed, at: 0.46, animated: true)
        precondition(anchor.destination == 97)
        anchor.update(closed, at: 0.47, animated: true)
        precondition(anchor.destination == 43)
        anchor.update(closed, at: 0.54, animated: true)
        precondition(anchor.position > 48 && anchor.position < 97)
        anchor.update(closed, at: 0.63, animated: true)
        precondition(anchor.position == 43 && !anchor.isMoving)
        anchor.update(open, at: 1, animated: false)
        precondition(anchor.position == CGFloat(open.right.lowerBound))
        // Cross former preset thresholds without jumping to a wider slot.
        for delta in [4, 20, 23, 24, 31, 49, 55, 65] {
            anchor.update(closed, at: 2, animated: false)
            let edge = closed.right.lowerBound + delta
            let wider = MenuBarSpace(left: plain, right: edge..<314)
            anchor.update(wider, at: 2, animated: true)
            anchor.update(wider, at: 2.125, animated: true)
            precondition(anchor.position < CGFloat(edge))
            anchor.update(wider, at: 2.25, animated: true)
            precondition(anchor.position == CGFloat(edge) && !anchor.isMoving)
        }
        // A 24 Hz stream keeps changing during a fold. Don't wait for it to stop.
        for hz in [60, 120] {
            var lyric = LyricAnchor()
            var wave = MenuBarSpace(left: 80..<300, right: 80..<314)
            lyric.update(wave, at: 0, animated: false)
            for tick in 0...hz / 2 {
                let edge = max(40, 80 - (tick * 24 / hz + 1) * 5)
                let target = MenuBarSpace(left: edge..<300, right: edge..<314)
                let before = lyric.position
                let oldX = CGFloat(wave.left.lowerBound) + wave.leftOffset
                lyric.update(target, at: Double(tick) / Double(hz), animated: true, boundary: CGFloat(edge))
                wave = target.moving(from: wave, minimumLeft: 80, minimumRight: 44, elapsed: 1 / Double(hz))
                let newX = CGFloat(wave.left.lowerBound) + wave.leftOffset
                precondition(lyric.position >= CGFloat(edge) && newX >= CGFloat(edge))
                if tick >= hz / 10 && tick <= hz / 4 {
                    precondition(lyric.position < before && newX < oldX)
                }
            }
            precondition(lyric.position == 40 && !lyric.isMoving && wave.leftOffset == 0)
            // A hit may precede the cover pixels. Neither should teleport the line.
            for start in [40, 48] {
                for hitFirst in [false, true] {
                    let rest = MenuBarSpace(left: plain, right: start..<314)
                    lyric.update(rest, at: 0, animated: false)
                    var x = CGFloat(start)
                    for tick in 0...hz / 4 {
                        let target = hitFirst && tick < 2 ? MenuBarSpace(left: plain, right: 94..<314) : tile
                        let edge = CGFloat(target.right.lowerBound)
                        lyric.update(target, at: Double(tick) / Double(hz), animated: true, boundary: edge)
                        let frame = target.lyricPlacement(at: lyric.position)
                        precondition(frame.origin >= x && frame.origin - x < 13)
                        precondition(frame.origin + frame.clip >= edge)
                        if tick == 0 { precondition(frame.origin == CGFloat(start)) }
                        if tick == hz / 12 { precondition(frame.origin > CGFloat(start) && frame.origin < 97) }
                        x = frame.origin
                    }
                    precondition(lyric.position > 96.5)
                    lyric.update(tile, at: 0.35, animated: true, boundary: 97)
                    precondition(lyric.position == 97 && !lyric.isMoving)
                }
            }
            lyric.update(closed, at: 1.1, animated: false)
            precondition(!lyric.isMoving && lyric.position == 43)
        }
        // Desktop switches can report no menu, then moving boundaries, then another switch.
        var transition = DesktopTransition()
        transition.begin(at: 0, space: closed)
        precondition(!transition.finishIfStable(at: 0.1, space: nil))
        precondition(!transition.finishIfStable(at: 0.36, space: open))
        precondition(!transition.finishIfStable(at: 0.41, space: closed))
        transition.begin(at: 0.45, space: closed)
        precondition(!transition.finishIfStable(at: 0.7, space: detached))
        precondition(transition.finishIfStable(at: 0.89, space: detached))
        precondition(!transition.active && !transition.finishIfStable(at: 1, space: closed))
        transition.begin(at: 1, space: closed)
        precondition(transition.finishIfStable(at: 1.81, space: open))
        var expansion = NotchNookExpansion()
        func sample(height: CGFloat, time: Double) {
            expansion.update(hit: height >= 38 + expansion.probeDepth, at: time)
        }
        sample(height: 38, time: 0)
        sample(height: 88, time: 0.1)
        precondition(!expansion.expanded)
        sample(height: 300, time: 0.2)
        precondition(expansion.expanded)
        sample(height: 72, time: 0.5)
        sample(height: 38, time: 0.6)
        sample(height: 300, time: 0.65)
        precondition(expansion.expanded)
        sample(height: 38, time: 1.0)
        sample(height: 38, time: 1.12)
        precondition(!expansion.expanded)
        print("Menu bar layout checks passed")
    }
}
