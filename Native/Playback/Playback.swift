import AVFoundation
import MediaPlayer
import SwiftUI

enum PlaybackMode: String, CaseIterable {
  case queue, one, shuffle, sequential
  var icon: String {
    switch self {
    case .queue: return "repeat"
    case .one: return "repeat.1"
    case .shuffle: return "shuffle"
    case .sequential: return "arrow.right"
    }
  }
  var title: String {
    switch self {
    case .queue: return "列表循环"
    case .one: return "单曲循环"
    case .shuffle: return "随机播放"
    case .sequential: return "顺序播放"
    }
  }
}

@MainActor final class Playback: ObservableObject {
  @Published var current: Song?
  @Published var isPlaying = false
  @Published private(set) var queue: [Song] = []
  @Published private(set) var index = 0
  @Published private(set) var elapsed = 0.0
  @Published private(set) var duration = 0.0
  @Published private(set) var loading = false
  @Published private(set) var errorMessage: String?
  @Published private(set) var cacheMessage: String?
  @Published private(set) var caching = false
  @Published private(set) var offline = false
  @Published private(set) var sleepUntil: Date?
  @Published private(set) var sleepAfterTrack = false
  @Published var mode =
    PlaybackMode(rawValue: UserDefaults.standard.string(forKey: "playback.mode") ?? "") ?? .queue
  { didSet {
    defaults.set(mode.rawValue, forKey: "playback.mode")
    if oldValue != .shuffle && mode == .shuffle && queue.indices.contains(index) {
      let remaining = queue.enumerated().compactMap { $0.offset == index ? nil : $0.element }
      queue = [queue[index]] + groupedShuffle(remaining)
      index = 0
    }
  } }

