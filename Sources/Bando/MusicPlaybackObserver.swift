import AppKit
import QuartzCore

final class MusicPlaybackObserver {
    var onPlaybackChange: (() -> Void)?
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
    private var missedReading = false
    private var permissionDenied = false
    private var idleSince: CFTimeInterval?
    private var receivesNotifications = false

    func startObservingPlayerChanges() {
        guard playerObserver == nil else { return }
        playerObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.musicPID != nil else { return }
            self.receivesNotifications = true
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
            let result = Self.readPlayback()
            let timestamp = CACurrentMediaTime()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.requestPending = false
                let refreshAgain = self.refreshPending
                self.refreshPending = false
                guard self.musicPID == runningPID else { return }
                let snapshot = Snapshot(reply: result, timestamp: timestamp)
                self.permissionDenied = result == "denied"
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
                self.snapshot = snapshot
                if let snapshot {
                    let previousTrack = self.lyricsTrack
                    self.refreshLyrics(for: snapshot.track)
                    if let previousTrack, previousTrack != snapshot.track { self.onTrackChange?() }
                }
                if wasPlaying != self.isPlaying { self.onPlaybackChange?() }
                if refreshAgain && result != "denied" {
                    self.nextRequest = 0
                    self.refresh()
                }
            }
        }
    }

    var isPlaying: Bool { snapshot != nil }

    struct LyricCue: Equatable {
        let track: MusicTrack
        let lineIndex: Int
    }

    func currentDisplay() -> (SyncedLyrics.Display, LyricCue?) {
        guard let snapshot, snapshot.track == lyricsTrack else { return (.init(), nil) }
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
        private let elapsed: Double
        private let timestamp: CFTimeInterval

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

        func position(at time: CFTimeInterval) -> Double {
            min(track.duration, elapsed + max(0, time - timestamp))
        }
    }
}
