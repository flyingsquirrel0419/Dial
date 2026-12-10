import SwiftUI

/// Root view — a search screen feeding a queue-driven player: search results,
/// a mini player docked at the top, a full-screen player sheet with scrubber
/// and shuffle/repeat, and a queue editor.
struct ContentView: View {
    @EnvironmentObject var player: PlayerViewModel
    @State private var query = ""
    @State private var results: [InnerTube.Track] = []
    @State private var searching = false
    @State private var searchError: String?
    @State private var showingPlayer = false
    @State private var showingQueue = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PlayerBar(showingPlayer: $showingPlayer)
                Divider()
                searchHeader
                if searching {
                    Spacer()
                    ProgressView("Searching…")
                    Spacer()
                } else if let error = searchError, results.isEmpty {
                    Spacer()
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(error)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding()
                    Spacer()
                } else {
                    List {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, track in
                            Button {
                                player.play(results, startIndex: index)
                                showingPlayer = true
                            } label: {
                                TrackRow(track: track,
                                         isCurrent: track.id == player.currentTrack?.id)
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
            .sheet(isPresented: $showingPlayer) {
                FullPlayerView(showingQueue: $showingQueue)
                    .environmentObject(player)
            }
        }
    }

    private var searchHeader: some View {
        HStack {
            Text("Search")
                .font(.headline)
            Spacer()
            if !results.isEmpty {
                Text("\(results.count) results")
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

// MARK: - Track row

struct TrackRow: View {
    let track: InnerTube.Track
    let isCurrent: Bool
    @EnvironmentObject var player: PlayerViewModel

    var body: some View {
        HStack(spacing: 12) {
            thumbnail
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
            Menu {
                Button {
                    player.append(track)
                } label: {
                    Label("Add to queue", systemImage: "plus")
                }
                Button(role: .destructive) {
                    if let idx = player.queue.firstIndex(where: { $0.id == track.id }) {
                        player.remove(at: idx)
                    }
                } label: {
                    Label("Remove from queue", systemImage: "minus")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var thumbnail: some View {
        if let url = track.thumbnail {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    Rectangle().fill(.quaternary)
                }
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            RoundedRectangle(cornerRadius: 6)
                .fill(.quaternary)
                .frame(width: 48, height: 48)
        }
    }
}

// MARK: - Mini player

struct PlayerBar: View {
    @Binding var showingPlayer: Bool
    @EnvironmentObject var player: PlayerViewModel

    var body: some View {
        VStack(spacing: 6) {
            if let track = player.currentTrack {
                Button {
                    showingPlayer = true
                } label: {
                    HStack(spacing: 12) {
                        if let url = track.thumbnail {
                            AsyncImage(url: url) { phase in
                                switch phase {
                                case .success(let image):
                                    image.resizable().scaledToFill()
                                default:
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
                        } else if let error = player.errorMessage {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                        Button {
                            player.previous()
                        } label: {
                            Image(systemName: "backward.fill").font(.title3)
                        }
                        Button {
                            player.togglePlayPause()
                        } label: {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title2)
                        }
                        Button {
                            player.next()
                        } label: {
                            Image(systemName: "forward.fill").font(.title3)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.top, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Progress
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.quaternary).frame(height: 3)
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: geo.size.width * progress, height: 3)
                    }
                }
                .frame(height: 3)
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
        .background(.ultraThinMaterial)
    }

    private var progress: CGFloat {
        guard player.duration > 0 else { return 0 }
        return min(1, CGFloat(player.currentTime / player.duration))
    }
}

// MARK: - Full player

struct FullPlayerView: View {
    @Binding var showingQueue: Bool
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 24) {
            Capsule()
                .fill(.quaternary)
                .frame(width: 40, height: 5)
                .padding(.top, 12)
            if let track = player.currentTrack {
                artwork(track: track)
                VStack(spacing: 4) {
                    Text(track.title)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Text(track.artists)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 32)
                scrubber
                controls
            } else {
                Spacer()
                Image(systemName: "music.note")
                    .font(.system(size: 64))
                    .foregroundStyle(.secondary)
                Text("Nothing playing")
                    .foregroundStyle(.secondary)
                Spacer()
                Spacer()
            }
            HStack {
                Button {
                    showingQueue = true
                } label: {
                    Label("Queue (\(player.queue.count))", systemImage: "list.bullet")
                }
                Spacer()
                if let error = player.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 24)
        }
        .background(Color(.systemBackground))
        .sheet(isPresented: $showingQueue) {
            QueueView()
                .environmentObject(player)
                .presentationDetents([.medium, .large])
        }
    }

    private func artwork(track: InnerTube.Track) -> some View {
        ZStack {
            if let url = track.thumbnail {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        Rectangle().fill(.quaternary)
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .shadow(radius: 12, y: 6)
            } else {
                RoundedRectangle(cornerRadius: 20)
                    .fill(.quaternary)
                    .aspectRatio(1, contentMode: .fit)
            }
        }
        .padding(.horizontal, 32)
    }

    private var scrubber: some View {
        VStack(spacing: 4) {
            Slider(value: Binding(
                get: { player.currentTime },
                set: { player.seek(to: $0) }
            ), in: 0...max(player.duration, 0.1))
            HStack {
                Text(timeString(player.currentTime))
                Spacer()
                Text(timeString(player.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 32)
    }

    private var controls: some View {
        HStack(spacing: 36) {
            Button {
                player.shuffleEnabled.toggle()
            } label: {
                Image(systemName: "shuffle")
                    .foregroundStyle(player.shuffleEnabled ? Color.accentColor : .secondary)
            }
            Button {
                player.previous()
            } label: {
                Image(systemName: "backward.fill").font(.title)
            }
            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 64))
            }
            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill").font(.title)
            }
            Button {
                switch player.repeatMode {
                case .off: player.repeatMode = .all
                case .all: player.repeatMode = .one
                case .one: player.repeatMode = .off
                }
            } label: {
                Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                    .foregroundStyle(player.repeatMode == .off ? Color.secondary : Color.accentColor)
            }
        }
        .padding(.horizontal, 32)
    }

    private func timeString(_ t: TimeInterval) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let m = Int(t) / 60
        let s = Int(t) % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Queue

struct QueueView: View {
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if player.queue.isEmpty {
                    Text("Queue is empty")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(player.queue.enumerated()), id: \.element.id) { index, track in
                    Button {
                        player.currentIndex = index
                        // Trigger load through the public surface.
                        player.play(player.queue, startIndex: index)
                    } label: {
                        HStack {
                            Image(systemName: index == player.currentIndex
                                  ? "speaker.wave.2.fill" : "number")
                                .foregroundStyle(index == player.currentIndex
                                                 ? Color.accentColor : .secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.title)
                                    .lineLimit(1)
                                    .foregroundStyle(index == player.currentIndex
                                                     ? Color.accentColor : .primary)
                                Text(track.artists)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onDelete { indexSet in
                    for i in indexSet.sorted(by: >) { player.remove(at: i) }
                }
            }
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Clear") { player.clearQueue() }
                        .disabled(player.queue.isEmpty)
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
