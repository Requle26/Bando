import AppKit
import OSLog
import ScreenCaptureKit

// While Spaces animates, the menu bar can contain parts of both desktops.
// Keep the previous window frames until the new boundaries have settled.
struct DesktopTransition {
    private var started: CFTimeInterval?
    private var lastChange: CFTimeInterval = 0
    private var candidate: MenuBarSpace?
    var active: Bool { started != nil }

    mutating func begin(at time: CFTimeInterval, space: MenuBarSpace?) {
        started = time
        lastChange = time
        candidate = space
    }

    mutating func finishIfStable(at time: CFTimeInterval, space: MenuBarSpace?) -> Bool {
        guard let started else { return false }
        if candidate != space && !(candidate.flatMap { old in space.map { old.isClose(to: $0) } } ?? false) {
            candidate = space
            lastChange = time
        }
        // Bound the wait if the menu contains a continuously animating icon.
        guard time - started >= 0.8 || (time - started >= 0.40 && time - lastChange >= 0.10) else { return false }
        self = DesktopTransition()
        return true
    }
}

struct NotchNookExpansion {
    private(set) var expanded = false
    private var compactSince: CFTimeInterval?

    // A transient now-playing banner is only about 50pt taller than the menu bar.
    // Wait for the panel to finish retracting before bringing playback back.
    var probeDepth: CGFloat { expanded ? 8 : 64 }

    mutating func update(hit: Bool, at time: CFTimeInterval) {
        if hit {
            expanded = true
            compactSince = nil
        } else if expanded {
            let start = compactSince ?? time
            compactSince = start
            if time - start >= 0.10 {
                expanded = false
                compactSince = nil
            }
        }
    }
}

// Use display-link ticks, without another timer or a faster capture stream.
struct EdgeSampling {
    private var movingUntil: CFTimeInterval = 0
    private var next: CFTimeInterval = 0

    func due(at now: CFTimeInterval) -> Bool { now + 0.001 >= next }

    mutating func sampled(at now: CFTimeInterval, previous: MenuBarSpace?, current: MenuBarSpace) {
        if let previous, previous.left.lowerBound != current.left.lowerBound ||
            previous.right.lowerBound != current.right.lowerBound {
            movingUntil = now + 0.18
        }
        next = now + 1 / (now < movingUntil ? 30.0 : 10.0)
    }
}

private func panelRate(inward: Bool) -> CGFloat { inward ? 44 : 32 }

// Exact critically damped step. Keep velocity across scan updates, but discard
// momentum pointing away from a newly reversed target.
private func followEdge(_ start: CGFloat, toward end: CGFloat, velocity: inout CGFloat,
                        elapsed: CFTimeInterval, rate: CGFloat) -> CGFloat {
    let distance = start - end
    guard distance != 0 else {
        velocity = 0
        return end
    }
    let speed = distance * velocity < 0 ? velocity : 0
    let dt = max(0, elapsed)
    let decay = exp(-rate * dt)
    let change = (speed + rate * distance) * dt
    let remaining = (distance + change) * decay
    guard remaining * distance > 0 else {
        velocity = 0
        return end
    }
    velocity = (speed - rate * change) * decay
    return end + remaining
}

// The folded shell can grow inside the scanner's blind strip. Keep the
// pointer estimate separate from the measured edges so it cannot signal an unfold.
struct FoldedHover {
    static let travel: CGFloat = 6
    private var inside = false
    private static let duration: CFTimeInterval = 0.35
    private var progress: Double = 0
    private(set) var offset: CGFloat = 0

    mutating func sample(_ pointer: CGPoint, left: CGRect, right: CGRect) {
        let margin: CGFloat = inside ? Self.travel : 0
        inside = pointer.x >= left.maxX - margin && pointer.x <= right.minX + margin &&
            pointer.y >= right.minY - margin && pointer.y <= right.maxY
    }

    @discardableResult
    mutating func advance(folded: Bool, elapsed: CFTimeInterval, animated: @autoclosure () -> Bool) -> Bool {
        let target = folded && inside ? Self.travel : 0
        guard offset != target else { return false }
        let old = offset
        if folded && animated() {
            // Reverse along the same curve when the pointer leaves midway.
            let step = max(0, elapsed) / Self.duration
            progress += inside ? step : -step
            if progress >= 1 - 1e-9 { progress = 1 }
            if progress <= 1e-9 { progress = 0 }
        } else {
            progress = target == 0 ? 0 : 1
        }
        offset = Self.travel * progress * progress * (3 - 2 * progress)
        return offset != old
    }
}

