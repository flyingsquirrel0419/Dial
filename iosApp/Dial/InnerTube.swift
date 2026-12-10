import Foundation

/// Swift port of the InnerTube client used by Dial's shared module
/// (`shared/src/jvmSharedMain/.../data/innertube/Innertube.kt`).
///
/// Stream resolution strategy, verified against the live API (2026-12):
///
/// 1. Search: `music.youtube.com/youtubei/v1/search` with the WEB_REMIX
///    client. The response nests one `musicResponsiveListItemRenderer` per
///    `itemSectionRenderer` (no `musicShelfRenderer`), and true song rows
///    carry `playlistItemData.videoId` while album/artist/playlist rows do
///    not — the filter is what keeps the list usable.
/// 2. Playback: the modern datacenter-proof flow. The IOS / ANDROID clients
///    now answer "Precondition check failed" or a bot check without a PO
///    token, and WEB returns SABR-only streams AVPlayer cannot play. What
///    still works — the flow yt-dlp uses — is: fetch a `youtube.com/watch`
///    page once, take its `VISITOR_DATA`, then call the player endpoint as
///    the VISIONOS client with `X-Goog-Visitor-Id`. That returns direct
///    progressive/adaptive URLs plus an HLS manifest, all playable by
///    AVPlayer without any signature deciphering.
///
/// The visitor token is cached per app run and re-fetched on expiry.
enum InnerTube {
    // MARK: - Clients

    private static let searchContext: [String: Any] =
        ["client": ["clientName": "WEB",
                    "clientVersion": "2.20240401.00.00",
                    "hl": "en", "gl": "US"]]

    private static let visionOSUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    private static let visionOSContext: [String: Any] =
        ["client": ["clientName": "VISIONOS",
                    "clientVersion": "1.02",
                    "deviceMake": "Apple",
                    "deviceModel": "RealityDevice17,1",
                    "userAgent": visionOSUA,
                    "osName": "visionOS",
                    "osVersion": "26.5.23O471",
                    "hl": "en", "gl": "US"]]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    struct Track: Identifiable, Hashable {
        let id: String
        let title: String
        let artists: String
        let album: String?
        let durationText: String?
        let thumbnail: URL?
    }

    // MARK: - Transport

