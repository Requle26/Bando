import Foundation

struct MusicTrack: Equatable {
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let trackNumber: Int
    let discNumber: Int
}

struct SyncedLyrics {
    private static let timestamp = try! NSRegularExpression(pattern: #"^\[(\d{1,3}):([0-5]\d(?:\.\d{1,3})?)\]"#)
    private static let offsetTag = try! NSRegularExpression(pattern: #"(?im)^\[offset:\s*([+-]?\d+)\]"#)
    private static let firstLyricLeadTime = 0.35
    static let entryDuration = 0.38
    private static let endingDuration = 1.4

    struct Display {
        var lyric: String?
        var countdown: Double?
        var secondsUntilLyric: Double?
        var lineIndex: Int?
        var ending: Ending?
    }

    struct Ending: Equatable {
        let progress: Double
        let includesEntry: Bool
        let dotEntryProgress: Double
    }

    private struct Line {
        let start: Double
        let text: String
    }

    private let lines: [Line]
    private let offset: Double
    private let firstLyricIndex: Int
    private let firstLyricHoldUntil: Double
    private let lastLyricIndex: Int

    fileprivate var containsHangul: Bool {
        lines.contains { LyricMetadata.containsHangul($0.text) }
    }

    init?(lrc: String) {
        let body = lrc as NSString
        let offsetMatch = Self.offsetTag.firstMatch(in: lrc, range: NSRange(location: 0, length: body.length))
        offset = (offsetMatch.flatMap { Double(body.substring(with: $0.range(at: 1))) } ?? 0) / 1_000

        var lines: [Line] = []
        for rawLine in lrc.components(separatedBy: .newlines) {
            var remainder = rawLine.trimmingCharacters(in: .whitespaces)
            var starts: [Double] = []
            while let match = Self.timestamp.firstMatch(in: remainder, range: NSRange(remainder.startIndex..., in: remainder)),
                  let minutes = Range(match.range(at: 1), in: remainder),
                  let seconds = Range(match.range(at: 2), in: remainder),
                  let tag = Range(match.range, in: remainder),
                  let minute = Double(remainder[minutes]), let second = Double(remainder[seconds]) {
                starts.append(minute * 60 + second)
                remainder.removeSubrange(tag)
            }
            let text = remainder.trimmingCharacters(in: .whitespaces)
            lines.append(contentsOf: starts.map { Line(start: $0, text: text) })
        }
        // Binary search picks the last cue at a timestamp. Text wins over a blank separator.
        lines.sort {
            if $0.start == $1.start { return $0.text.isEmpty && !$1.text.isEmpty }
            return $0.start < $1.start
        }
        guard let firstLyricIndex = lines.firstIndex(where: { !$0.text.isEmpty }),
              let lastLyricIndex = lines.lastIndex(where: { !$0.text.isEmpty }) else { return nil }
        self.lines = lines
        self.firstLyricIndex = firstLyricIndex
        self.lastLyricIndex = lastLyricIndex
        let firstStart = lines[firstLyricIndex].start
        let nextCue = lines[(firstLyricIndex + 1)...].first { $0.start > firstStart }
        firstLyricHoldUntil = min(firstStart - Self.firstLyricLeadTime + Self.entryDuration, nextCue?.start ?? .infinity)
    }

    func display(at position: Double, trackDuration: Double, leadTime: Double) -> Display {
        let playbackTime = position + offset
        let firstLine = lines[firstLyricIndex]
        // The first lyric and its dot cue use their own lead.
        let firstStart = firstLine.start - Self.firstLyricLeadTime
        if playbackTime < firstStart {
            let progress = position / max(0.01, firstStart - offset)
            return Display(countdown: min(1, max(0, progress)), secondsUntilLyric: firstStart - playbackTime)
        }
        if firstLyricIndex == lastLyricIndex {
            return endingDisplay(at: playbackTime, lyricStart: firstStart, songEnd: trackDuration + offset)
        }
        // Give the first line time to enter even if the lead makes a later cue due already.
        if playbackTime < firstLyricHoldUntil {
            return Display(lyric: firstLine.text, lineIndex: firstLyricIndex)
        }
        let time = playbackTime + leadTime
        let lastLine = lines[lastLyricIndex]
        if time >= lastLine.start {
            return endingDisplay(at: time, lyricStart: lastLine.start, songEnd: trackDuration + leadTime + offset)
        }
        var start = 0
        var end = lines.count
        while start < end {
            let mid = (start + end) / 2
            if lines[mid].start <= time {
                start = mid + 1
            } else {
                end = mid
            }
        }
        if start > 0, !lines[start - 1].text.isEmpty {
            return Display(lyric: lines[start - 1].text, lineIndex: start - 1)
        }
        guard let next = lines[start...].first(where: { !$0.text.isEmpty }) else { return Display() }
        var firstBlank = start
        while firstBlank > 0 && lines[firstBlank - 1].text.isEmpty {
            firstBlank -= 1
        }
        // Use the whole intro or instrumental gap, even if it contains multiple blank cues.
        let beginningOfGap = firstBlank == 0 ? offset : max(offset, lines[firstBlank].start)
        let progress = (time - beginningOfGap) / max(0.01, next.start - beginningOfGap)
        return Display(countdown: min(1, max(0, progress)), secondsUntilLyric: next.start - time)
    }

    private func endingDisplay(at time: Double, lyricStart: Double, songEnd: Double) -> Display {
        let lastLine = lines[lastLyricIndex]
        let firstBlank = lastLyricIndex + 1
        let trailingSilence = firstBlank < lines.count ? lines[firstBlank].start : songEnd
        // Finish just before playback can switch to the next track.
        let remaining = max(0, songEnd - lyricStart)
        let deadline = max(lyricStart + min(0.1, remaining), songEnd - 0.1)
        let normalStart = deadline - Self.endingDuration
        let includesEntry = normalStart < lyricStart + Self.entryDuration
        let start = includesEntry ? lyricStart
            : max(lyricStart + Self.entryDuration, min(trailingSilence, normalStart))
        guard time >= start else { return Display(lyric: lastLine.text, lineIndex: lastLyricIndex) }

        let duration = min(Self.endingDuration, deadline - start)
        let progress = duration > 0 ? min(1, (time - start) / duration) : 1
        // Bring the dots up behind the outgoing line. A compressed ending still
        // gives the last line time to enter before the dots start moving.
        let dotDuration = min(Self.entryDuration, duration * (includesEntry ? 0.45 : 1))
        let dotStart = start + duration - dotDuration
        let dotProgress = dotDuration > 0 ? min(1, max(0, (time - dotStart) / dotDuration)) : 1
        let ending = Ending(progress: progress, includesEntry: includesEntry,
                            dotEntryProgress: progress >= 1 ? 1 : dotProgress)
        if progress >= 1 { return Display(ending: ending) }
        return Display(lyric: lastLine.text, lineIndex: lastLyricIndex, ending: ending)
    }
}

private enum LyricMetadata {
    private static let hangul = try! NSRegularExpression(pattern: #"\p{Hangul}"#)
    private static let credit = #"(?:feat\.?|featuring|ft\.?|prod(?:uced)?\.?(?:\s+by)?)\s+"#
    private static let bracketedCredit = try! NSRegularExpression(
        pattern: #"(?i)\s*[(\[]\s*\#(credit)(?:[^()\[\]]|\([^()]*\))*[)\]]"#
    )
    private static let trailingCredit = try! NSRegularExpression(
        pattern: #"(?i)(?:\s*[(\[]\s*|\s+(?:[-–—]\s*)?)\#(credit)[^()\[\]]+$"#
    )
    private static let releaseSuffix = try! NSRegularExpression(
        pattern: #"(?i)\s+(?:[-–—]\s+(?:EP|Single)|\((?:EP|Single)\)|\[(?:EP|Single)\])$"#
    )
    private static let artistAlias = try! NSRegularExpression(pattern: #"\s*[(\[]([^()\[\]]+)[)\]]\s*$"#)
    private static let artistSeparator = try! NSRegularExpression(pattern: #"(?i)\s*(?:[,;]|&|\s+(?:and|및|feat\.?|ft\.?)\s+)\s*"#)
    private static let versionLabel = try! NSRegularExpression(
        pattern: #"(?i)(?:[(\[]|[-–—]\s+)([^()\[\]]*\b(?:live|remix|remaster(?:ed)?|instrumental|acoustic|demo|sped[\s-]+up|slowed|extended|radio edit|band ver\.?|clean|explicit|karaoke|version|ver\.?)\b[^()\[\]]*)[)\]]?\s*$"#
    )

    static func key(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }

    static func containsHangul(_ text: String) -> Bool {
        hangul.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func baseTitle(_ title: String) -> String {
        // Remove credits without erasing a version label placed after them.
        let title = bracketedCredit.stringByReplacingMatches(in: title,
                                                            range: NSRange(title.startIndex..., in: title), withTemplate: "")
        return trailingCredit.stringByReplacingMatches(in: title, range: NSRange(title.startIndex..., in: title),
                                                       withTemplate: "")
            .trimmingCharacters(in: .whitespaces)
    }

    static func albumKey(_ album: String) -> String {
        key(baseAlbum(album))
    }

    static func baseAlbum(_ album: String) -> String {
        let name = album.trimmingCharacters(in: .whitespaces)
        return releaseSuffix.stringByReplacingMatches(in: name, range: NSRange(name.startIndex..., in: name),
                                                      withTemplate: "")
    }

    static func searchSpelling(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    static func versionKey(_ title: String) -> String {
        let name = baseTitle(title)
        let range = NSRange(name.startIndex..., in: name)
        guard let match = versionLabel.firstMatch(in: name, range: range),
              let label = Range(match.range(at: 1), in: name) else { return "" }
        return key(String(name[label]))
    }

    static func artists(_ text: String) -> [String] {
        let separator = "\u{1F}"
        let range = NSRange(text.startIndex..., in: text)
        return artistSeparator.stringByReplacingMatches(in: text, range: range, withTemplate: separator)
            .components(separatedBy: separator).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func artistKeys(_ text: String) -> Set<String> {
        let range = NSRange(text.startIndex..., in: text)
        return Set([key(text)] + artistAlias.matches(in: text, range: range).flatMap { match -> [String] in
            guard let alias = Range(match.range(at: 1), in: text),
                  let suffix = Range(match.range, in: text) else { return [] }
            return [key(String(text[alias])), key(String(text[..<suffix.lowerBound]))]
        }).subtracting([""])
    }

    static func sameArtists(_ lhs: String, _ rhs: String) -> Bool {
        if !key(lhs).isEmpty, key(lhs) == key(rhs) { return true }
        let left = artists(lhs).map(artistKeys)
        var right = artists(rhs).map(artistKeys)
        guard !left.isEmpty, left.count == right.count else { return false }
        for artist in left {
            guard let index = right.firstIndex(where: { !$0.isDisjoint(with: artist) }) else { return false }
            right.remove(at: index)
        }
        return true
    }
}

enum LRCLIB {
    // Catalogs round track lengths differently, even for the same recording.
    private static let durationTolerance = 2.1

    private enum LookupError: Error {
        case rateLimited
    }

    private struct Response: Decodable {
        let syncedLyrics: String?
        let plainLyrics: String?
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
    }

    static func lyrics(for track: MusicTrack) async throws -> SyncedLyrics? {
        guard !LyricMetadata.key(track.title).isEmpty, !LyricMetadata.key(track.artist).isEmpty else { return nil }
        let prefersHangul = LyricMetadata.containsHangul(track.title) || LyricMetadata.containsHangul(track.artist)
        var fallback: SyncedLyrics?
        var lookupError: Error?

        func preferred(_ lyrics: SyncedLyrics?) -> SyncedLyrics? {
            guard let lyrics else { return nil }
            if !prefersHangul || lyrics.containsHangul { return lyrics }
            if fallback == nil { fallback = lyrics }
            return nil
        }

        // A temporary failure in one search should not prevent the remaining searches.
        func attempt<T>(_ lookup: () async throws -> T?) async throws -> T? {
            try Task.checkCancellation()
            do {
                return try await lookup()
            } catch LookupError.rateLimited {
                lookupError = LookupError.rateLimited
                return nil
            } catch {
                try Task.checkCancellation()
                lookupError = error
                return nil
            }
        }

        var records: [Response] = []
        var tried: Set<[URLQueryItem]> = []
        func search(_ queries: [[URLQueryItem]]) async throws {
            let queries = queries.filter { tried.insert($0).inserted }
            // Keep the fan-out small so adjacent songs don't overwhelm LRCLIB.
            for start in stride(from: 0, to: queries.count, by: 2) {
                if lookupError is LookupError { break }
                let results = try await searchRecords(queries[start..<min(start + 2, queries.count)])
                records.append(contentsOf: results.records)
                if let error = results.error { lookupError = error }
            }
        }

        if let record = try await attempt({ try await exactRecord(for: track) }) {
            if let lyrics = preferred(record.syncedLyrics.flatMap(SyncedLyrics.init(lrc:))) { return lyrics }
            records.append(record)
        }
        if lookupError is LookupError { throw LookupError.rateLimited }

        // A localized catalog lookup can run while LRCLIB checks the original spelling.
        async let localizedAlias: Result<MusicTrack?, Error> = {
            guard prefersHangul else { return .success(nil) }
            do {
                return .success(try await AppleMusicCatalog.alternateName(for: track))
            } catch {
                return .failure(error)
            }
        }()

        func best(alias: MusicTrack? = nil) -> SyncedLyrics? {
            preferred(bestLyrics(in: records, for: track, alias: alias, prefersHangul: prefersHangul))
        }

        try await search(queries(for: track))
        if let lyrics = best() { return lyrics }
        if lookupError is LookupError {
            if let fallback { return fallback }
            throw LookupError.rateLimited
        }
        if let lead = LyricMetadata.artists(track.artist).first, lead != track.artist,
           let record = try await attempt({ try await exactRecord(for: track, artist: lead) }) {
            records.append(record)
            if let lyrics = best() { return lyrics }
        }

        if !lyricReferences(in: records, for: track, alias: nil).isEmpty {
            try await search(relatedQueries(for: track))
            if let lyrics = best() { return lyrics }
        }
        if lookupError is LookupError {
            if let fallback { return fallback }
            throw LookupError.rateLimited
        }
        // Localized Music metadata can differ from LRCLIB's catalog spelling.
        let alternate: MusicTrack?
        if prefersHangul {
            let result = await localizedAlias
            alternate = try await attempt { try result.get() }
        } else {
            alternate = try await attempt { try await AppleMusicCatalog.alternateName(for: track) }
        }
        if let alternate {
            if let record = try await attempt({ try await exactRecord(for: alternate) }) {
                if let lyrics = preferred(record.syncedLyrics.flatMap(SyncedLyrics.init(lrc:))) { return lyrics }
                records.append(record)
            }
            if let lyrics = best(alias: alternate) { return lyrics }
            try await search(queries(for: alternate))
            if let lyrics = best(alias: alternate) { return lyrics }
        }

        for spelling in [track, alternate].compactMap({ $0 }) {
            try await search(broadQueries(for: spelling))
            if let lyrics = best(alias: alternate) { return lyrics }
        }
        if !lyricReferences(in: records, for: track, alias: alternate).isEmpty {
            for spelling in [track, alternate].compactMap({ $0 }) {
                try await search(relatedQueries(for: spelling))
                if let lyrics = best(alias: alternate) { return lyrics }
            }
        }
        if let fallback { return fallback }
        if let lookupError { throw lookupError }
        return nil
    }

    private static func exactRecord(for track: MusicTrack, artist: String? = nil) async throws -> Response? {
        var query = [
            URLQueryItem(name: "track_name", value: track.title),
            URLQueryItem(name: "artist_name", value: artist ?? track.artist),
        ]
        if !track.album.isEmpty {
            query.append(URLQueryItem(name: "album_name", value: track.album))
        }
        if (1...3600).contains(track.duration) {
            query.append(URLQueryItem(name: "duration", value: String(Int(track.duration.rounded()))))
        }
        guard let data = try await request(path: "/api/get", query: query) else { return nil }
        let record = try JSONDecoder().decode(Response.self, from: data)
        if let duration = record.duration, abs(duration - track.duration) > durationTolerance { return nil }
        return record
    }

    private static func matchesAlbum(_ album: String, track: MusicTrack) -> Bool {
        let candidate = LyricMetadata.albumKey(album)
        guard !candidate.isEmpty else { return false }
        let expected = LyricMetadata.albumKey(track.album)
        if candidate == expected { return true }
        // A title-named single may include the featured credit on only one album listing.
        let singleNames = [LyricMetadata.key(track.title), LyricMetadata.key(LyricMetadata.baseTitle(track.title))]
        return singleNames.contains(candidate) && singleNames.contains(expected)
    }

    private static func query(title: String, artist: String? = nil, album: String? = nil) -> [URLQueryItem] {
        var query = [URLQueryItem(name: "track_name", value: title)]
        if let artist { query.append(URLQueryItem(name: "artist_name", value: artist)) }
        if let album, !album.isEmpty { query.append(URLQueryItem(name: "album_name", value: album)) }
        return query
    }

    private static func queries(for track: MusicTrack) -> [[URLQueryItem]] {
        let title = LyricMetadata.baseTitle(track.title)
        return [query(title: title, artist: track.artist), query(title: title, album: track.album)]
            + LyricMetadata.artists(track.artist).prefix(3).map { query(title: title, artist: $0) }
    }

    private static func broadQueries(for track: MusicTrack) -> [[URLQueryItem]] {
        let title = LyricMetadata.baseTitle(track.title)
        let spelling = LyricMetadata.searchSpelling(title)
        let album = LyricMetadata.baseAlbum(track.album)
        let artist = LyricMetadata.searchSpelling(LyricMetadata.artists(track.artist).first ?? track.artist)
        return [query(title: title), query(title: track.title),
                query(title: spelling, album: album), query(title: spelling, artist: artist),
                [URLQueryItem(name: "q", value: "\(spelling) \(artist)")]]
    }

    private static func relatedQueries(for track: MusicTrack) -> [[URLQueryItem]] {
        let album = LyricMetadata.baseAlbum(track.album)
        guard !album.isEmpty else { return [] }
        let title = LyricMetadata.baseTitle(track.title)
        let sharedWord = title.split(whereSeparator: { !$0.isASCII || !$0.isLetter })
            .filter { $0.count >= 3 }.max { $0.count < $1.count }
        let artist = LyricMetadata.artists(track.artist).first ?? track.artist
        var queries = [[URLQueryItem(name: "q", value: "\(album) \(artist)")]]
        if let sharedWord { queries.append(query(title: String(sharedWord), album: album)) }
        return queries
    }

    private static func searchRecords(_ queries: ArraySlice<[URLQueryItem]>) async throws -> (records: [Response], error: Error?) {
        try await withThrowingTaskGroup(of: (Int, Result<[Response], Error>).self) { group in
            for (index, query) in queries.enumerated() {
                group.addTask {
                    do {
                        guard let data = try await request(path: "/api/search", query: query) else {
                            return (index, .success([]))
                        }
                        return (index, .success(try JSONDecoder().decode([Response].self, from: data)))
                    } catch {
                        try Task.checkCancellation()
                        return (index, .failure(error))
                    }
                }
            }
            var ordered = Array(repeating: [Response](), count: queries.count)
            var error: Error?
            for try await (index, result) in group {
                switch result {
                case .success(let records): ordered[index] = records
                case .failure(let failure):
                    if !(error is LookupError) { error = failure }
                }
            }
            try Task.checkCancellation()
            return (ordered.flatMap { $0 }, error)
        }
    }

    private struct Match {
        let album: Bool
        let title: Bool
        let exactTitle: Bool
        let artist: Bool
        let leadArtist: Bool
        let uncreditedTitle: Bool
        let version: Bool
    }

    private static func match(_ record: Response, track: MusicTrack, alias: MusicTrack?) -> Match? {
        guard let title = record.trackName, let artist = record.artistName else { return nil }
        let spellings = [track, alias].compactMap { $0 }
        let titleKey = LyricMetadata.key(title)
        let baseKey = LyricMetadata.key(LyricMetadata.baseTitle(title))
        let version = LyricMetadata.versionKey(title)
        return Match(
            album: spellings.contains { matchesAlbum(record.albumName ?? "", track: $0) },
            title: spellings.contains { LyricMetadata.key(LyricMetadata.baseTitle($0.title)) == baseKey },
            exactTitle: spellings.contains { LyricMetadata.key($0.title) == titleKey },
            artist: spellings.contains { LyricMetadata.sameArtists($0.artist, artist) },
            leadArtist: spellings.contains {
                LyricMetadata.artists($0.artist).first.map { LyricMetadata.sameArtists($0, artist) } ?? false
            },
            uncreditedTitle: titleKey == baseKey,
            version: spellings.contains { LyricMetadata.versionKey($0.title) == version }
        )
    }

    private static func lyricReferences(in records: [Response], for track: MusicTrack, alias: MusicTrack?) -> Set<String> {
        Set(records.compactMap { record -> String? in
            guard let plain = record.plainLyrics, let duration = record.duration,
                  abs(duration - track.duration) <= durationTolerance,
                  let match = match(record, track: track, alias: alias),
                  match.album, match.title, match.artist || (match.exactTitle && match.leadArtist) else { return nil }
            let reference = normalizedLyrics(plain)
            return reference.count >= 40 ? reference : nil
        })
    }

    private static func bestLyrics(in records: [Response], for track: MusicTrack, alias: MusicTrack?,
                                   prefersHangul: Bool) -> SyncedLyrics? {
        let references = lyricReferences(in: records, for: track, alias: alias)
        let matches = records.compactMap { record -> (scriptRank: Int, rank: Int, difference: Double, lyrics: SyncedLyrics)? in
            guard let synced = record.syncedLyrics, let duration = record.duration,
                  abs(duration - track.duration) <= durationTolerance,
                  let match = match(record, track: track, alias: alias) else { return nil }
            let sameLyrics = record.plainLyrics.map { references.contains(normalizedLyrics($0)) } ?? false
            let rank: Int
            switch (match.album, match.title, match.exactTitle, match.artist, match.leadArtist, sameLyrics) {
            case (true, true, true, true, _, _): rank = 0
            case (true, true, _, true, _, _): rank = 1
            case (true, true, true, _, true, _): rank = 2
            case (true, true, false, _, true, _) where match.uncreditedTitle: rank = 3
            case (true, _, _, _, _, true), (_, true, _, true, _, true):
                guard match.version else { return nil }
                rank = 4
            default: return nil
            }
            guard let lyrics = SyncedLyrics(lrc: synced) else { return nil }
            let scriptRank = prefersHangul && !lyrics.containsHangul ? 1 : 0
            return (scriptRank, rank, abs(duration - track.duration), lyrics)
        }
        return matches.min { ($0.scriptRank, $0.rank, $0.difference) < ($1.scriptRank, $1.rank, $1.difference) }?.lyrics
    }

    private static func normalizedLyrics(_ lyrics: String) -> String {
        lyrics.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func request(path: String, query: [URLQueryItem]) async throws -> Data? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "lrclib.net"
        components.path = path
        components.queryItems = query
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Bando/0.1.0 (macOS menu bar lyrics)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        if status == 404 { return nil }
        if status == 429 { throw LookupError.rateLimited }
        guard status == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}

private enum AppleMusicCatalog {
    private struct SearchResponse: Decodable {
        let results: [Song]
    }

    private struct Song: Decodable {
        let artistId: Int?
        let collectionId: Int?
        let trackId: Int?
        let trackName: String?
        let artistName: String?
        let collectionName: String?
        let trackTimeMillis: Int?
        let trackNumber: Int?
        let discNumber: Int?
    }

    private struct Storefront: Equatable {
        let country: String
        let language: String

        var query: [URLQueryItem] {
            [URLQueryItem(name: "country", value: country), URLQueryItem(name: "lang", value: language)]
        }
    }

    private static let english = Storefront(country: "US", language: "en_us")

    static func alternateName(for track: MusicTrack) async throws -> MusicTrack? {
        guard !track.album.isEmpty else { return nil }
        let title = LyricMetadata.baseTitle(track.title)
        let titles = title == track.title || title.isEmpty ? [track.title] : [track.title, title]
        let storefronts = localStorefronts(for: track)
        var checkedIDs: Set<Int> = []
        for title in titles {
            let results = try await songs(at: "/search", query: [
                URLQueryItem(name: "term", value: "\(title) \(track.artist)"),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "15"),
            ] + english.query)
            let candidates = results.filter { matchesSlot($0, track: track) }
            if track.trackNumber > 0 {
                let albumMatches = candidates.filter {
                    $0.collectionName.map(LyricMetadata.albumKey) == LyricMetadata.albumKey(track.album)
                }
                if let alternate = uniqueAlternate(in: albumMatches, for: track) { return alternate }
            }

            // Different storefronts translate the song and release independently. Verify the
            // regional listing by Apple track ID, also when Music omits the track number.
            let ids = candidates.compactMap(\.trackId).filter { checkedIDs.insert($0).inserted }
            guard !ids.isEmpty else { continue }
            for storefront in storefronts {
                let local = try await songs(at: "/lookup", query: [
                    URLQueryItem(name: "id", value: ids.map(String.init).joined(separator: ",")),
                    URLQueryItem(name: "entity", value: "song"),
                ] + storefront.query)
                let verified = Set(local.filter { matchesLocalMetadata($0, track: track) }.compactMap(\.trackId))
                let aliases = candidates.filter { $0.trackId.map(verified.contains) == true }
                if let alternate = uniqueAlternate(in: aliases, for: track) { return alternate }
            }
        }
        if let alternate = try await alternateViaArtist(for: track, storefronts: storefronts) { return alternate }
        return try await alternateViaAlbum(for: track, storefronts: storefronts)
    }

    private static func alternateViaArtist(for track: MusicTrack, storefronts: [Storefront]) async throws -> MusicTrack? {
        guard !storefronts.isEmpty, let lead = LyricMetadata.artists(track.artist).first,
              LyricMetadata.key(lead).contains(where: { !$0.isASCII }) else { return nil }
        // Some releases surface in the artist's catalog but not in the song search index.
        let artists = try await songs(at: "/search", query: [
            URLQueryItem(name: "term", value: lead),
            URLQueryItem(name: "entity", value: "musicArtist"),
            URLQueryItem(name: "limit", value: "3"),
        ] + english.query)
        let artistIDs = artists.compactMap(\.artistId)
        guard !artistIDs.isEmpty else { return nil }

        for storefront in storefronts {
            let local = try await songs(at: "/lookup", query: [
                URLQueryItem(name: "id", value: artistIDs.map(String.init).joined(separator: ",")),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "200"),
            ] + storefront.query)
            let ids = local.filter { matchesLocalMetadata($0, track: track) }.compactMap(\.trackId)
            if let alternate = try await englishAlias(ids: Set(ids), for: track) { return alternate }
        }
        return nil
    }

    private static func alternateViaAlbum(for track: MusicTrack, storefronts: [Storefront]) async throws -> MusicTrack? {
        let album = LyricMetadata.baseAlbum(track.album)
        guard !storefronts.isEmpty, let lead = LyricMetadata.artists(track.artist).first,
              "\(track.title) \(track.artist) \(track.album)".contains(where: { !$0.isASCII && $0.isLetter })
              else { return nil }
        let albums = try await songs(at: "/search", query: [
            URLQueryItem(name: "term", value: "\(album) \(lead)"),
            URLQueryItem(name: "entity", value: "album"),
            URLQueryItem(name: "limit", value: "12"),
        ] + english.query)
        let ids = Array(Set(albums.compactMap(\.collectionId))).sorted()
        guard !ids.isEmpty else { return nil }
        let query = [URLQueryItem(name: "id", value: ids.map(String.init).joined(separator: ",")),
                     URLQueryItem(name: "entity", value: "song")]
        let candidates = try await songs(at: "/lookup", query: query + english.query)
        let trackIDs = Set(candidates.filter { matchesSlot($0, track: track) }.compactMap(\.trackId))
        guard !trackIDs.isEmpty else { return nil }
        for storefront in storefronts {
            let local = try await songs(at: "/lookup", query: [
                URLQueryItem(name: "id", value: trackIDs.sorted().map(String.init).joined(separator: ",")),
                URLQueryItem(name: "entity", value: "song"),
            ] + storefront.query)
            let verified = Set(local.filter { matchesLocalMetadata($0, track: track) }.compactMap(\.trackId))
            if let alternate = uniqueAlternate(in: candidates.filter({ $0.trackId.map(verified.contains) == true }),
                                               for: track) { return alternate }
        }
        return nil
    }

    private static func englishAlias(ids: Set<Int>, for track: MusicTrack) async throws -> MusicTrack? {
        guard !ids.isEmpty else { return nil }
        let aliases = try await songs(at: "/lookup", query: [
            URLQueryItem(name: "id", value: ids.sorted().map(String.init).joined(separator: ",")),
            URLQueryItem(name: "entity", value: "song"),
        ] + english.query)
        return uniqueAlternate(in: aliases.filter {
            matchesSlot($0, track: track) && $0.trackId.map(ids.contains) == true
        }, for: track)
    }

    private static func localStorefronts(for track: MusicTrack) -> [Storefront] {
        let metadata = "\(track.title) \(track.artist) \(track.album)"
        var storefronts: [Storefront] = []
        if metadata.range(of: #"\p{Hangul}"#, options: .regularExpression) != nil {
            storefronts.append(Storefront(country: "KR", language: "ko_kr"))
        } else if metadata.range(of: #"[\p{Hiragana}\p{Katakana}]"#, options: .regularExpression) != nil {
            storefronts.append(Storefront(country: "JP", language: "ja_jp"))
        }
        for language in Locale.preferredLanguages.prefix(2) {
            let locale = Locale(identifier: language)
            guard let code = locale.language.languageCode?.identifier,
                  code != "en",
                  let country = locale.region?.identifier ?? Locale.current.region?.identifier else { continue }
            let storefront = Storefront(country: country, language: "\(code)_\(country.lowercased())")
            if storefront != english, !storefronts.contains(storefront) { storefronts.append(storefront) }
        }
        return storefronts
    }

    private static func matchesSlot(_ song: Song, track: MusicTrack) -> Bool {
        guard track.trackNumber <= 0 || song.trackNumber == track.trackNumber,
              track.discNumber <= 0 || song.discNumber == track.discNumber,
              let millis = song.trackTimeMillis else { return false }
        return abs(Double(millis) / 1_000 - track.duration) <= 2
    }

    private static func matchesLocalMetadata(_ song: Song, track: MusicTrack) -> Bool {
        guard matchesSlot(song, track: track), let title = song.trackName,
              let artist = song.artistName, let album = song.collectionName else { return false }
        return LyricMetadata.key(LyricMetadata.baseTitle(title)) == LyricMetadata.key(LyricMetadata.baseTitle(track.title))
            && LyricMetadata.sameArtists(artist, track.artist)
            && LyricMetadata.albumKey(album) == LyricMetadata.albumKey(track.album)
    }

    private static func uniqueAlternate(in songs: [Song], for track: MusicTrack) -> MusicTrack? {
        let matches = songs.compactMap { song -> MusicTrack? in
            guard let title = song.trackName, !title.isEmpty,
                  let artist = song.artistName, !artist.isEmpty,
                  let album = song.collectionName, !album.isEmpty else { return nil }
            return MusicTrack(title: title, artist: artist, album: album, duration: track.duration,
                              trackNumber: track.trackNumber, discNumber: track.discNumber)
        }
        guard let alternate = matches.first, alternate != track,
              matches.allSatisfy({ $0 == alternate }) else { return nil }
        return alternate
    }

    private static func songs(at path: String, query: [URLQueryItem]) async throws -> [Song] {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "itunes.apple.com"
        components.path = path
        components.queryItems = query
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { return [] }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 8))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(SearchResponse.self, from: data).results
    }
}