// Only the NotchNook side selects a destination. Status icons can resize the
// lyric panel during a transition without restarting the animation.
struct LyricAnchor {
    private(set) var destination = MenuBarSpace.notchGap
    private(set) var position = CGFloat(MenuBarSpace.notchGap)
    private var velocity: CGFloat = 0
    private var lastTick: CFTimeInterval?
    private var started: CFTimeInterval?
    private var pending: (point: Int, since: CFTimeInterval)?

    var isMoving: Bool { started != nil || pending != nil }

    mutating func update(_ space: MenuBarSpace, at now: CFTimeInterval, animated: Bool, boundary: CGFloat = 0) {
        // Detection already includes the text inset and detached cover spacing.
        // Keep the measured displacement instead of rounding up to a wider slot.
        let next = space.right.lowerBound
        guard animated else {
            destination = next
            position = CGFloat(next)
            velocity = 0
            lastTick = nil
            started = nil
            pending = nil
            return
        }
        // A scaled hover can move the cover by just one or two points.
        let smallCoverShift = space.hasCover && abs(next - destination) <= 2
        if next == destination {
            pending = nil
        } else {
            // A continuous retraction is one event, even as its edge keeps moving.
            if pending?.point != next {
                let retracting = !smallCoverShift && next < destination && (pending?.point ?? destination) < destination
                pending = (next, retracting ? (pending?.since ?? now) : now)
            }
            let followingInward = started != nil && position > CGFloat(destination) && next < destination && !smallCoverShift
            if (next > destination && !smallCoverShift) || followingInward ||
                now - (pending?.since ?? now) >= 0.065 {
                if started == nil { lastTick = now }
                destination = next
                started = now
                pending = nil
            }
        }
        guard let started else { return }
        // Let the entire line slide behind a newly appearing cover.
        // Only the main shell needs a hard minimum on the window origin.
        let end = CGFloat(destination)
        if !space.hasCover && boundary <= CGFloat(MenuBarSpace.notchGap) {
            position = max(position, min(end, boundary - 5))
        }
        let inward = end < position
        position = followEdge(position, toward: end, velocity: &velocity,
                              elapsed: now - (lastTick ?? now), rate: panelRate(inward: inward))
        lastTick = now
        if now - started >= (inward ? 0.15 : 0.25) || position == end {
            position = end
            velocity = 0
            self.started = nil
        }
    }
}

// A revealed menu can look identical to a desktop scan. Retain the hidden
// menu observation for this Space, independently of the current clock pixels.
struct SpacePresentation {
    private var observedHiddenMenu = false

    mutating func resolve(fullscreen: Bool, clock: LyricViewport.ClockSample, scanEnd: Int?,
                          scanWidth: Int, systemMenuVisible: Bool) -> LyricViewport {
        if clock.visible == false { observedHiddenMenu = true }
        return .resolve(fullscreen: fullscreen || observedHiddenMenu, clock: clock,
                        scanEnd: scanEnd, scanWidth: scanWidth, systemMenuVisible: systemMenuVisible)
    }
}

// Only the outer end of a fullscreen line depends on menu visibility.
enum LyricViewport {
    case desktop, menuVisible, menuHidden

    // A fullscreen Space can report ordinary presentation options while
    // the camera strip remains reserved. The clock is independent of the
    // NotchNook artwork and of our own (excluded) status item.
    static func resolve(fullscreen: Bool, clock: ClockSample, scanEnd: Int?,
                        scanWidth: Int, systemMenuVisible: Bool) -> Self {
        if clock.visible == false { return .menuHidden }
        guard fullscreen || clock.blackBackground else { return .desktop }
        if clock.visible == true { return .menuVisible }
        return Self.fullscreen(scanEnd: scanEnd, scanWidth: scanWidth, systemMenuVisible: systemMenuVisible)
    }

    struct ClockSample: Equatable {
        var visible: Bool?
        var blackBackground = false
    }

