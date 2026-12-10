import Foundation
import UIKit

/// Swift port of the InnerTube client used by Dial's shared module
/// (`shared/src/jvmSharedMain/.../data/innertube/Innertube.kt`).
///
/// Uses the public `music.youtube.com/youtubei/v1` web API — the same
/// endpoints the Android app talks to — over URLSession, with the "web"
/// client for search and the "ios" client for playback URLs (the ios client
/// returns progressive stream URLs that need no signature deciphering).
enum InnerTube {
    enum Client {
        case web
        case ios

        var context: [String: Any] {
            switch self {
            case .web:
                return ["client": ["clientName": "WEB_REMIX",
                                   "clientVersion": "1.20240401.01.00",
                                   "hl": "en", "gl": "US"]]
            case .ios:
                return ["client": ["clientName": "IOS",
                                   "clientVersion": "19.04.2",
                                   "deviceMake": "Apple",
                                   "deviceModel": "iPhone14,3",
                                   "osName": "iPhone",
                                   "osVersion": "17.2.21.94",
                                   "hl": "en", "gl": "US"]]
            }
        }

        var headers: [String: String] {
            switch self {
            case .web:
                return ["Content-Type": "application/json"]
            case .ios:
                return ["Content-Type": "application/json",
                        "User-Agent": "com.google.ios.youtube/19.04.2 (iPhone14,3; U; CPU iOS 17_2 like Mac OS X;)",
                        "X-YouTube-Client-Name": "5",
                        "X-YouTube-Client-Version": "19.04.2"]
            }
        }
    }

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

    static func request(_ body: [String: Any], client: Client, path: String) async throws -> Data {
        let url = URL(string: "https://music.youtube.com/youtubei/v1/\(path)?prettyPrint=false")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        for (k, v) in client.headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    /// Search YouTube Music for songs.
    static func search(_ query: String) async throws -> [Track] {
        let body: [String: Any] = [
            "context": Client.web.context,
            "query": query,
            "params": "EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D", // Songs filter
        ]
        let data = try await request(body, client: .web, path: "search")
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return parseSearchResults(json)
    }

    /// Parse the musicResponsiveListItemRenderer rows out of a search response.
    static func parseSearchResults(_ json: [String: Any]) -> [Track] {
        var tracks: [Track] = []
        guard let contents = dig(json, "contents", "tabbedSearchResultsRenderer", "tabs",
                                 "tabRenderer", "content", "sectionListRenderer", "contents") as? [[String: Any]]
        else { return tracks }
        for section in contents {
            guard let sectionItems = (section["musicShelfRenderer"] as? [String: Any])?["contents"] as? [[String: Any]]
            else { continue }
            for item in sectionItems {
                guard let renderer = item["musicResponsiveListItemRenderer"] as? [String: Any],
                      let columns = renderer["flexColumns"] as? [[String: Any]]
                else { continue }
                var title = "", artists = "", album: String? = nil, duration: String? = nil
                for (i, col) in columns.enumerated() {
                    guard let runs = dig(col, "musicResponsiveListItemFlexColumnRenderer", "text", "runs") as? [[String: Any]]
                    else { continue }
                    let text = runs.compactMap { $0["text"] as? String }.joined()
                    if i == 0 {
                        title = text
                        // The videoId of a song renderer hides in the navigation endpoint.
                        if let nav = dig(runs.first ?? [:], "navigationEndpoint", "watchEndpoint", "videoId") as? String {
                            idCache[title] = nav
                        }
                    } else if i == 1 {
                        artists = text
                    } else if i == 2 {
                        album = text.isEmpty ? nil : text
                    } else if i == 3 {
                        duration = text
                    }
                }
                let videoId = (renderer["playlistItemData"] as? [String: Any])?["videoId"] as? String
                    ?? (renderer["overlay"] as? [String: Any])
                        .flatMap { dig($0, "musicItemThumbnailOverlayRenderer", "content", "musicPlayButtonRenderer", "playNavigationEndpoint", "watchEndpoint", "videoId") as? String }
                guard !title.isEmpty, let id = videoId else { continue }
                let thumbs = (renderer["thumbnail"] as? [String: Any])?["musicThumbnailRenderer"] as? [String: Any]
                let thumbURL = Self.thumbURL(thumbs)
                tracks.append(Track(id: id, title: title, artists: artists,
                                    album: album, durationText: duration, thumbnail: thumbURL))
            }
        }
        return tracks
    }

    private static var idCache: [String: String] = [:]

    /// Ask the ios client for a player response and pull a playable audio URL.
    static func playbackURL(videoId: String) async throws -> URL {
        let body: [String: Any] = [
            "context": Client.ios.context,
            "videoId": videoId,
            "playbackContext": ["contentPlaybackContext": ["html5Playback": true]],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        let data = try await request(body, client: .ios, path: "player")
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        guard let status = json["playabilityStatus"] as? [String: Any],
              status["status"] as? String == "OK" else {
            throw PlayerError.unplayable
        }
        // Prefer progressive formats (single muxed file), fall back to adaptive audio.
        let formats = json["streamingData"] as? [String: Any] ?? [:]
        for key in ["formats", "adaptiveFormats"] {
            guard let list = formats[key] as? [[String: Any]] else { continue }
            let candidates = list.compactMap { fmt -> (Int, URL)? in
                guard let urlText = fmt["url"] as? String, let url = URL(string: urlText) else { return nil }
                let bitrate = fmt["bitrate"] as? Int ?? 0
                return (bitrate, url)
            }.sorted { $0.0 < $1.0 } // lowest bitrate that still plays keeps data use down
            if let chosen = candidates.first(where: { _ in true }) {
                return chosen.1
            }
        }
        throw PlayerError.noStream
    }

    /// Walk a nested path of dictionaries.
    static func dig(_ root: [String: Any], _ path: String...) -> Any? {
        var current: Any? = root
        for key in path {
            current = (current as? [String: Any])?[key]
        }
        return current
    }

    static func thumbURL(_ renderer: [String: Any]?) -> URL? {
        guard let renderer,
              let thumb = renderer["thumbnail"] as? [String: Any],
              let sources = thumb["thumbnails"] as? [[String: Any]] else { return nil }
        let best = sources.max { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }
        guard let urlText = best?["url"] as? String else { return nil }
        return URL(string: urlText.replacingOccurrences(of: "http://", with: "https://"))
    }

    enum PlayerError: LocalizedError {
        case unplayable, noStream
        var errorDescription: String? {
            switch self {
            case .unplayable: return "This video cannot be played."
            case .noStream: return "No audio stream found."
            }
        }
    }
}
