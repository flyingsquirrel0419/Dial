import SwiftUI

/// Root view — a search screen feeding a queue-driven player, the smallest
/// slice of Dial's Home + Player that works end to end on iOS.
struct ContentView: View {
    @EnvironmentObject var player: PlayerViewModel
    @State private var query = ""
    @State private var results: [InnerTube.Track] = []
    @State private var searching = false
    @State private var searchError: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PlayerBar()
                Divider()
                searchHeader
                if searching {
                    Spacer()
                    ProgressView("Searching…")
                    Spacer()
                } else if let error = searchError {
                    Spacer()
                    Text(error).foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List {
                        ForEach(results) { track in
                            Button {
                                player.play(results,
                                            startIndex: results.firstIndex(of: track) ?? 0)
                            } label: {
                                TrackRow(track: track, isCurrent: track.id == player.currentTrack?.id)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Dial")
            .searchable(text: $query, prompt: "Songs, artists, albums")
            .onSubmit(of: .search) { Task { await search() } }
        }
    }

    private var searchHeader: some View {
        HStack {
            Text("YouTube Music")
                .font(.headline)
            Spacer()
            if !results.isEmpty {
                Text("\(results.count) songs")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searching = true
        searchError = nil
        do {
            results = try await InnerTube.search(q)
            if results.isEmpty { searchError = "No results for “\(q)”" }
        } catch {
            searchError = "Search failed: \(error.localizedDescription)"
            results = []
        }
        searching = false
    }
}

struct TrackRow: View {
    let track: InnerTube.Track
    let isCurrent: Bool
    @EnvironmentObject var player: PlayerViewModel

    var body: some View {
        HStack(spacing: 12) {
            if let url = track.thumbnail {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Rectangle().fill(.quaternary)
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.quaternary)
                    .frame(width: 48, height: 48)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .lineLimit(1)
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                Text(track.artists)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let duration = track.durationText {
                Text(duration)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Button {
                player.append(track)
            } label: {
                Image(systemName: "plus.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 2)
    }
}

/// The mini player docked at the top, like the phone app's docked player.
struct PlayerBar: View {
    @EnvironmentObject var player: PlayerViewModel

    var body: some View {
        VStack(spacing: 6) {
            if let track = player.currentTrack {
                HStack(spacing: 12) {
                    if let url = track.thumbnail {
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let image):
                                image.resizable().scaledToFill()
                            case .empty:
                                Rectangle().fill(.quaternary)
                            case .failure:
                                Rectangle().fill(.quaternary)
                            @unknown default:
                                Rectangle().fill(.quaternary)
                            }
                        }
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title).lineLimit(1).font(.subheadline.weight(.medium))
                        Text(track.artists).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if player.isLoading {
                        ProgressView().padding(.trailing, 4)
                    }
                    Button { player.previous() } label: {
                        Image(systemName: "backward.fill").font(.title3)
                    }
                    Button { player.togglePlayPause() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title2)
                    }
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill").font(.title3)
                    }
                }
                .padding(.horizontal)
                .padding(.top, 8)
                // Progress
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.quaternary).frame(height: 4)
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: geo.size.width * progress, height: 4)
                    }
                }
                .frame(height: 4)
                .padding(.horizontal)
                .padding(.bottom, 8)
            } else {
                HStack {
                    Image(systemName: "music.note")
                    Text("Search and play something")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding()
            }
        }
    }

    private var progress: CGFloat {
        guard player.duration > 0 else { return 0 }
        return min(1, CGFloat(player.currentTime / player.duration))
    }
}