    static func sampleClock(pixels: UnsafePointer<UInt8>, width: Int, height: Int,
                            stride: Int, firstRow: Int = 0) -> ClockSample {
        guard height >= 12, width >= 4 * height, stride >= width * 4 else { return ClockSample() }
        // Skip the privacy dot and corner. White clock glyphs on a black strip
        // indicate a revealed menu even when AppKit reports desktop options.
        let columns = (width - 4 * height)..<(width - height)
        var contrast = false
        var darkPixels = 0
        for y in [height * 2 / 5, height / 2, height * 3 / 5] {
            var low = 255, high = 0
            for x in columns {
                let i = (y - firstRow) * stride + x * 4
                let value = Int(max(pixels[i], pixels[i + 1], pixels[i + 2]))
                low = min(low, value)
                high = max(high, value)
                if value <= 12 { darkPixels += 1 }
            }
            if high - low >= 48 { contrast = true }
        }
        let total = columns.count * 3
        if contrast { return ClockSample(visible: true, blackBackground: darkPixels > total / 2) }
        return darkPixels == total ? ClockSample(visible: false, blackBackground: true) : ClockSample()
    }

    static func fullscreen(scanEnd: Int?, scanWidth: Int, systemMenuVisible: Bool) -> Self {
        // The status item's frame can outlive the actual menu. Prefer the
        // captured strip and fall back to AppKit without screen permission.
        let icons = scanEnd.map { $0 < scanWidth - 1 } ?? systemMenuVisible
        return icons ? .menuVisible : .menuHidden
    }

    func width(in area: CGRect, from start: CGFloat, requested: CGFloat,
               iconStart: CGFloat?, detectedEnd: CGFloat?) -> CGFloat {
        switch self {
        case .desktop:
            return MenuBarSpace.lyricWidth(in: area, from: start, requested: requested,
                                           iconStart: iconStart, detectedEnd: detectedEnd)
        case .menuVisible:
            let end = min(iconStart ?? area.maxX, detectedEnd ?? iconStart ?? area.midX)
            return min(requested, floor(end - start))
        case .menuHidden:
            return min(requested, floor(area.maxX - start))
        }
    }
}

// Both ranges run outwards from the corresponding edge of the physical notch.
struct MenuBarSpace: Equatable {
    static let notchGap = 48
    // Inner probe limit, not an extra margin when both wings are folded.
    static let foldedGap = 13
    static let minimumLyricWidth = 44
    static let regularLyricWidth: CGFloat = 320
    static let lyricInset = 10
    static let visibleGap: CGFloat = 7
    static let inwardOffset = CGFloat(lyricInset) - visibleGap
    let left: Range<Int>
    let right: Range<Int>
    var hasCover = false
    // The widest blank run may be beyond the last menu title. Keep glyph
    // columns until the independent hit test tells us where the wing ends.
    var leftInk = IndexSet()
    // Retain sub-point motion between display ticks. Detection stays on the pixel grid.
    var leftOffset: CGFloat = 0
    var rightOffset: CGFloat = 0
    var leftVelocity: CGFloat = 0
    var rightVelocity: CGFloat = 0

    enum SpectrumSize { case regular, compact }

    func spectrumSize(regularWidth: Int, compactWidth: Int) -> SpectrumSize? {
        if left.count >= regularWidth + 12 { return .regular }
        if left.lowerBound < Self.notchGap && left.count >= compactWidth + 6 { return .compact }
        return nil
    }

    func lyricBoundary(interactiveEdge: Int?) -> CGFloat {
        CGFloat(max(interactiveEdge ?? 0, hasCover ? right.lowerBound : 0))
    }

    // A detached hit can arrive before the pixel scanner identifies the artwork.
    // Keep its exclusion boundary separate from the animated window position.
    func lyricPlacement(at position: CGFloat, viewport: LyricViewport = .desktop) -> (origin: CGFloat, clip: CGFloat) {
        let edge = CGFloat(right.lowerBound)
        let shell = viewport != .desktop && edge > 0 ? CGFloat(Self.notchGap) : 0
        let origin = max(position, shell)
        if hasCover || right.lowerBound > Self.notchGap {
            return (origin, max(0, edge - origin))
        }
        return (origin, 0)
    }

