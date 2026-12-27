import AppKit
import QuartzCore

final class MusicPlaybackObserver {
    var onPlaybackChange: (() -> Void)?
    var onTimelineReset: (() -> Void)?
    var onTrackChange: (() -> Void)?

    private static let musicBundleID = "com.apple.Music"
    private static let lyricsCacheLimit = 32
    // Start the scroll slightly ahead of the lyric timestamp.
    private static let lyricLeadTime: CFTimeInterval = 0.70
    private static let script = """
        with timeout of 3 seconds
            try
                tell application id "com.apple.Music"
                    if player state is not playing then return "idle"
                    set playingTrack to current track
                    set trackFields to {(duration of playingTrack as text), ¬
                        (name of playingTrack as text), (artist of playingTrack as text), (album of playingTrack as text), ¬
                        (track number of playingTrack as text), (disc number of playingTrack as text)}
                    set playbackFields to {(player position as text)} & trackFields
                    set AppleScript's text item delimiters to ASCII character 30
                    return playbackFields as text
                end tell
            on error number errorNumber
                if errorNumber is -1743 then return "denied"
                return "error"
            end try
        end timeout
        """
    private let queue = DispatchQueue(label: "local.bando.music.playback")
    private var snapshot: Snapshot?
    private var requestPending = false
    private var nextRequest: CFTimeInterval = 0
    private var musicPID: pid_t?
    private var lyricsTrack: MusicTrack?
    private var trackCredits: String?
    private var lyrics: SyncedLyrics?
    private var recentLyrics: [(track: MusicTrack, lyrics: SyncedLyrics)] = []
    private var lyricsRequest: Task<Void, Never>?
    private var nextLyricsRequest: CFTimeInterval = 0

    private var playerObserver: NSObjectProtocol?
    private var refreshPending = false
    private var trackNoticeTime: CFTimeInterval?
    private var awaitingTrack: Bool { trackNoticeTime != nil }
    private var nextPositionCheck: CFTimeInterval = 0
    private var positionPending = false
    private var missedReading = false
    private var permissionDenied = false
    private var idleSince: CFTimeInterval?
    private var receivesNotifications = false

