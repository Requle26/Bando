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

// Only the NotchNook side selects a destination. Status icons can resize the
// lyric panel during a transition without restarting the animation.
struct LyricAnchor {
    private(set) var destination = MenuBarSpace.notchGap
    private(set) var position = CGFloat(MenuBarSpace.notchGap)
    private var origin = CGFloat(MenuBarSpace.notchGap)
    private var started: CFTimeInterval?
    private var pending: (point: Int, since: CFTimeInterval)?

    var isMoving: Bool { started != nil || pending != nil }

    mutating func update(_ space: MenuBarSpace, at now: CFTimeInterval, animated: Bool) {
        // Detection already includes the text inset and detached cover spacing.
        // Keep the measured displacement instead of rounding up to a wider slot.
        let next = space.right.lowerBound
        guard animated else {
            destination = next
            position = CGFloat(next)
            started = nil
            pending = nil
            return
        }
        // A scaled hover can move the cover by just one or two points.
        let smallCoverShift = space.hasCover && abs(next - destination) <= 2
        if next == destination {
            pending = nil
        } else {
            if pending?.point != next { pending = (next, now) }
            // Filter transient cover jitter, but accept a sustained small displacement.
            if (next > destination && !smallCoverShift) || now - (pending?.since ?? now) >= 0.065 {
                origin = position
                destination = next
                started = now
                pending = nil
            }
        }
        guard let started else { return }
        let duration = CGFloat(destination) < origin ? 0.15 : 0.25
        let t = min(1, max(0, (now - started) / duration))
        let progress = 1 - pow(1 - t, 3)
        position = origin + (CGFloat(destination) - origin) * progress
        if t >= 1 { self.started = nil }
    }
}

// Both ranges run outwards from the corresponding edge of the physical notch.
struct MenuBarSpace: Equatable {
    static let notchGap = 48
    // The lyric frame subtracts 3pt, leaving the usual 10pt panel gap.
    static let foldedGap = 13
    static let minimumLyricWidth = 44
    static let lyricInset = 10
    let left: Range<Int>
    let right: Range<Int>
    var hasCover = false
    // Retain sub-point motion between display ticks. Detection stays on the pixel grid.
    var leftOffset: CGFloat = 0
    var rightOffset: CGFloat = 0

    enum SpectrumSize { case regular, compact }