    // Strip the scanner's inner margins before animating. A black menu bar can
    // return 48 on both sides even when the entire music widget is folded.
    func trackingNook(_ hits: Self?) -> Self {
        let leftEdge = left.lowerBound
        let rightEdge = right.lowerBound
        let clear = leftEdge == 3 && rightEdge == Self.foldedGap
        let ambiguous = (leftEdge == 3 || leftEdge == Self.foldedGap || leftEdge == Self.notchGap) &&
            (rightEdge == Self.foldedGap || rightEdge == Self.notchGap)
        let noWings = hits.map { $0.left.lowerBound <= Self.foldedGap &&
            $0.right.lowerBound == Self.foldedGap } ?? clear
        if !hasCover, ambiguous, noWings, !left.isEmpty, !right.isEmpty {
            return Self(left: 0..<left.upperBound, right: 0..<right.upperBound)
        }
        guard let hits else { return self }
        // On a black menu the 48pt scan fallback masks small changes in the
        // left wing. A positive hit gives its actual edge, even below 48pt.
        let hitLeft = hits.left.lowerBound
        let spectrumEdge: Int
        if hitLeft <= Self.foldedGap {
            spectrumEdge = leftEdge
        } else if leftEdge == Self.notchGap {
            spectrumEdge = hitLeft
        } else {
            spectrumEdge = max(leftEdge, hitLeft)
        }
        let lyricEdge = max(rightEdge, hits.right.lowerBound)
        return Self(left: min(spectrumEdge, left.upperBound)..<left.upperBound,
                    right: min(lyricEdge, right.upperBound)..<right.upperBound, hasCover: hasCover)
    }

    // The hit test locates the wing, but it cannot see application menu titles.
    // Keep the scan's outer limit even when the two regions overlap.
    func panelTargets(hits: Self?, fullscreen: Bool) -> Self {
        let tracked = trackingNook(hits)
        let folded = tracked.left.lowerBound == 0 && tracked.right.lowerBound == 0
        let wing = folded ? tracked.left : (hits?.left ?? tracked.left)
        // A rounded wing and its shadow can extend beyond the clickable
        // boundary. Only check for skipped titles outside the inner padding.
        // A folded notch has no wing, so retain the entire short menu probe.
        let hit = hits?.left.lowerBound ?? Self.foldedGap
        let probe = hit > Self.foldedGap ? hit + Int(Self.visibleGap) : Self.foldedGap
        let firstTitle = leftInk.integerGreaterThanOrEqualTo(probe)
        let menu = min(wing.upperBound, left.upperBound, firstTitle ?? left.upperBound)
        // If the scan jumped past a title and there is no hit test, use the
        // default shell inset to recover the free space before that title.
        let origin = hits == nil && firstTitle != nil ? Self.notchGap : wing.lowerBound
        let wave = min(origin, menu)..<menu
        let end = tracked.right.upperBound
        // The bright waveform ends inside the black shell in fullscreen.
        // Reserve the shell even if the clickable region temporarily shrinks.
        let minimum = fullscreen && !folded ? Self.notchGap : 0
        let edge = min(end, max(minimum, tracked.right.lowerBound))
        return Self(left: wave, right: edge..<end, hasCover: tracked.hasCover)
    }

    func spectrumGap(span: CGFloat, hover: CGFloat = 0) -> CGFloat {
        let padding = left.count - Int(ceil(span))
        let gap = CGFloat(left.lowerBound) + leftOffset + min(CGFloat(padding / 2), Self.visibleGap)
        guard hover > 0 else { return gap }
        // Keep at least 3pt clear of the app menu in compact mode.
        return max(gap, min(Self.visibleGap + hover, CGFloat(left.upperBound) - span - 3))
    }

    static func lyricWidth(in area: CGRect, from start: CGFloat, requested: CGFloat,
                           iconStart: CGFloat?, detectedEnd: CGFloat?) -> CGFloat {
        let end = lyricLimit(in: area, iconStart: iconStart, detectedEnd: detectedEnd)
        return min(requested, regularLyricWidth, floor(end - start))
    }

    // The system sharing pill is about 46pt wide and may be composited directly
    // into the menu bar. Hit testing then returns the entire bar, not the pill.
    static func lyricLimit(in area: CGRect, iconStart: CGFloat?, detectedEnd: CGFloat?) -> CGFloat {
        if let detectedEnd {
            return min(area.midX, detectedEnd, iconStart ?? area.maxX)
        }
        // Include the spacing between the pill and Bando's status item. The lyric
        // view adds its own 10pt inset before this limit.
        let sharingSlot = max(58, ceil(area.height * 1.5))
        guard let iconStart else { return area.midX - 2 * sharingSlot }
        return min(area.midX, iconStart - sharingSlot)
    }