    func startObservingPlayerChanges() {
        guard playerObserver == nil else { return }
        playerObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main
        ) { [weak self] notification in
            guard let self, self.musicPID != nil else { return }
            self.receivesNotifications = true
            // Clear the old line before the asynchronous metadata query returns.
            if let previous = self.lyricsTrack,
               Self.announcesNewTrack(notification.userInfo, previous: previous) {
                self.trackNoticeTime = CACurrentMediaTime()
                self.onTimelineReset?()
            }
            if self.requestPending {
                self.refreshPending = true
            } else if !self.permissionDenied {
                // Skip the polling delay, but preserve the longer permission-denied backoff.
                self.nextRequest = 0
                self.refresh()
            }
        }
    }

    // Keep polling as a fallback when Music doesn't post a notification.
    func refresh() {
        let runningPID = NSRunningApplication.runningApplications(withBundleIdentifier: Self.musicBundleID)
            .first?.processIdentifier
        if runningPID != musicPID {
            musicPID = runningPID
            trackNoticeTime = nil
            missedReading = false
            permissionDenied = false
            receivesNotifications = false
            idleSince = nil
            let wasPlaying = isPlaying
            snapshot = nil
            nextRequest = 0
            if wasPlaying { onPlaybackChange?() }
        }
        guard let runningPID, !requestPending, CACurrentMediaTime() >= nextRequest else { return }
        requestPending = true
        queue.async { [weak self] in
            // Preserve the script fallback for authorization and nonstandard Music replies.
            let result = Self.playbackFields(pid: runningPID) ?? Self.readPlayback()
            let timestamp = CACurrentMediaTime()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.requestPending = false
                let refreshAgain = self.refreshPending
                self.refreshPending = false
                guard self.musicPID == runningPID else { return }
                if refreshAgain && self.awaitingTrack && result != "denied" {
                    // This query started before the track notification.
                    self.nextRequest = 0
                    self.refresh()
                    return
                }
                let snapshot = Snapshot(reply: result, timestamp: timestamp)
                self.permissionDenied = result == "denied"
                // Music can announce the next track just before its scripting
                // interface switches. Do not paint the stale reply again.
                if let notice = self.trackNoticeTime, timestamp - notice < 0.5,
                   let snapshot, snapshot.track == self.lyricsTrack {
                    self.nextRequest = timestamp + 0.08
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                        guard let self, self.trackNoticeTime == notice, self.musicPID == runningPID else { return }
                        self.refresh()
                    }
                    return
                }
                // Keep a good position through one failed query. Explicit pauses take effect immediately.
                if snapshot == nil, result != "idle", !self.permissionDenied, self.isPlaying, !self.missedReading {
                    self.missedReading = true
                    self.nextRequest = 0
                    return
                }
                self.missedReading = false
                if result == "idle" {
                    if self.idleSince == nil { self.idleSince = timestamp }
                } else {
                    self.idleSince = nil
                }
                let longIdle = self.receivesNotifications && timestamp - (self.idleSince ?? timestamp) >= 10
                self.nextRequest = timestamp + (self.permissionDenied ? 15 : (longIdle ? 2 : 1))
                let wasPlaying = self.isPlaying
                let previous = self.snapshot
                self.snapshot = snapshot
                if let snapshot {
                    self.trackNoticeTime = nil
                    self.nextPositionCheck = max(self.nextPositionCheck, timestamp + 0.25)
                    if let previous, previous.track == snapshot.track,
                       previous.hasJumped(to: snapshot.elapsed, at: timestamp) {
                        self.onTimelineReset?()
                    }
                    let previousTrack = self.lyricsTrack
                    self.refreshLyrics(for: snapshot.track)
                    if let previousTrack, previousTrack != snapshot.track {
                        self.onTimelineReset?()
                        self.onTrackChange?()
                    }
                }
                if wasPlaying != self.isPlaying { self.onPlaybackChange?() }
                if refreshAgain && result != "denied" {
                    self.nextRequest = 0
                    self.refresh()
                }
            }
        }
    }

    static func announcesNewTrack(_ info: [AnyHashable: Any]?, previous: MusicTrack) -> Bool {
        guard info?["Player State"] as? String == "Playing",
              let title = info?["Name"] as? String, !title.isEmpty else { return false }
        if title != previous.title { return true }
        guard let artist = info?["Artist"] as? String, !artist.isEmpty else { return false }
        return artist != previous.artist
    }

    // Query just the playhead between metadata polls. Confirm discontinuities
    // with a full snapshot so a new song never uses the previous song's cues.
    func checkPosition(at now: CFTimeInterval) {
        guard now >= nextPositionCheck, !positionPending, !requestPending,
              !awaitingTrack, let snapshot, let pid = musicPID else { return }
        nextPositionCheck = now + 0.25
        positionPending = true
        queue.async { [weak self] in
            let position = Self.readPosition(pid: pid)
            let time = CACurrentMediaTime()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.positionPending = false
                guard self.musicPID == pid, !self.requestPending, !self.awaitingTrack,
                      self.snapshot?.timestamp == snapshot.timestamp else { return }
                guard let position else {
                    self.nextPositionCheck = time + 5
                    return
                }
                if snapshot.hasJumped(to: position, at: time) {
                    self.nextRequest = 0
                    self.refresh()
                }
            }
        }
    }

    private static func musicProperty(_ code: OSType, pid: pid_t, of container: NSAppleEventDescriptor? = nil)
        -> NSAppleEventDescriptor? {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite),
                                           eventID: AEEventID(kAEGetData),
                                           targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        let property = NSAppleEventDescriptor.record()
        property.setDescriptor(NSAppleEventDescriptor(typeCode: typeProperty), forKeyword: AEKeyword(keyAEDesiredClass))
        property.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
        property.setDescriptor(NSAppleEventDescriptor(typeCode: code), forKeyword: AEKeyword(keyAEKeyData))
        property.setDescriptor(container ?? NSAppleEventDescriptor.null(), forKeyword: AEKeyword(keyAEContainer))
        guard let specifier = property.coerce(toDescriptorType: typeObjectSpecifier) else { return nil }
        event.setParam(specifier, forKeyword: AEKeyword(keyDirectObject))
        guard let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 0.2),
              reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0 == 0 else { return nil }
        return reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
    }

    static func readPosition(pid: pid_t) -> Double? {
        musicProperty(0x70506F73, pid: pid)?.coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint))?.doubleValue
    }

    // Read the same Music.sdef properties on the serial playback queue without
    // spawning an interpreter. Resolve pTrk once and read pPos last for sync.
    static func playbackFields(pid: pid_t) -> String? {
        guard let state = musicProperty(0x70506C53, pid: pid) else { return nil } // pPlS
        switch state.enumCodeValue {
        case 0x6B505350: break // kPSP
        case 0x6B505353, 0x6B505370, 0x6B505346, 0x6B505352: return "idle"
        default: return nil
        }
        guard let track = musicProperty(0x7054726B, pid: pid), track.descriptorType == typeObjectSpecifier else { return nil }
        func field(_ code: OSType) -> NSAppleEventDescriptor? {
            musicProperty(code, pid: pid, of: track)
        }
        guard let duration = field(0x70447572)?.coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint))?.doubleValue,
              let title = field(0x706E616D)?.stringValue, // pnam
              let artist = field(0x70417274)?.stringValue, // pArt
              let album = field(0x70416C62)?.stringValue, // pAlb
              let number = field(0x7054724E)?.int32Value, // pTrN
              let disc = field(0x7044734E)?.int32Value, // pDsN
              let position = readPosition(pid: pid) else { return nil }
        return [String(position), String(duration), title, artist, album, String(number), String(disc)]
            .joined(separator: "\u{1e}")
    }

    var isPlaying: Bool { snapshot != nil }
    var isLoadingLyrics: Bool { awaitingTrack || (lyricsRequest != nil && nextLyricsRequest == 0) }

    struct LyricCue: Equatable {
        let track: MusicTrack
        let lineIndex: Int
    }

    func currentDisplay() -> (SyncedLyrics.Display, LyricCue?) {
        guard !awaitingTrack, let snapshot, snapshot.track == lyricsTrack else { return (.init(), nil) }
        if let lyrics {
            let display = lyrics.display(at: snapshot.position(at: CACurrentMediaTime()),
                                         trackDuration: snapshot.track.duration, leadTime: Self.lyricLeadTime)
            let cue = display.lineIndex.map { LyricCue(track: snapshot.track, lineIndex: $0) }
            return (display, cue)
        }
        // Keep the track readable while a failed search is waiting to retry.
        guard nextLyricsRequest != 0 else { return (.init(), nil) }
        return (.init(lyric: trackCredits), nil)
    }

    func stop() {
        if let playerObserver {
            DistributedNotificationCenter.default().removeObserver(playerObserver)
            self.playerObserver = nil
        }
        refreshPending = false
        trackNoticeTime = nil
        musicPID = nil
        snapshot = nil
        lyricsRequest?.cancel()
        lyricsRequest = nil
    }

    private func refreshLyrics(for track: MusicTrack) {
        if lyricsTrack != track {
            lyricsRequest?.cancel()
            lyricsRequest = nil
            lyricsTrack = track
            let credits = [track.title, track.artist].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.joined(separator: " · ")
            trackCredits = credits.isEmpty ? nil : credits
            lyrics = nil
            nextLyricsRequest = 0
            if let index = recentLyrics.lastIndex(where: { $0.track == track }) {
                let cached = recentLyrics.remove(at: index)
                recentLyrics.append(cached)
                lyrics = cached.lyrics
                nextLyricsRequest = .infinity
                return
            }
        }
        guard lyricsRequest == nil, CACurrentMediaTime() >= nextLyricsRequest else { return }
        lyricsRequest = Task { @MainActor [weak self] in
            do {
                let lyrics = try await LRCLIB.lyrics(for: track)
                guard !Task.isCancelled, let self else { return }
                self.lyrics = lyrics
                if let lyrics {
                    self.recentLyrics.append((track, lyrics))
                    if self.recentLyrics.count > Self.lyricsCacheLimit { self.recentLyrics.removeFirst() }
                }
                self.nextLyricsRequest = .infinity
                self.lyricsRequest = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.nextLyricsRequest = CACurrentMediaTime() + 30
                self.lyricsRequest = nil
            }
        }
    }

    private static func readPlayback() -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return "" }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return ""
        }
    }

    struct Snapshot {
        let track: MusicTrack
        fileprivate let elapsed: Double
        fileprivate let timestamp: CFTimeInterval

        init?(reply: String, timestamp: CFTimeInterval) {
            let fields = reply.split(separator: "\u{1e}", omittingEmptySubsequences: false)
            guard fields.count == 7,
                  let position = Double(fields[0].replacingOccurrences(of: ",", with: ".")),
                  position.isFinite, position >= 0,
                  let duration = Double(fields[1].replacingOccurrences(of: ",", with: ".")),
                  duration.isFinite, duration > 0 else { return nil }
            track = MusicTrack(title: String(fields[2]), artist: String(fields[3]), album: String(fields[4]),
                               duration: duration, trackNumber: Int(fields[5]) ?? 0, discNumber: Int(fields[6]) ?? 0)
            self.elapsed = position
            self.timestamp = timestamp
        }

        func hasJumped(to value: Double, at time: CFTimeInterval) -> Bool {
            value.isFinite && value >= 0 && abs(value - position(at: time)) > 0.5
        }

        func position(at time: CFTimeInterval) -> Double {
            min(track.duration, elapsed + max(0, time - timestamp))
        }
    }
}
