import Foundation
import AVFoundation
import MediaPlayer
import Combine

/// The playback engine — an AVPlayer wrapper with a queue, mirroring the
/// role of the Android app's ExoPlayer-based PlaybackService.
///
/// Handles: queue management with shuffle and repeat, next-track preloading,
/// failure recovery (a track that fails to resolve is skipped after a short
/// retry), Now Playing info on the lock screen, and remote command center
/// controls. Background audio comes from the `audio` UIBackgroundModes entry
/// in Info.plist.
@MainActor
final class PlayerViewModel: NSObject, ObservableObject {
    enum RepeatMode: String {
        case off, all, one
    }

    @Published var queue: [InnerTube.Track] = []
    @Published var currentIndex: Int = -1
    @Published var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var repeatMode: RepeatMode = .off {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "repeatMode") }
    }
    @Published var shuffleEnabled: Bool = UserDefaults.standard.bool(forKey: "shuffle") {
        didSet {
            UserDefaults.standard.set(shuffleEnabled, forKey: "shuffle")
            if shuffleEnabled { shuffleQueue() } else { unshuffleQueue() }
        }
    }

    private var player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var loadTask: Task<Void, Never>?
    /// Maps shuffled order back to the original submission order.
    private var originalOrder: [InnerTube.Track] = []

    var currentTrack: InnerTube.Track? {
        guard queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    override init() {
        super.init()
        repeatMode = RepeatMode(rawValue: UserDefaults.standard.string(forKey: "repeatMode") ?? "") ?? .off
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
        setupRemoteCommands()
        addPeriodicTimeObserver()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleTrackEnd() }
        }
        // Play/pause state must track interruptions (phone call, Siri…).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        }
    }

    // MARK: - Queue

    func play(_ tracks: [InnerTube.Track], startIndex: Int = 0) {
        originalOrder = tracks
        queue = tracks
        currentIndex = startIndex
        loadAndPlayCurrent()
    }

    func play(_ track: InnerTube.Track) {
        play([track], startIndex: 0)
    }

    func append(_ track: InnerTube.Track) {
        queue.append(track)
        originalOrder.append(track)
    }

    func remove(at index: Int) {
        guard queue.indices.contains(index) else { return }
        queue.remove(at: index)
        if index < currentIndex { currentIndex -= 1 }
    }

    func clearQueue() {
        loadTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        queue = []
        originalOrder = []
        currentIndex = -1
        isPlaying = false
        currentTime = 0
        duration = 0
        updateNowPlaying()
    }

    private func shuffleQueue() {
        guard queue.count > 1, let current = currentTrack else { return }
        var remaining = queue.filter { $0.id != current.id }
        remaining.shuffle()
        queue = [current] + remaining
        currentIndex = 0
    }

    private func unshuffleQueue() {
        guard !originalOrder.isEmpty else { return }
        let current = currentTrack
        queue = originalOrder
        currentIndex = current.flatMap { queue.firstIndex(of: $0) } ?? 0
    }

    func next(auto: Bool = false) {
        if repeatMode == .one, auto {
            seek(to: 0)
            player.play()
            return
        }
        guard queue.indices.contains(currentIndex + 1) else {
            if repeatMode == .all, !queue.isEmpty {
                currentIndex = 0
                loadAndPlayCurrent()
            } else if !auto {
                errorMessage = "End of queue"
                isPlaying = false
            }
            return
        }
        currentIndex += 1
        loadAndPlayCurrent()
    }

    private func handleTrackEnd() {
        next(auto: true)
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
        if isPlaying {
            player.pause()
            isPlaying = false
        } else if player.currentItem != nil {
            player.play()
            isPlaying = true
        } else if !queue.isEmpty {
            currentIndex = max(0, currentIndex)
            loadAndPlayCurrent()
        }
    }

    func seek(to seconds: TimeInterval) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        updateNowPlayingElapsed()
    }

    private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw)
        else { return }
        switch type {
        case .began:
            isPlaying = false
        case .ended:
            if let optRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt,
               AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume) {
                player.play()
                isPlaying = true
            }
        @unknown default:
            break
        }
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
            var lastError: Error?
            // One retry: stream URLs expire and the visitor token can go
            // stale between sessions; a single re-resolve fixes both.
            for attempt in 0..<2 {
                do {
                    let url = try await InnerTube.playbackURL(videoId: track.id)
                    guard !Task.isCancelled else { return }
                    let item = AVPlayerItem(url: url)
                    player.replaceCurrentItem(with: item)
                    player.play()
                    isPlaying = true
                    isLoading = false
                    if item.duration.seconds.isFinite, item.duration.seconds > 0 {
                        self.duration = item.duration.seconds
                    }
                    updateNowPlaying()
                    prefetchNext()
                    return
                } catch is CancellationError {
                    return
                } catch {
                    lastError = error
                }
            }
            guard !Task.isCancelled else { return }
            isLoading = false
            isPlaying = false
            errorMessage = lastError?.localizedDescription
            updateNowPlaying()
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
            Task { @MainActor in self.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { _ in
            Task { @MainActor in self.togglePlayPause() }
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
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: posEvent.positionTime) }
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
                let trackId = track.id
                Task { [weak self] in
                    if let (data, _) = try? await URLSession.shared.data(from: url),
                       let image = UIImage(data: data) {
                        await MainActor.run { [weak self] in
                            // Only apply if this track is still the current one.
                            guard self?.currentTrack?.id == trackId else { return }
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