    // A detached cover is separated from the main island by transparent padding.
    // Probe from outside in so that padding isn't mistaken for the outer edge.
    static func interactiveRange(width: Int, previousEdge: Int? = nil, hit: (Int) -> Bool) -> Range<Int> {
        guard width > notchGap else { return width..<width }
        let step = 16
        var outside = min(width, notchGap + 6 * step)
        while outside < width && hit(outside) { outside = min(width, outside + step) }
        while outside > foldedGap {
            var inside = max(foldedGap, outside - step)
            if hit(inside) {
                // Probe the outer strip first so a new detached tile cannot be
                // missed. Reuse the last boundary only inside this bracket.
                if let edge = previousEdge, edge > inside, edge <= outside,
                   (edge == outside || !hit(edge)), (edge - 1 == inside || hit(edge - 1)) {
                    return edge..<width
                }
                while outside - inside > 1 {
                    let middle = (inside + outside) / 2
                    if hit(middle) { inside = middle } else { outside = middle }
                }
                return outside..<width
            }
            outside = inside
        }
        return foldedGap..<width
    }

    func isClose(to other: Self) -> Bool {
        func close(_ a: Range<Int>, _ b: Range<Int>) -> Bool {
            abs(a.lowerBound - b.lowerBound) <= 1 && abs(a.upperBound - b.upperBound) <= 1
        }
        return leftInk == other.leftInk && hasCover == other.hasCover && close(left, other.left) && close(right, other.right)
    }

    // Move the bars over the entire distance. Occlusion is handled by the
    // spectrum layer, independently of the animated window position.
    func moving(from previous: Self, minimumLeft: Int, minimumRight: Int,
                elapsed: CFTimeInterval = 1.0 / 60) -> Self {
        func step(_ current: Range<Int>, _ offset: CGFloat, _ speed: CGFloat,
                  _ target: Range<Int>, _ minimum: Int, isSpectrum: Bool) -> (Range<Int>, CGFloat, CGFloat) {
            guard current.count >= minimum, target.count >= minimum else { return (target, 0, 0) }
            let end = CGFloat(target.lowerBound)
            let origin = CGFloat(current.lowerBound) + offset
            let start = min(isSpectrum ? origin : max(origin, end - 5), CGFloat(target.upperBound - minimum))
            var velocity = speed
            let next = followEdge(start, toward: end, velocity: &velocity, elapsed: elapsed,
                                  rate: panelRate(inward: end < start))
            guard abs(next - end) > 0.2 else { return (target, 0, 0) }
            let point = Int(next.rounded())
            return (point..<target.upperBound, next - CGFloat(point), velocity)
        }
        let (l, dx, vx) = step(previous.left, previous.leftOffset, previous.leftVelocity, left, minimumLeft, isSpectrum: true)
        let (r, dy, vy) = step(previous.right, previous.rightOffset, previous.rightVelocity, right, minimumRight, isSpectrum: false)
        return Self(left: l, right: r, hasCover: hasCover, leftOffset: dx, rightOffset: dy,
                    leftVelocity: vx, rightVelocity: vy)
    }

