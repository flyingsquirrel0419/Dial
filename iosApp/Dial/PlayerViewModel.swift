import Foundation
import AVFoundation
import MediaPlayer
import Combine

/// The playback engine — an AVPlayer wrapper with a queue, mirroring the
/// role of the Android app's ExoPlayer-based PlaybackService.
///
/// Handles: queue management, next-track preloading, Now Playing info on the
/// lock screen, and remote command center controls. Background audio comes
/// from the `audio` UIBackgroundModes entry in Info.plist.
@MainActor
final class PlayerViewModel: NSObject, ObservableObject {
    @Published var queue: [InnerTube.Track] = []
    @Published var currentIndex: Int = -1
    @Published var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var isLoading = false
    @Published var errorMessage: String?

    private var player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var loadTask: Task<Void, Never>?

    var currentTrack: InnerTube.Track? {
        guard queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    override init() {
        super.init()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
        setupRemoteCommands()
        addPeriodicTimeObserver()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.next(auto: true) }
        }
    }

    // MARK: - Queue

    func play(_ tracks: [InnerTube.Track], startIndex: Int = 0) {
        queue = tracks
        currentIndex = startIndex
        loadAndPlayCurrent()
    }

    func play(_ track: InnerTube.Track) {
        play([track], startIndex: 0)
    }

    func append(_ track: InnerTube.Track) {
        queue.append(track)
    }

    func next(auto: Bool = false) {
        guard queue.indices.contains(currentIndex + 1) else {
            if !auto { errorMessage = "End of queue" }
            return
        }
        currentIndex += 1
        loadAndPlayCurrent()
    }

    func previous() {
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        guard currentIndex > 0 else { seek(to: 0); return }
        currentIndex -= 1
        loadAndPlayCurrent()
    }

    func togglePlayPause() {
        if isPlaying { player.pause() } else { player.play() }
    }

    func seek(to seconds: TimeInterval) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    // MARK: - Loading

    private func loadAndPlayCurrent() {
        guard let track = currentTrack else { return }
        loadTask?.cancel()
        isLoading = true
        errorMessage = nil
        currentTime = 0
        duration = 0
        updateNowPlaying()
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await InnerTube.playbackURL(videoId: track.id)
                guard !Task.isCancelled else { return }
                let item = AVPlayerItem(url: url)
                player.replaceCurrentItem(with: item)
                player.play()
                isPlaying = true
                isLoading = false
                duration = item.duration.seconds.isFinite ? item.duration.seconds : 0
                updateNowPlaying()
                prefetchNext()
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                isLoading = false
                isPlaying = false
                errorMessage = error.localizedDescription
                updateNowPlaying()
            }
        }
        loadTask = task
    }

    /// Resolve the next track's stream URL ahead of time so the transition
    /// between songs is seamless — the same idea as the phone app's
    /// successor pre-cache.
    private var prefetched: [String: URL] = [:]
    private func prefetchNext() {
        guard queue.indices.contains(currentIndex + 1) else { return }
        let next = queue[currentIndex + 1]
        guard prefetched[next.id] == nil else { return }
        Task { [weak self] in
            guard let url = try? await InnerTube.playbackURL(videoId: next.id) else { return }
            self?.prefetched[next.id] = url
        }
    }

    // MARK: - Time observation

    private func addPeriodicTimeObserver() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentTime = time.seconds
                if let item = self.player.currentItem,
                   item.duration.seconds.isFinite, item.duration.seconds > 0 {
                    self.duration = item.duration.seconds
                }
                self.updateNowPlayingElapsed()
            }
        }
    }

    // MARK: - Now Playing / lock screen

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { _ in
            Task { @MainActor in self.player.play(); self.isPlaying = true }
            return .success
        }
        center.pauseCommand.addTarget { _ in
            Task { @MainActor in self.player.pause(); self.isPlaying = false }
            return .success
        }
        center.nextTrackCommand.addTarget { _ in
            Task { @MainActor in self.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { _ in
            Task { @MainActor in self.previous() }
            return .success
        }
    }

    private func updateNowPlaying() {
        var info: [String: Any] = [:]
        if let track = currentTrack {
            info[MPMediaItemPropertyTitle] = track.title
            info[MPMediaItemPropertyArtist] = track.artists
            if let album = track.album {
                info[MPMediaItemPropertyAlbumTitle] = album
            }
            if let url = track.thumbnail {
                // Album art: load asynchronously so the lock screen picks it up.
                Task {
                    if let (data, _) = try? await URLSession.shared.data(from: url),
                       let image = UIImage(data: data) {
                        await MainActor.run {
                            if var info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
                                info[MPMediaItemPropertyArtwork] =
                                    MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                            }
                        }
                    }
                }
            }
        }
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func updateNowPlayingElapsed() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
