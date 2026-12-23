// Run with swiftc Sources/Bando/MenuBarSpace.swift Tests/MenuBarSpaceTests.swift -o .build/menu-tests && .build/menu-tests
import Foundation

@main
struct MenuBarSpaceTests {
    static func main() {
        let left = 390, right = 395, height = 38
        let width = left + 220 + right
        let stride = width * 4 + 20
        func measure(_ obstacles: [Range<Int>], background: Int = 220,
                     leftEdge: Int = 40, rightEdge: Int = 40, menu: Int = 390) -> MenuBarSpace {
            var pixels = [UInt8](repeating: 0, count: stride * height)
            for y in 0..<height {
                for x in 0..<width {
                    let isLeft = x < left
                    let distance = isLeft ? left - x - 1 : x - (width - right)
                    guard distance >= (isLeft ? leftEdge : rightEdge) else { continue }
                    let occupied = isLeft ? distance >= menu : obstacles.contains { $0.contains(distance) }
                    let shade = occupied && (9..<28).contains(y) ? 255 - background : background + distance / 40
                    pixels[y * stride + x * 4] = UInt8(shade)
                }
            }
            return MenuBarSpace.measure(pixels: pixels, width: width, height: height, stride: stride,
                                        leftWidth: left, rightWidth: right)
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
                return MenuBarSpace.measure(pixels: pixels, width: screenWidth, height: h,
                                            stride: rowBytes, leftWidth: side, rightWidth: side)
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
        func limit(_ icon: CGFloat?, _ detected: CGFloat?) -> CGFloat {
            MenuBarSpace.lyricLimit(in: area, iconStart: icon, detectedEnd: detected)
        }
        precondition(limit(1348, nil) == 1290)
        precondition(limit(1308, nil) == 1250)
        precondition(limit(nil, nil) == 1289)
        precondition(limit(1348, 1288) == 1288)
        precondition(limit(1348, 1405) == 1348)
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
        precondition(displayed.left.lowerBound >= open.left.lowerBound - 5)
        precondition(displayed.right.lowerBound >= open.right.lowerBound - 5)
        for _ in 0..<5 { displayed = open.moving(from: displayed, minimumLeft: 80, minimumRight: 44) }
        precondition(displayed == open)
        // A detached 38pt island appears while the 40pt main extension stays in place.
        let detached = measure([56..<94] + icons, leftEdge: 40, rightEdge: 40)
        let first = detached.moving(from: closed, minimumLeft: 80, minimumRight: 44)
        precondition(first.right.lowerBound + 10 > 94 && first.left == closed.left)
        // Sweep a growing island in 4pt increments as the neighbouring app menu moves.
        var moving = closed
        for edge in Swift.stride(from: 48, through: 180, by: 4) {
            let frame = measure(icons, leftEdge: edge, rightEdge: edge + 8, menu: 280)
            moving = frame.moving(from: moving, minimumLeft: 80, minimumRight: 44)
            precondition(moving.left.lowerBound + 6 > edge && moving.left.upperBound <= 280)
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