    // The detached media tile is roughly one menu-bar height wide. On a dark
    // menu bar its black shell blends in, leaving just the smaller artwork visible.
    private static func panelStartAfterCover(pixels: UnsafePointer<UInt8>, width: Int, height: Int,
                                             stride: Int, rightWidth: Int, firstRow: Int) -> Int? {
        // The detached tile moves closer to the camera on shorter menu bars.
        let start = min(notchGap, max(foldedGap, height))
        let limit = min(rightWidth, start + 3 * height)
        guard height >= 16, limit - start >= height else { return nil }
        let origin = width - rightWidth
        let rows = (height / 4)..<(height - height / 4)
        func brightness(_ x: Int, _ y: Int) -> Int {
            let i = (y - firstRow) * stride + (origin + x) * 4
            return Int(max(pixels[i], pixels[i + 1], pixels[i + 2]))
        }

        // Measure at the vertical center, away from the corners of both shapes.
        // Distances here are in points, including the padding inside the lyric view.
        func panelStart(cover: Range<Int>) -> Int {
            let fallbackGap = Int((CGFloat(height) * 0.42).rounded())
            let center = height / 2
            func isShell(_ x: Int) -> Bool {
                (center - 2...center + 2).filter { brightness(x, $0) < 5 }.count >= 4
            }
            var edge = cover.lowerBound
            while edge > 0 && !isShell(edge - 1) { edge -= 1 }
            let measured = cover.lowerBound - edge
            // A black background can hide the boundary between the two shells.
            let gap = edge > 0 && (6...height).contains(measured) ? measured : fallbackGap
            return min(rightWidth, cover.upperBound + max(6, gap - 3) - lyricInset)
        }

        // Look for the two tall sides of the rounded black shell. Requiring both
        // edges avoids treating a long dark gradient as an album cover.
        var entering: Int?
        var artworkStart: Int?
        var artworkEnd: Int?
        for x in start..<limit {
            var darkening = 0, lightening = 0, colored = 0
            for y in rows {
                let previous = brightness(x - 2, y)
                let current = brightness(x, y)
                if current < 12 && previous - current >= 5 { darkening += 1 }
                if previous < 12 && current - previous >= 5 { lightening += 1 }
                if current >= 12 { colored += 1 }
            }
            // A progress ring can end just inside the search strip. Its
            // trailing edge is not the beginning of a black cover shell.
            if darkening * 3 >= rows.count * 2, entering == nil,
               brightness(x - min(6, height / 5), height / 2) >= 5 {
                entering = x
            }
            if let entering, lightening * 3 >= rows.count * 2,
               (height * 4 / 5...height * 5 / 4).contains(x - entering) {
                return panelStart(cover: entering..<x)
            }
            if colored * 2 >= rows.count {
                // Ignore a short, isolated ring fragment before the artwork.
                // Keep small dark patches inside a single album image.
                if let first = artworkStart, let last = artworkEnd,
                   last - first + 1 < height * 2 / 5, x - last > height / 4 {
                    artworkStart = x
                } else if artworkStart == nil {
                    artworkStart = x
                }
                artworkEnd = x
            }
        }
        guard let first = artworkStart, let last = artworkEnd,
              first >= start + 3, first <= start + height, last + 3 < limit,
              (height * 2 / 5...height * 4 / 5).contains(last - first + 1) else { return nil }
        let center = (first + last + 1) / 2
        let leading = center - height / 2
        return panelStart(cover: leading..<(leading + height))
    }