  @Published var preciseSeeking = UserDefaults.standard.bool(forKey: "playback.preciseSeeking") {
    didSet { UserDefaults.standard.set(preciseSeeking, forKey: "playback.preciseSeeking") }
  }
  var resolve: ((Song) async throws -> URL)?
  var resolveMedia: ((Song) async throws -> (url: URL, match: Song, source: String, quality: String?))?
  var cached: ((Song, URL) -> Void)?
  var downloadFromPool: ((Song) async throws -> (URL, String))?
  private let player = AVPlayer()
  @Published private(set) var generation = UUID()
  @Published private(set) var lyricVersion: LyricVersion?
  private var seekClock = PlaybackSeekClock()
  private var wantsAudio = false, interrupted = false, finished = false
  private var lyricTask: Task<Void, Never>?
  private var lyricsIdentity: Song?
  private var source: URL?, artwork: MPMediaItemArtwork?
  private var loadTask: Task<Void, Never>?, artworkTask: Task<Void, Never>?,
    sleepTask: Task<Void, Never>?
  private var transfers: [URL: Task<Void, Never>] = [:]
  private var status: NSKeyValueObservation?, control: NSKeyValueObservation?
  private final class Observers {
    var clock: Any?, player: AVPlayer?
    var notices: [NSObjectProtocol] = [], commands: [(MPRemoteCommand, Any)] = []
    deinit {
      if let clock { player?.removeTimeObserver(clock) }
      notices.forEach { NotificationCenter.default.removeObserver($0) }
      commands.forEach { $0.0.removeTarget($0.1) }
    }
  }
  private let observers = Observers()
  private let defaults: UserDefaults
  private var counts: [String: Int]
  private var countedGeneration: UUID?
  private func countKey(_ song: Song) -> String { (song.platform ?? "") + "\u{0}" + song.id }
  func playCount(for song: Song) -> Int { counts[countKey(song), default: 0] }
  func groupedShuffle(_ songs: [Song]) -> [Song] {
    let buckets = Dictionary(grouping: songs, by: playCount(for:))
    return buckets.keys.sorted().flatMap { buckets[$0, default: []].shuffled() }
  }
  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    counts = defaults.dictionary(forKey: "playback.counts") as? [String: Int] ?? [:]
    mode = PlaybackMode(rawValue: defaults.string(forKey: "playback.mode") ?? "") ?? .queue
    observers.player = player
    observers.clock = player.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: 0.075, preferredTimescale: 600), queue: .main
    ) { [weak self] _ in Task { @MainActor in self?.tick() } }
    control = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
      Task { @MainActor in self?.refresh() }
    }
    let nc = NotificationCenter.default
    for name in [
      Notification.Name.AVPlayerItemDidPlayToEndTime, .AVPlayerItemFailedToPlayToEndTime,
    ] {
      observers.notices.append(
        nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
          let item = note.object as? AVPlayerItem
          Task { @MainActor in
            guard let self, let item, self.player.currentItem === item else { return }
            if name == .AVPlayerItemDidPlayToEndTime { self.ended() } else { self.fail(item.error) }
          }
        })
    }
    observers.notices.append(
      nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
        [weak self] n in
        let type = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        let options = n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        Task { @MainActor in
          guard let self else { return }
          if type == AVAudioSession.InterruptionType.began.rawValue {
            let resume = self.wantsAudio
            self.pause()
            self.interrupted = resume
          } else if self.interrupted {
            self.interrupted = false
            if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
              self.resume()
            }
          }
        }
      })
    observers.notices.append(
      nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) {
        [weak self] n in
        if n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
          == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
        {
          Task { @MainActor in self?.pause() }
        }
      })
    let center = MPRemoteCommandCenter.shared()
    func bind(_ cmd: MPRemoteCommand, _ action: @escaping @MainActor (Playback) -> Void) {
      cmd.isEnabled = true
      observers.commands.append(
        (
          cmd,
          cmd.addTarget { [weak self] _ in
            Task { @MainActor in if let self { action(self) } }
            return .success
          }
        ))
    }
    bind(center.playCommand) { $0.resume() }
    bind(center.pauseCommand) { $0.pause() }
    bind(center.togglePlayPauseCommand) { $0.toggle() }
    bind(center.nextTrackCommand) { $0.next() }
    bind(center.previousTrackCommand) { $0.previous() }
    let seek = center.changePlaybackPositionCommand
    observers.commands.append(
      (
        seek,
        seek.addTarget { [weak self] event in
          guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
            return .commandFailed
          }
          Task { @MainActor in self?.seek(position) }
          return .success
        }
      ))
  }
  deinit {
    loadTask?.cancel()
    lyricTask?.cancel()
    artworkTask?.cancel()
    sleepTask?.cancel()
    transfers.values.forEach { $0.cancel() }
  }
  func play(_ songs: [Song], index: Int) {
    guard songs.indices.contains(index) else { return }
    if mode == .shuffle {
      queue = [songs[index]] + groupedShuffle(songs.enumerated().compactMap { $0.offset == index ? nil : $0.element })
      select(0)
    } else {
      queue = songs
      select(index)
    }
  }
  func select(_ i: Int) {
    guard queue.indices.contains(i) else { return }
    let song = queue[i]
    let token = UUID()
    generation = token
    loadTask?.cancel()
    lyricTask?.cancel()
    artworkTask?.cancel()
    status = nil
    player.pause()
    player.replaceCurrentItem(with: nil)
    index = i
    seekClock = PlaybackSeekClock()
    lyricVersion = LyricSelection.read(LyricSelection.file(for: song))
    current = song
    if let lyricVersion { current?.lyrics = lyricVersion.text }
    lyricsIdentity = nil
    elapsed = 0
    duration = 0
    source = nil
    artwork = nil
    errorMessage = nil
    cacheMessage = nil
    finished = false
    interrupted = false
    wantsAudio = true
    loading = true
    isPlaying = false
    let local = song.requestedQuality == nil ? PlaybackFiles.existing(song) : nil
    offline = local != nil || (song.requestedQuality == nil && song.url?.isFileURL == true)
    caching = transfers[PlaybackFiles.folder(song)] != nil
    nowPlaying()
    fetchArt(song.artwork, token)
    loadTask = Task { [weak self] in
      guard let self else { return }
      do {
        let url: URL
        var lyricSong = song
        if let local {
          url = local
        } else if song.requestedQuality == nil, let supplied = song.url, supplied.isFileURL {
          url = supplied
        } else if let resolveMedia = self.resolveMedia {
          let media = try await resolveMedia(song)
          guard self.generation == token else { return }
          url = media.url
          lyricSong = media.match
          self.current?.audioSource = media.source
          if song.requestedQuality != nil { self.current?.quality = media.quality }
          if self.queue.indices.contains(self.index), self.queue[self.index].id == song.id {
            self.queue[self.index].audioSource = media.source
          }
        } else if song.requestedQuality != nil {
          throw URLError(.resourceUnavailable)
        } else if let resolve = self.resolve {
          url = try await resolve(song)
        } else if let supplied = song.url {
          url = supplied
        } else {
          throw URLError(.resourceUnavailable)
        }
        guard self.generation == token else { return }
        self.source = url
        self.lyricsIdentity = lyricSong
        self.offline = url.isFileURL
        let asset = AVURLAsset(
          url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: self.preciseSeeking])
        let item = AVPlayerItem(asset: asset)
        self.player.replaceCurrentItem(with: item)
        self.fetchDefaultLyrics(lyricSong, token: token)
        self.status = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
          Task { @MainActor in
            guard let self, self.generation == token else { return }
            if item.status == .failed {
              self.fail(item.error)
            } else {
              self.tick()
              self.refresh()
              self.nowPlaying()
            }
          }
        }
        if self.wantsAudio { self.startAudio() }

      } catch { if self.generation == token { self.fail(error) } }
    }
  }
  private func fetchDefaultLyrics(_ song: Song, token: UUID) {
    guard lyricVersion == nil else { return }
    lyricTask = Task { @MainActor [weak self] in
      await SourceCatalog.applyLyrics(for: song, isCurrent: {
        self?.generation == token && self?.lyricVersion == nil
      }, apply: { text in
        guard let self else { return }
        self.current?.lyrics = text
        self.queue[self.index].lyrics = text
      })
    }
  }

  func chooseLyrics(_ version: LyricVersion?, token: UUID) throws {
    guard generation == token, let song = current else { throw CancellationError() }
    try LyricSelection.save(version, to: LyricSelection.file(for: song))
    lyricTask?.cancel()
    lyricVersion = version
    current?.lyrics = version?.text ?? queue[index].lyrics
    if version == nil, let lyricsIdentity { fetchDefaultLyrics(lyricsIdentity, token: token) }
  }

  private func startAudio() {
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default)
      try session.setActive(true)
      player.play()
      refresh()
    } catch { fail(error) }
  }
  private func fail(_ error: Error?) {
    pause()
    errorMessage = error.map { L10n.message(for: $0) } ?? "音频无法播放，请检查音源后重试。"
  }
  func recordPlaybackStart() {
    guard let current, countedGeneration != generation else { return }
    countedGeneration = generation
    counts[countKey(current), default: 0] += 1
    defaults.set(counts, forKey: "playback.counts")
  }
  private func refresh() {
    let playing = wantsAudio && player.timeControlStatus == .playing
    if playing { recordPlaybackStart() }
    if isPlaying != playing {
      isPlaying = playing
      nowPlaying()

    }
    loading =
      wantsAudio && !playing && errorMessage == nil
      && (player.currentItem?.status != .readyToPlay
        || player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
  }
  private func tick() {
    guard let item = player.currentItem else { return }
    let d = item.duration.seconds
    let t = player.currentTime().seconds
    if d.isFinite, d > 0, duration != d {
      duration = d
      nowPlaying()
    }
    if seekClock.acceptsSample, t.isFinite, elapsed != max(0, t) { elapsed = max(0, t) }
  }
  func toggle() { wantsAudio ? pause() : resume() }
  func pause() {
    interrupted = false
    wantsAudio = false
    player.pause()
    isPlaying = false
    loading = false
    nowPlaying()
  }
  func resume() {
    guard current != nil else { return }
    if errorMessage != nil || finished {
      select(index)
      return
    }
    wantsAudio = true
    if player.currentItem != nil { startAudio() } else { loading = true }
  }
  func seek(_ seconds: Double) {
    guard seconds.isFinite, duration > 0 else { return }
    let target = min(duration, max(0, seconds))
    let time = CMTime(seconds: target, preferredTimescale: 600)
    finished = false
    elapsed = target
    let tolerance = preciseSeeking ? CMTime.zero : CMTime(seconds: 0.1, preferredTimescale: 600)
    let request = seekClock.begin()
    player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
      Task { @MainActor in
        guard let self, self.seekClock.finish(request) else { return }
        self.tick()
        self.nowPlaying()
      }
    }
    nowPlaying()
  }
  func next() {
    guard !queue.isEmpty else { return }
    if mode == .shuffle && index == queue.count - 1 {
      queue = groupedShuffle(queue)
      select(0)
    } else { select((index + 1) % queue.count) }
  }
  func previous() {
    guard !queue.isEmpty else { return }
    select((index + queue.count - 1) % queue.count)
  }
  private func ended() {
    if sleepAfterTrack || (mode == .sequential && index == queue.count - 1) {
      if sleepAfterTrack { sleep(minutes: nil) }
      finished = true
      pause()
    } else if wantsAudio {
      mode == .one ? select(index) : next()
    }
  }
  func remove(at i: Int) {
    guard queue.indices.contains(i) else { return }
    queue.remove(at: i)
    if queue.isEmpty {
      clear()
    } else if i == index {
      select(min(i, queue.count - 1))
    } else if i < index {
      index -= 1
      nowPlaying()
    }
  }
  func enqueue(_ songs: [Song]) {
    if mode == .shuffle && queue.indices.contains(index) {
      queue = Array(queue.prefix(index + 1)) + groupedShuffle(Array(queue.dropFirst(index + 1)) + songs)
    } else { queue.append(contentsOf: songs) }
  }
  func clear() {
    generation = UUID()
    loadTask?.cancel()
    lyricTask?.cancel()
    artworkTask?.cancel()
    status = nil
    seekClock = PlaybackSeekClock()
    lyricVersion = nil
    current = nil
    queue = []
    index = 0
    pause()
    player.replaceCurrentItem(with: nil)
    source = nil
    elapsed = 0
    duration = 0
    offline = false
    caching = false
    cacheMessage = nil
    errorMessage = nil
    sleep(minutes: nil)
  }
  func sleep(minutes: Int?) {
    sleepTask?.cancel()
    sleepAfterTrack = false
    sleepUntil = nil
    guard let minutes, (1...1440).contains(minutes) else { return }
    sleepUntil = Date().addingTimeInterval(Double(minutes) * 60)
    sleepTask = Task { [weak self] in
      do {
        try await Task.sleep(nanoseconds: UInt64(minutes) * 60_000_000_000)
        self?.pause()
        self?.sleepUntil = nil
      } catch {}
    }
  }
  func sleepAtEnd() {
    sleep(minutes: nil)
    sleepAfterTrack = true
  }
  func cacheCurrent() {
    guard var song = current, song.requestedQuality == nil, let source, !source.isFileURL else { return }
    // Keep the library default distinct from the removable lyric override.
    song.lyrics = queue[index].lyrics
    let key = PlaybackFiles.folder(song)
    if let url = PlaybackFiles.existing(song) {
      offline = true
      cached?(song, url)
      return
    }
    guard transfers[key] == nil else { return }
    let lyricLookup = lyricsIdentity ?? song
    caching = true
    cacheMessage = nil
    transfers[key] = Task { [weak self] in
      do {
        var saved = song
        let url: URL
        do { url = try await PlaybackFiles.save(song, source: source) }
        catch {
          try Task.checkCancellation()
          guard let fallback = self?.downloadFromPool else { throw error }
          let result = try await fallback(song)
          url = result.0; saved.audioSource = result.1
        }
        if self?.current.map(PlaybackFiles.folder) == key { self?.offline = true }
        self?.cached?(saved, url)
        if saved.lyrics?.isEmpty != false {
          let currentLyrics = self.flatMap { p in
            p.queue.indices.contains(p.index) && PlaybackFiles.folder(p.queue[p.index]) == key
              ? p.queue[p.index].lyrics : nil
          }
          let text: String?
          if let currentLyrics { text = currentLyrics } else { text = try? await SourceCatalog.lyrics(lyricLookup) }
          if let text, !text.isEmpty, FileManager.default.fileExists(atPath: url.path) {
            saved.lyrics = text; self?.cached?(saved, url)
          }
        }
      } catch {
        if self?.current.map(PlaybackFiles.folder) == key {
          self?.cacheMessage = L10n.message(for: error)
        }
      }
      self?.transfers[key] = nil
      if self?.current.map(PlaybackFiles.folder) == key { self?.caching = false }
    }
  }
  func refreshArtwork(_ lookup: (Song) -> URL?) {
    for i in queue.indices { if let art = lookup(queue[i]) { queue[i].artwork = art } }
    guard let song = current, let art = lookup(song), art != song.artwork else { return }
    current?.artwork = art; artworkTask?.cancel(); fetchArt(art, generation)
  }
  private func fetchArt(_ url: URL?, _ token: UUID) {
    guard let url else { return }
    artworkTask = Task { [weak self] in
      do {
        let data: Data
        if url.isFileURL {
          data = try await Task.detached { try Data(contentsOf: url) }.value
        } else {
          data = try await URLSession.shared.data(from: url).0
        }
        guard self?.generation == token, let image = UIImage(data: data), image.size.width > 0
        else { return }
        self?.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        self?.nowPlaying()
      } catch {}
    }
  }
  private func nowPlaying() {
    let center = MPNowPlayingInfoCenter.default()
    guard let current else {
      center.nowPlayingInfo = nil
      return
    }
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: current.title, MPMediaItemPropertyArtist: current.artist,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
      MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
      MPNowPlayingInfoPropertyPlaybackQueueIndex: index,
      MPNowPlayingInfoPropertyPlaybackQueueCount: queue.count,
    ]
    if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
    if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
    center.nowPlayingInfo = info
  }
}