    private static func post(_ url: URL, body: [String: Any],
                             headers: [String: String]) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private static func get(_ url: URL, headers: [String: String]) async throws -> Data {
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    // MARK: - Visitor token (the playback gate)

    private static let visitorLock = NSLock()
    private static var visitorData: String?
    private static var visitorFetchedAt: Date?

    /// Fetch a youtube.com watch page and pull `VISITOR_DATA` out of its
    /// ytcfg. Cached for an hour — the token outlives many playbacks, and
    /// re-deriving it per track would triple the request count.
    private static func currentVisitorData(forceRefresh: Bool = false) async throws -> String {
        visitorLock.lock()
        let cached = visitorData
        let fetchedAt = visitorFetchedAt
        visitorLock.unlock()
        if !forceRefresh, let cached,
           let fetchedAt, Date().timeIntervalSince(fetchedAt) < 3600 {
            return cached
        }
        let watchURL = URL(string: "https://www.youtube.com/watch?v=\(UUID().uuidString.prefix(11))")!
        let html: Data
        do {
            html = try await get(watchURL,
                                 headers: ["User-Agent": visionOSUA,
                                           "Accept-Language": "en-US,en;q=0.9"])
        } catch {
            throw PlayerError.visitorTokenFailed
        }
        guard let text = String(data: html, encoding: .utf8) else {
            throw PlayerError.visitorTokenFailed
        }
        let regex = try NSRegularExpression(pattern: #"VISITOR_DATA"\s*:\s*"([^"]+)""#)
        guard let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1,
              let valueRange = Range(m.range(at: 1), in: text)
        else { throw PlayerError.visitorTokenFailed }
        let value = String(text[valueRange])
        guard !value.isEmpty else { throw PlayerError.visitorTokenFailed }
        visitorLock.lock()
        visitorData = value
        visitorFetchedAt = Date()
        visitorLock.unlock()
        return value
    }

    // MARK: - Search

    /// Search for music videos.
    ///
    /// Uses the main youtube.com search with the videos-only filter rather
    /// than YTM's own search: verified against the live API (2026-12), the
    /// WEB_REMIX search from a logged-out session returns podcast episodes
    /// and shelf cards for song queries, while the WEB client with the video
    /// filter returns the official uploads first, with channel, duration and
    /// view counts per row.
    static func search(_ query: String) async throws -> [Track] {
        let body: [String: Any] = [
            "context": searchContext,
            "query": query,
            // Videos-only filter
            "params": "EgIQAf8BAgIUAA%3D%3D",
        ]
        let url = URL(string: "https://www.youtube.com/youtubei/v1/search?prettyPrint=false")!
        let data = try await post(url, body: body,
                                  headers: ["Content-Type": "application/json"])
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return parseSearchResults(json)
    }

    /// Parse videoRenderer rows out of a main-YouTube search response.
    static func parseSearchResults(_ json: [String: Any]) -> [Track] {
        var tracks: [Track] = []
        guard let sections = dig(json, "contents", "twoColumnSearchResultsRenderer",
                                 "primaryContents", "sectionListRenderer", "contents") as? [[String: Any]]
        else { return tracks }
        for section in sections {
            guard let items = dig(section, "itemSectionRenderer", "contents") as? [[String: Any]]
            else { continue }
            for item in items {
                guard let v = item["videoRenderer"] as? [String: Any],
                      let videoId = v["videoId"] as? String, !videoId.isEmpty
                else { continue }
                let title = (dig(v, "title", "runs") as? [[String: Any]] ?? [])
                    .compactMap { $0["text"] as? String }.joined()
                guard !title.isEmpty else { continue }
                let channel = (dig(v, "ownerText", "runs") as? [[String: Any]] ?? [])
                    .compactMap { $0["text"] as? String }.joined()
                let duration = (v["lengthText"] as? [String: Any])?["simpleText"] as? String
                let views = (v["viewCountText"] as? [String: Any])?["simpleText"] as? String
                var subtitle = channel
                if let views { subtitle += " • " + views }
                let thumbs = (v["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
                let thumb = thumbs?.max { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }
                    .flatMap { ($0["url"] as? String).flatMap(URL.init(string:)) }
                tracks.append(Track(id: videoId, title: title, artists: subtitle,
                                    album: nil, durationText: duration, thumbnail: thumb))
            }
        }
        return tracks
    }

    // MARK: - Playback

    /// Resolve a playable audio URL: watch page for the visitor token, then
    /// the VISIONOS player endpoint. Falls back to the HLS manifest when no
    /// progressive/adaptive URL survives.
    static func playbackURL(videoId: String) async throws -> URL {
        let visitor = try await currentVisitorData()
        if let url = try await resolveStream(videoId: videoId, visitor: visitor) {
            return url
        }
        // Stale/expired visitor token: refresh once and retry.
        let fresh = try await currentVisitorData(forceRefresh: true)
        if let url = try await resolveStream(videoId: videoId, visitor: fresh) {
            return url
        }
        throw PlayerError.noStream
    }

    private static func resolveStream(videoId: String, visitor: String) async throws -> URL? {
        let body: [String: Any] = [
            "context": visionOSContext,
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        let url = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!
        let data = try await post(url, body: body, headers: [
            "Content-Type": "application/json",
            "User-Agent": visionOSUA,
            "X-YouTube-Client-Name": "101",
            "X-YouTube-Client-Version": "1.02",
            "X-Goog-Visitor-Id": visitor,
            "Origin": "https://www.youtube.com",
        ])
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        guard let status = json["playabilityStatus"] as? [String: Any],
              status["status"] as? String == "OK" else {
            return nil
        }
        let formats = json["streamingData"] as? [String: Any] ?? [:]
        // Pure-audio adaptive formats first, lowest bitrate for data use.
        let adaptive = formats["adaptiveFormats"] as? [[String: Any]] ?? []
        let audio = adaptive.compactMap { fmt -> (Int, URL)? in
            guard let mime = fmt["mimeType"] as? String, mime.hasPrefix("audio"),
                  let urlText = fmt["url"] as? String, let u = URL(string: urlText) else { return nil }
            return (fmt["bitrate"] as? Int ?? 0, u)
        }.sorted { $0.0 < $1.0 }
        if let chosen = audio.first { return chosen.1 }
        // Then any progressive muxed format.
        let progressive = formats["formats"] as? [[String: Any]] ?? []
        let muxed = progressive.compactMap { fmt -> (Int, URL)? in
            guard let urlText = fmt["url"] as? String, let u = URL(string: urlText) else { return nil }
            return (fmt["bitrate"] as? Int ?? 0, u)
        }.sorted { $0.0 < $1.0 }
        if let chosen = muxed.first { return chosen.1 }
        // Last resort: the HLS variant manifest — AVPlayer plays m3u8 natively.
        if let hlsText = formats["hlsManifestUrl"] as? String, let hls = URL(string: hlsText) {
            return hls
        }
        return nil
    }

    // MARK: - Helpers

    /// Walk a nested path of dictionaries.
    static func dig(_ root: [String: Any], _ path: String...) -> Any? {
        var current: Any? = root
        for key in path {
            current = (current as? [String: Any])?[key]
        }
        return current
    }

    private static func thumbURL(_ renderer: [String: Any]?) -> URL? {
        guard let renderer,
              let thumb = renderer["thumbnail"] as? [String: Any],
              let sources = thumb["thumbnails"] as? [[String: Any]] else { return nil }
        let best = sources.max { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }
        guard let urlText = best?["url"] as? String else { return nil }
        return URL(string: urlText.replacingOccurrences(of: "http://", with: "https://"))
    }

    enum PlayerError: LocalizedError {
        case unplayable, noStream, visitorTokenFailed
        var errorDescription: String? {
            switch self {
            case .unplayable: return "This video cannot be played."
            case .noStream: return "No audio stream found."
            case .visitorTokenFailed: return "Could not reach YouTube. Check your connection."
            }
        }
    }
}