    static func measure(pixels: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int,
                        leftWidth: Int, rightWidth: Int, firstRow: Int = 0) -> Self {
        // Work in points. Skip the camera area entirely and read the left strip in reverse.
        func scan(origin: Int, direction: Int, count: Int, from lowerBound: Int) -> Range<Int> {
            guard count > lowerBound else { return count..<count }
            var start = lowerBound
            var best = start..<start
            var bestLit = best
            var litColumns = 0
            func finish(at end: Int) {
                if end - start > best.count { best = start..<end }
                // Anchor lyrics before the first status icon, even when a wider
                // blank region exists on the far side of that icon.
                let anchored = direction == 1 && bestLit.count >= minimumLyricWidth
                if !anchored, end - start > bestLit.count, litColumns * 2 > end - start {
                    bestLit = start..<end
                }
                litColumns = 0
            }
            for distance in lowerBound..<count {
                let x = origin + direction * distance
                var edges = 0
                var litRows = 0
                for y in (height / 5)..<(height - height / 5) {
                    let i = (y - firstRow) * stride + x * 4
                    let j = i - direction * 4
                    let brightness = max(pixels[i], pixels[i + 1], pixels[i + 2])
                    if brightness > 3 { litRows += 1 }
                    // Also catch the edge of a black island on a dark gray menu bar.
                    let threshold = brightness < 32 ? 5 : 14
                    // Rounded and antialiased cover edges can span several pixels.
                    let k = i - direction * 12
                    // A wide icon or menu highlight can be uniform horizontally.
                    let above = (max(0, y - 1) - firstRow) * stride + x * 4
                    // Uniform backgrounds dominate the strip. An exact BGRA
                    // match lets us skip all nine channel differences.
                    let pixel = UnsafeRawPointer(pixels + i).loadUnaligned(as: UInt32.self)
                    if pixel == UnsafeRawPointer(pixels + j).loadUnaligned(as: UInt32.self),
                       pixel == UnsafeRawPointer(pixels + above).loadUnaligned(as: UInt32.self),
                       pixel == UnsafeRawPointer(pixels + k).loadUnaligned(as: UInt32.self) { continue }
                    if (0..<3).contains(where: { channel in
                        let value = Int(pixels[i + channel])
                        return abs(value - Int(pixels[j + channel])) >= threshold ||
                            abs(value - Int(pixels[above + channel])) >= 18 ||
                            abs(value - Int(pixels[k + channel])) >= threshold + 4
                    }) {
                        edges += 1
                    }
                    if edges >= 2 { break }
                }
                if edges >= 2 {
                    finish(at: distance)
                    start = distance + 1
                } else if litRows >= height / 3 {
                    litColumns += 1
                }
            }
            finish(at: count)
            // A wide, flat black NotchNook interior can itself look like a free gap.
            // Keep the regular edge-based result when the whole menu bar is black.
            return bestLit.count >= 16 ? bestLit : best
        }
        let start = panelStartAfterCover(pixels: pixels, width: width, height: height,
                                         stride: stride, rightWidth: rightWidth, firstRow: firstRow)
        // Only reclaim the inner strip when the menu background is visible
        // beside the camera. A solid black menu bar gives no reliable edge.
        func innerLimit(origin: Int, direction: Int, count: Int) -> Int {
            guard count >= foldedGap, height > 0 else { return notchGap }
            func isBlack(_ distance: Int) -> Bool {
                let i = (height / 2 - firstRow) * stride + (origin + direction * distance) * 4
                return max(pixels[i], pixels[i + 1], pixels[i + 2]) <= 3
            }
            if (3..<foldedGap).contains(where: isBlack) {
                // Start at the visible edge even when the wing ends inside 48pt.
                // Keep the conservative fallback if it blends into a black menu bar.
                return (foldedGap..<min(count, notchGap)).first { !isBlack($0) } ?? notchGap
            }
            return direction == 1 ? foldedGap : 3
        }
        let leftLimit = innerLimit(origin: leftWidth - 1, direction: -1, count: leftWidth)
        let rightLimit = innerLimit(origin: width - rightWidth, direction: 1, count: rightWidth)
        var right = scan(origin: width - rightWidth, direction: 1, count: rightWidth,
                         from: start ?? rightLimit)
        // The edge detector adds a few points for antialiasing. Don't count that
        // padding twice if the panel's inset already clears the cover.
        let aligned = start.map { right.lowerBound - $0 <= lyricInset } ?? false
        if let start, aligned { right = start..<right.upperBound }
        let left = scan(origin: leftWidth - 1, direction: -1, count: leftWidth, from: leftLimit)
        // Include the blind strip on black fullscreen menus. Vertical contrast
        // distinguishes text from the solid vertical edge of the black shell.
        var ink = IndexSet()
        if height >= 12, left.lowerBound > foldedGap {
            for distance in foldedGap..<left.lowerBound {
                let column = (leftWidth - 1 - distance) * 4
                let top = (height / 5 - firstRow) * stride + column
                for y in (height / 5 + 1)..<(height - height / 5) {
                    let i = (y - firstRow) * stride + column
                    if abs(Int(pixels[i]) - Int(pixels[top])) >= 32 ||
                        abs(Int(pixels[i + 1]) - Int(pixels[top + 1])) >= 32 ||
                        abs(Int(pixels[i + 2]) - Int(pixels[top + 2])) >= 32 {
                        ink.insert(distance)
                        break
                    }
                }
            }
        }
        return Self(left: left, right: right, hasCover: aligned, leftInk: ink)
    }
}

final class MenuBarMonitor: NSObject, SCStreamDelegate {
    private static let scanRate: CMTimeScale = 24
    private let logger = Logger(subsystem: "local.bando.preview", category: "placement")
    struct Region: Equatable {
        let displayID: CGDirectDisplayID
        let menuRect: CGRect
        // The edge detector uses the middle 60% plus the preceding row.
        // Keep original menu coordinates for the clock and cover heuristics.
        var menuHeight: Int { Int(menuRect.height) }
        var firstRow: Int { max(0, menuHeight / 5 - 1) }
        var rect: CGRect {
            CGRect(x: menuRect.minX, y: menuRect.minY + CGFloat(firstRow), width: menuRect.width,
                   height: CGFloat(menuHeight - menuHeight / 5 - firstRow))
        }
        let leftWidth: Int
        let rightWidth: Int
        let scanWidth: Int
    }

    private var output: StripOutput?
    private var region: Region?
    private var retryAfter: CFTimeInterval = 0
    private var firstFrameDeadline: CFTimeInterval?
    private var stream: SCStream?
    private var setup: Task<Void, Never>?
    private let queue = DispatchQueue(label: "local.bando.menu.space", qos: .utility)
    private(set) var space: MenuBarSpace?
    private(set) var clock = LyricViewport.ClockSample()

    var onUserStop: (() -> Void)?