    func spectrumSize(regularWidth: Int, compactWidth: Int) -> SpectrumSize? {
        if left.count >= regularWidth + 12 { return .regular }
        if left.lowerBound < Self.notchGap && left.count >= compactWidth + 6 { return .compact }
        return nil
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
    static func interactiveRange(width: Int, hit: (Int) -> Bool) -> Range<Int> {
        guard width > notchGap else { return width..<width }
        let step = 16
        var outside = min(width, notchGap + 6 * step)
        while outside < width && hit(outside) { outside = min(width, outside + step) }
        while outside > foldedGap {
            var inside = max(foldedGap, outside - step)
            if hit(inside) {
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
        return hasCover == other.hasCover && close(left, other.left) && close(right, other.right)
    }

    // Spend only part of the panels' transparent inset on outward easing. A sudden
    // expansion must move the visible content past the new edge on the first frame.
    func moving(from previous: Self, minimumLeft: Int, minimumRight: Int,
                elapsed: CFTimeInterval = 1.0 / 60) -> Self {
        func step(_ current: Range<Int>, _ offset: CGFloat, _ target: Range<Int>,
                  _ minimum: Int) -> (Range<Int>, CGFloat) {
            guard current.count >= minimum, target.count >= minimum else { return (target, 0) }
            let start = CGFloat(current.lowerBound) + offset
            let end = CGFloat(target.lowerBound)
            let remaining = pow(end > start ? 0.55 : 0.75, max(0, elapsed) * 60)
            let eased = end + (start - end) * remaining
            let next = min(max(eased, end - 5), CGFloat(target.upperBound - minimum))
            guard abs(next - end) > 0.4 else { return (target, 0) }
            let point = Int(next.rounded())
            return (point..<target.upperBound, next - CGFloat(point))
        }
        let (l, dx) = step(previous.left, previous.leftOffset, left, minimumLeft)
        let (r, dy) = step(previous.right, previous.rightOffset, right, minimumRight)
        return Self(left: l, right: r, hasCover: hasCover, leftOffset: dx, rightOffset: dy)
    }

    // The detached media tile is roughly one menu-bar height wide. On a dark
    // menu bar its black shell blends in, leaving just the smaller artwork visible.
    private static func panelStartAfterCover(pixels: UnsafePointer<UInt8>, width: Int, height: Int,
                                             stride: Int, rightWidth: Int) -> Int? {
        // The detached tile moves closer to the camera on shorter menu bars.
        let start = min(notchGap, max(foldedGap, height))
        let limit = min(rightWidth, start + 3 * height)
        guard height >= 16, limit - start >= height else { return nil }
        let origin = width - rightWidth
        let rows = (height / 4)..<(height - height / 4)
        func brightness(_ x: Int, _ y: Int) -> Int {
            let i = y * stride + (origin + x) * 4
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
            if darkening * 3 >= rows.count * 2, entering == nil { entering = x }
            if let entering, lightening * 3 >= rows.count * 2,
               (height * 4 / 5...height * 5 / 4).contains(x - entering) {
                return panelStart(cover: entering..<x)
            }
            if colored * 2 >= rows.count {
                if artworkStart == nil { artworkStart = x }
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
                        leftWidth: Int, rightWidth: Int) -> Self {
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
                    let i = y * stride + x * 4
                    let j = i - direction * 4
                    let brightness = max(pixels[i], pixels[i + 1], pixels[i + 2])
                    if brightness > 3 { litRows += 1 }
                    // Also catch the edge of a black island on a dark gray menu bar.
                    let threshold = brightness < 32 ? 5 : 14
                    // Rounded and antialiased cover edges can span several pixels.
                    let k = i - direction * 12
                    // A wide icon or menu highlight can be uniform horizontally.
                    let above = max(0, y - 1) * stride + x * 4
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
                                         stride: stride, rightWidth: rightWidth)
        // Only reclaim the inner strip when the menu background is visible
        // beside the camera. A solid black menu bar gives no reliable edge.
        func innerLimit(origin: Int, direction: Int, count: Int) -> Int {
            guard count >= foldedGap, height > 0 else { return notchGap }
            func isBlack(_ distance: Int) -> Bool {
                let i = (height / 2) * stride + (origin + direction * distance) * 4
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
        return Self(left: scan(origin: leftWidth - 1, direction: -1, count: leftWidth, from: leftLimit),
                    right: right, hasCover: aligned)
    }
}

final class MenuBarMonitor: NSObject, SCStreamDelegate {
    private static let scanRate: CMTimeScale = 24
    private let logger = Logger(subsystem: "local.bando.preview", category: "placement")
    struct Region: Equatable {
        let displayID: CGDirectDisplayID
        let rect: CGRect
        let leftWidth: Int
        let rightWidth: Int
    }

    private var output: StripOutput?
    private var region: Region?
    private var retryAfter: CFTimeInterval = 0
    private var stream: SCStream?
    private var setup: Task<Void, Never>?
    private let queue = DispatchQueue(label: "local.bando.menu.space", qos: .utility)
    private(set) var space: MenuBarSpace?

    var onUserStop: (() -> Void)?

    func watch(_ target: Region?) {
        guard region != target || (target != nil && stream == nil && setup == nil &&
                                    CACurrentMediaTime() >= retryAfter) else { return }
        setup?.cancel()
        setup = nil
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        output = nil
        space = nil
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
                let output = StripOutput(region: target) { [weak self] stream, space in
                    guard let self, self.stream === stream else { return }
                    if self.space == nil {
                        self.logger.notice("Menu bar detection active (max \(Self.scanRate, privacy: .public) Hz)")
                    }
                    self.space = space
                }
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: self.queue)
                self.output = output
                self.stream = stream
                try await stream.startCapture()
                if Task.isCancelled { try? await stream.stopCapture() }
            } catch {
                if !Task.isCancelled { self?.stream = nil }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, stream === self.stream else { return }
            self.stream = nil
            self.space = nil
            if (error as NSError).code == SCStreamError.Code.userStopped.rawValue {
                self.onUserStop?()
            }
        }
    }
}

private final class StripOutput: NSObject, SCStreamOutput {
    let region: MenuBarMonitor.Region
    let deliver: (SCStream, MenuBarSpace) -> Void
    // Accessed only on the stream's serial output queue.
    private var lastDelivered: MenuBarSpace?

    init(region: MenuBarMonitor.Region, deliver: @escaping (SCStream, MenuBarSpace) -> Void) {
        self.region = region
        self.deliver = deliver
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard let frames = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              frames.first?[.status] as? Int == SCFrameStatus.complete.rawValue,
              let buffer = sampleBuffer.imageBuffer,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard height > 0, stride >= width * 4, width == Int(region.rect.width),
              width >= region.leftWidth + region.rightWidth else { return }
        let space = MenuBarSpace.measure(pixels: base.assumingMemoryBound(to: UInt8.self),
                                         width: width, height: height, stride: stride,
                                         leftWidth: region.leftWidth, rightWidth: region.rightWidth)
        // A slow hover can advance only one point per frame on both sides.
        if let lastDelivered, lastDelivered.left.lowerBound == space.left.lowerBound,
           lastDelivered.right.lowerBound == space.right.lowerBound,
           lastDelivered.isClose(to: space) { return }
        lastDelivered = space
        DispatchQueue.main.async { [deliver] in deliver(stream, space) }
    }
}