    func watch(_ target: Region?) {
        let now = CACurrentMediaTime()
        // A successful startCapture can still leave us without a usable frame.
        // Static menu bars may stop delivering frames after the first valid one.
        let stalled = firstFrameDeadline.map { now >= $0 } ?? false
        guard region != target || stalled || (target != nil && stream == nil && setup == nil &&
                                               now >= retryAfter) else { return }
        firstFrameDeadline = nil
        setup?.cancel()
        setup = nil
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        output = nil
        space = nil
        clock = LyricViewport.ClockSample()
        region = target
        guard let target else { return }
        retryAfter = CACurrentMediaTime() + 3
        guard CGPreflightScreenCaptureAccess() else { return }
        setup = Task { @MainActor [weak self] in
            defer { if !Task.isCancelled { self?.setup = nil } }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard !Task.isCancelled, let self,
                      let display = content.displays.first(where: { $0.displayID == target.displayID }),
                      let app = content.applications.first(where: { $0.processID == getpid() }) else { return }
                // Exclude our own waveform and lyrics to avoid a feedback loop.
                let filter = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: [])
                filter.includeMenuBar = true
                let config = SCStreamConfiguration()
                config.sourceRect = target.rect
                config.width = Int(target.rect.width)
                config.height = Int(target.rect.height)
                // The playback display link interpolates movement between measurements.
                config.minimumFrameInterval = CMTime(value: 1, timescale: Self.scanRate)
                config.queueDepth = 3
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.showsCursor = false
                config.capturesAudio = false
                let stream = SCStream(filter: filter, configuration: config, delegate: self)
                let output = StripOutput(region: target) { [weak self] stream, space, clock in
                    guard let self, self.stream === stream else { return }
                    if self.space == nil {
                        self.logger.notice("Menu bar detection active (max \(Self.scanRate, privacy: .public) Hz)")
                    }
                    self.firstFrameDeadline = nil
                    self.space = space
                    self.clock = clock
                }
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: self.queue)
                self.output = output
                self.stream = stream
                try await stream.startCapture()
                if Task.isCancelled {
                    try? await stream.stopCapture()
                } else if self.stream === stream, self.space == nil {
                    self.firstFrameDeadline = CACurrentMediaTime() + 5
                }
            } catch {
                if !Task.isCancelled { self?.stream = nil }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, stream === self.stream else { return }
            self.stream = nil
            self.firstFrameDeadline = nil
            self.space = nil
            self.clock = LyricViewport.ClockSample()
            if (error as NSError).code == SCStreamError.Code.userStopped.rawValue {
                self.onUserStop?()
            }
        }
    }
}

private final class StripOutput: NSObject, SCStreamOutput {
    let region: MenuBarMonitor.Region
    let deliver: (SCStream, MenuBarSpace, LyricViewport.ClockSample) -> Void
    // Accessed only on the stream's serial output queue.
    private var lastDelivered: MenuBarSpace?
    private var lastClock: LyricViewport.ClockSample?

    init(region: MenuBarMonitor.Region, deliver: @escaping (SCStream, MenuBarSpace, LyricViewport.ClockSample) -> Void) {
        self.region = region
        self.deliver = deliver
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        // Read just the status, without bridging all attachments on every frame.
        guard let frames = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              let frame = (frames as NSArray).firstObject as? NSDictionary,
              frame[SCStreamFrameInfo.status.rawValue] as? Int == SCFrameStatus.complete.rawValue,
              let buffer = sampleBuffer.imageBuffer,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard height > 0, height == Int(region.rect.height), stride >= width * 4, width == Int(region.rect.width),
              width >= region.scanWidth, region.scanWidth >= region.leftWidth + region.rightWidth else { return }
        let clock = LyricViewport.sampleClock(pixels: base.assumingMemoryBound(to: UInt8.self),
                                              width: width, height: region.menuHeight, stride: stride,
                                              firstRow: region.firstRow)
        let space = MenuBarSpace.measure(pixels: base.assumingMemoryBound(to: UInt8.self),
                                         width: region.scanWidth, height: region.menuHeight, stride: stride,
                                         leftWidth: region.leftWidth, rightWidth: region.rightWidth,
                                         firstRow: region.firstRow)
        // A slow hover can advance only one point per frame on both sides.
        if clock == lastClock, let lastDelivered, lastDelivered.left == space.left,
           lastDelivered.right.lowerBound == space.right.lowerBound,
           lastDelivered.isClose(to: space) { return }
        lastDelivered = space
        lastClock = clock
        DispatchQueue.main.async { [deliver] in deliver(stream, space, clock) }
    }
}
