import AppKit
import UniformTypeIdentifiers
import Combine
import Foundation
import LxSourceKit
import MediaPlayer

enum PlayMode: String, CaseIterable, Identifiable {
  case loopAll, loopOne, shuffle

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .loopAll: return "列表循环"
    case .loopOne: return "单曲循环"
    case .shuffle: return "随机播放"
    }
  }

  var symbol: String {
    switch self {
    case .loopAll: return "repeat"
    case .loopOne: return "repeat.1"
    case .shuffle: return "shuffle"
    }
  }

  var next: PlayMode {
    let all = Self.allCases
    guard let index = all.firstIndex(of: self) else { return .loopAll }
    return all[(index + 1) % all.count]
  }
}
@MainActor
final class AppState: ObservableObject {

  struct LoadedSource: Identifiable {
    let id: String            // file name
    let url: URL
    let info: LXEngine.ScriptInfo
    let engines: [String: LXEngine.SourceEntry]
  }

  struct ResolvedTrack {
    let song: Song
    let url: URL
    let quality: String
    let sourceName: String
    let originalPlatform: Platform

    var switchedPlatform: Bool { song.platform != originalPlatform }
  }

  private struct AttemptSuccess {
    let url: URL
    let quality: String
  }

  private struct ResolveAttempt {
    let source: LoadedSource
    let song: Song
    let qualities: [String]
    let delay: TimeInterval
  }

  private enum ResolveEvent {
    case primary(source: LoadedSource, result: Result<AttemptSuccess, Error>)
    case searchResult(platform: Platform, songs: [Song])
    case hedge
    case otherSources
    case fallback(attempt: ResolveAttempt, result: Result<AttemptSuccess, Error>)
  }
  enum Section: Hashable { case search, downloads, sources, library, nowPlaying }

  @Published var section: Section? = .search
  @Published var keyword = "" {
    didSet { scheduleDebouncedSearch() }
  }
  @Published var platform: Platform = .kg {
    didSet {
      syncAfterSourceChange()
      pruneEngines(keeping: activeSourceID)
      if !suppressPlatformSearch, oldValue != platform,
         !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        search()
      }
    }
  }
  @Published var songs: [Song] = []
  @Published var selection: Song.ID?
  @Published var isSearching = false
  @Published var message = "导入音源后即可搜索与播放"
  @Published var currentSong: Song?
  @Published var lyrics: [LyricLine] = []
  @Published var lyricIndex: Int?
  @Published var quality = "320k"
  /// Quality of the stream that actually resolved last; can differ from the
  /// preferred quality when a fallback platform or lower quality was used.
  @Published var activeQuality = "320k"
  @Published var loadedSources: [LoadedSource] = []
  @Published var activeSourceID: String? {
    didSet {
      if let id = activeSourceID {
        UserDefaults.standard.set(id, forKey: Key.source)
      }
      syncAfterSourceChange()
      pruneEngines(keeping: activeSourceID)
    }
  }
  @Published var showLyricPanel = false {
    didSet { lyricPanel.setVisible(showLyricPanel, state: self) }
  }
  /// Write cover + lyrics into the downloaded file (MP3) or beside it (FLAC/M4A).
  /// Inline import row (no modal): a sheet attached to a pane that an import
  /// rebuilds can stay presented, and a paste-a-URL task never needed a modal.
  @Published var showingImportField = false
  @Published var importURL = ""
  @Published var isImporting = false
  @Published var embedTags: Bool = (UserDefaults.standard.object(forKey: "embedTags") as? Bool) ?? true {
    didSet { UserDefaults.standard.set(embedTags, forKey: "embedTags") }
  }
  /// Also write `.lrc` lyrics and cover image next to the audio file.
  @Published var saveSidecars: Bool = (UserDefaults.standard.object(forKey: "saveSidecars") as? Bool) ?? false {
    didSet { UserDefaults.standard.set(saveSidecars, forKey: "saveSidecars") }
  }
  @Published var playlistInput = ""
  @Published var showingPlaylistImport = false
  @Published var isBatchPreparing = false
  @Published var batchTotal = 0
  @Published var batchDone = 0
  @Published var batchFailed = 0
  @Published private(set) var activeDownloadCount = 0
  @Published private(set) var downloadTaskCount = 0
  @Published var checked: Set<String> = []
  @Published var playMode: PlayMode = .loopAll {
    didSet { UserDefaults.standard.set(playMode.rawValue, forKey: Key.playMode) }
  }

  let library = LibraryStore.shared
  let audio = AudioEngine()
  let lyricPanel = LyricPanelController()
  let downloads = DownloadManager()

  private var engines: [String: LXEngine] = [:]
  private var loadingEngines: [String: Task<LXEngine?, Never>] = [:]
  private var playTask: Task<Void, Never>?
  private var suppressPlatformSearch = false
  private var persistentNotice: String?
  private var batchTask: Task<Void, Never>?
  private var batchGeneration = 0
  private var bag: Set<AnyCancellable> = []
  private var searchTask: Task<Void, Never>?
  private var debounceTask: Task<Void, Never>?
  private var idleRelease: Task<Void, Never>?
  private struct PlayEntry {
    let song: Song
    let localPath: String?
  }
  private var playContext: [PlayEntry]?
  private var currentLocalPath: String?
  private let storeDirectory: URL

  /// Cached metadata so startup does not have to execute every 音源 script.
  private struct SourceMeta: Codable {
    struct Entry: Codable {
      let type: String
      let actions: [String]
      let qualitys: [String]
    }
    let name: String
    let version: String
    let author: String
    let homepage: String
    let size: Int
    let modified: Double
    let engines: [String: Entry]
  }

  private enum Key {
    static let platform = "preferredPlatform"
    static let quality = "preferredQuality"
    static let section = "preferredSection"
    static let source = "activeSourceID"
    static let playMode = "playMode"
  }

  init() {
    Migration.runIfNeeded()
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    storeDirectory = base.appendingPathComponent("Cadence/Sources", isDirectory: true)
    try? FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)

    audio.$position
      .receive(on: RunLoop.main)
      .sink { [weak self] position in
        guard let self else { return }
        self.lyricIndex = LRC.currentIndex(in: self.lyrics, at: position)
        self.refreshNowPlayingElapsed()
      }
      .store(in: &bag)

    audio.$isPlaying
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] playing in
        guard let self else { return }
        self.updateNowPlayingRate(playing)
        if playing, let song = self.currentSong {
          self.message = self.persistentNotice ?? "正在播放：\(song.name)"
        }
      }
      .store(in: &bag)

    audio.$progress
      .receive(on: RunLoop.main)
      .sink { [weak self] progress in
        guard let self, self.audio.isLoading, progress > 0, let song = self.currentSong else { return }
        self.message = self.persistentNotice ?? "缓冲《\(song.name)》\(Int(progress * 100))%"
      }
      .store(in: &bag)

    audio.$completionCount
      .dropFirst()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in self?.handleTrackEnded() }
      .store(in: &bag)

    downloads.$items
      .map { items in items.filter { $0.state == .done }.count }
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] done in
        guard let self, done > 0, self.section == .downloads, !self.isBatchPreparing else { return }
        self.message = "下载完成 \(done) 首"
      }
      .store(in: &bag)
    downloads.$items
      .map { items in items.filter { $0.state == .queued || $0.state == .downloading }.count }
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] count in self?.activeDownloadCount = count }
      .store(in: &bag)
    downloads.$items
      .map(\.count)
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] count in self?.downloadTaskCount = count }
      .store(in: &bag)

    if let stored = UserDefaults.standard.string(forKey: Key.platform),
       let restored = Platform(rawValue: stored) {
      platform = restored
    }
    if let stored = UserDefaults.standard.string(forKey: Key.quality), !stored.isEmpty {
      quality = stored
    }
    activeQuality = quality
    if let stored = UserDefaults.standard.string(forKey: Key.playMode),
       let restored = PlayMode(rawValue: stored) {
      playMode = restored
    }
    if let stored = UserDefaults.standard.string(forKey: Key.section) {
      switch stored {
      case "downloads": section = .downloads
      case "sources": section = .sources
      case "library": section = .library
      case "nowPlaying": section = .nowPlaying
      default: section = .search
      }
    }
    // In menu-bar mode we are not resolving anything; drop the JS engine sooner.
    NotificationCenter.default.addObserver(
      forName: .cadenceWindowHidden,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.idleRelease?.cancel()
      self.idleRelease = Task { [weak self] in
        try? await Task.sleep(nanoseconds: 30_000_000_000)
        await MainActor.run {
          guard let self, !self.engines.isEmpty else { return }
          self.pruneEngines(keeping: nil)
          NSLog("音源引擎随窗口关闭释放")
        }
      }
    }

    configureRemoteCommands()
    persistPreferences()
  }

  private func persistPreferences() {
    Publishers.CombineLatest3(
      $platform.map(\.rawValue).removeDuplicates(),
      $quality.removeDuplicates(),
      $section.map { section in
        switch section {
        case .downloads: return "downloads"
        case .sources: return "sources"
        case .library: return "library"
        case .nowPlaying: return "nowPlaying"
        default: return "search"
        }
      }.removeDuplicates()
    )
    .sink { platform, quality, section in
      let defaults = UserDefaults.standard
      defaults.set(platform, forKey: Key.platform)
      defaults.set(quality, forKey: Key.quality)
      defaults.set(section, forKey: Key.section)
    }
    .store(in: &bag)
  }

  // MARK: - derived

  var activeSource: LoadedSource? {
    loadedSources.first { $0.id == activeSourceID } ?? loadedSources.first
  }

  /// Test hook: how many 音源 JS engines are alive right now.
  var liveEngineCount: Int { engines.count }

  var supportedPlatforms: [Platform] {
    guard let engines = activeSource?.engines else { return [] }
    return Platform.allCases.filter { engines[$0.rawValue] != nil }
  }

  func availableQualities(for platform: Platform) -> [String] {
    guard let entry = activeSource?.engines[platform.rawValue] else { return [] }
    let ordered = Platform.qualityOrder.filter { entry.qualitys.contains($0) }
    return ordered.isEmpty ? entry.qualitys : ordered
  }

  var sourceDirectory: URL { storeDirectory }

  /// Only the active 音源 keeps a live JS engine; the rest are released so their
  /// heaps go back to the system. Switching back reloads the script on demand.
  private var manifestURL: URL {
    storeDirectory.deletingLastPathComponent().appendingPathComponent("sources.json")
  }

  private func readManifest() -> [String: SourceMeta] {
    guard let data = try? Data(contentsOf: manifestURL),
          let decoded = try? JSONDecoder().decode([String: SourceMeta].self, from: data) else { return [:] }
    return decoded
  }

  private func writeManifest(_ manifest: [String: SourceMeta]) {
    guard let data = try? JSONEncoder().encode(manifest) else { return }
    try? data.write(to: manifestURL)
  }

  private func stamp(of url: URL) -> (size: Int, modified: Double) {
    let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
    return (values?.fileSize ?? 0, values?.contentModificationDate?.timeIntervalSince1970 ?? 0)
  }

  /// 音源 scripts often arm their own timers (heartbeats, card checks). Keeping a
  /// warm engine forever means that work never stops, so drop it after a while and
  /// rebuild on the next request — the reload costs well under a second.
  private func scheduleIdleRelease() {
    guard !engines.isEmpty || !loadingEngines.isEmpty else { return }
    idleRelease?.cancel()
    idleRelease = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 90_000_000_000)
      guard !Task.isCancelled else { return }
      await MainActor.run {
        guard let self else { return }
        self.audio.suspendIfIdle()
        guard !self.engines.isEmpty else { return }
        self.pruneEngines(keeping: nil)
        AppState.releaseMemoryToOS()
        print("idle     engines=\(self.engines.count)  rss=\(AppState.residentMB()) MB")
      }
    }
  }

  private func pruneEngines(keeping id: String?) {
    for key in engines.keys where key != id {
      engines[key] = nil
    }
  }

  private func engine(for source: LoadedSource) async -> LXEngine? {
    if let existing = engines[source.id] { return existing }
    if let loading = loadingEngines[source.id] { return await loading.value }
    let url = source.url
    let id = source.id
    let task = Task<LXEngine?, Never> {
      guard let script = try? String(contentsOf: url, encoding: .utf8),
            let engine = try? LXEngine() else { return nil }
      _ = try? await engine.load(script: script, fileName: id)
      return engine
    }
    loadingEngines[source.id] = task
    let engine = await task.value
    loadingEngines[source.id] = nil
    guard let engine else { return nil }
    engines[source.id] = engine
    scheduleIdleRelease()
    return engine
  }

  /// Ask malloc to hand free pages back — dropping a JSVirtualMachine frees the
  /// heap, but macOS keeps the arena resident until pressure relief runs.
  static func releaseMemoryToOS() {
    malloc_zone_pressure_relief(nil, 0)
  }

  static func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return 0 }
    return Double(info.resident_size) / 1024 / 1024
  }

  private func syncAfterSourceChange() {
    if !supportedPlatforms.contains(platform), let first = supportedPlatforms.first {
      suppressPlatformSearch = true
      platform = first
      suppressPlatformSearch = false
    }
    quality = availableQualities(for: platform).first ?? "128k"
  }

  // MARK: - sources

  func loadSourcesFromDisk() async {
    let files = (try? FileManager.default.contentsOfDirectory(at: storeDirectory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]))?
      .filter { $0.pathExtension == "js" }
      .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []

    var manifest = readManifest()
    var loaded: [LoadedSource] = []
    var dirty = false

    for file in files {
      let id = file.lastPathComponent
      let stamp = stamp(of: file)
      if let cached = manifest[id],
         cached.size == stamp.size,
         abs(cached.modified - stamp.modified) < 1 {
        let entries = cached.engines.mapValues {
          LXEngine.SourceEntry(type: $0.type, actions: $0.actions, qualitys: $0.qualitys)
        }
        loaded.append(LoadedSource(
          id: id,
          url: file,
          info: LXEngine.ScriptInfo(
            name: cached.name, description: "", version: cached.version,
            author: cached.author, homepage: cached.homepage
          ),
          engines: entries
        ))
        continue
      }

      guard let script = try? String(contentsOf: file, encoding: .utf8),
            let engine = try? LXEngine(),
            let entries = try? await engine.load(script: script, fileName: id),
            !entries.isEmpty else {
        NSLog("音源 \(id) 初始化失败")
        continue
      }
      engines[id] = engine
      let info = engine.scriptInfo
      manifest[id] = SourceMeta(
        name: info.name, version: info.version, author: info.author, homepage: info.homepage,
        size: stamp.size, modified: stamp.modified,
        engines: entries.mapValues { .init(type: $0.type, actions: $0.actions, qualitys: $0.qualitys) }
      )
      dirty = true
      loaded.append(LoadedSource(id: id, url: file, info: info, engines: entries))
    }

    if dirty { writeManifest(manifest) }
    loadedSources = loaded
    if activeSourceID == nil || !loaded.contains(where: { $0.id == activeSourceID }) {
      if let stored = UserDefaults.standard.string(forKey: Key.source),
         loaded.contains(where: { $0.id == stored }) {
        activeSourceID = stored
      } else {
        activeSourceID = loaded.first?.id
      }
    }
    syncAfterSourceChange()
    pruneEngines(keeping: activeSourceID)
    if !loaded.isEmpty {
      message = "已加载 \(loaded.count) 个音源 · 支持 \(supportedPlatforms.map(\.displayName).joined(separator: "/"))"
    }
    scheduleIdleRelease()
  }

  func importSource() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.message = "选择 LX 音源脚本（.js）"
    panel.prompt = "导入"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      // Two scripts often share the file name "latest.js" — keep both.
      var destination = storeDirectory.appendingPathComponent(url.lastPathComponent)
      if FileManager.default.fileExists(atPath: destination.path),
         (try? String(contentsOf: destination, encoding: .utf8)) != (try? String(contentsOf: url, encoding: .utf8)) {
        let stem = url.deletingPathExtension().lastPathComponent
        destination = storeDirectory.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(4)).js")
      }
      if FileManager.default.fileExists(atPath: destination.path) {
        try FileManager.default.removeItem(at: destination)
      }
      try FileManager.default.copyItem(at: url, to: destination)
      Task { await loadSourcesFromDisk() }
    } catch {
      message = "导入失败：\(error.localizedDescription)"
    }
  }

  /// Import from a URL — the online 音源 indexes all publish "copy import link".
  /// Runs off the button action so the sheet can dismiss and animate out before the
  /// (main-thread, blocking) JavaScriptCore evaluation starts.
  func importSource(fromRemote urlString: String) async {
    let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
          ["http", "https"].contains(scheme) else {
      message = "链接无效"
      return
    }
    isImporting = true
    defer { isImporting = false }

    message = "正在下载音源脚本…"
    do {
      let (temporary, response) = try await URLSession.shared.download(from: url)
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
        message = "下载失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)）"
        return
      }
      var name = url.lastPathComponent.removingPercentEncoding ?? "source.js"
      if !name.lowercased().hasSuffix(".js") { name += ".js" }
      var destination = storeDirectory.appendingPathComponent(name)
      if FileManager.default.fileExists(atPath: destination.path) {
        destination = storeDirectory.appendingPathComponent("\(name.dropLast(3))-\(UUID().uuidString.prefix(4)).js")
      }
      try FileManager.default.moveItem(at: temporary, to: destination)

      message = "正在初始化「\(destination.lastPathComponent)」…"
      // Let the sheet finish dismissing before the evaluation blocks the main thread.
      try? await Task.sleep(nanoseconds: 120_000_000)
      await loadSourcesFromDisk()
      message = "已导入 \(destination.lastPathComponent)"
    } catch {
      message = "导入失败：\(error.localizedDescription)"
    }
  }

  func remove(_ source: LoadedSource) {
    try? FileManager.default.removeItem(at: source.url)
    engines[source.id] = nil
    var manifest = readManifest()
    manifest[source.id] = nil
    writeManifest(manifest)
    if activeSourceID == source.id { activeSourceID = nil }
    Task { await loadSourcesFromDisk() }
  }

  // MARK: - resolve with automatic platform switch

  /// Resolve a playable URL. When the song's own platform fails (e.g. QQ
  /// upstream 503), search the same track on other platforms the active 音源
  /// supports — QQ ↔ 网易云 first — and return the first version that resolves.
  func resolvePlayback(song: Song, requestedQuality: String) async throws -> ResolvedTrack {
    guard let activeSource else { throw ResolveFailure("请先导入音源脚本") }
    guard await engine(for: activeSource) != nil else {
      throw ResolveFailure("\(activeSource.info.name) 初始化失败")
    }
    guard let entry = activeSource.engines[song.platform.rawValue] else {
      throw ResolveFailure("当前音源不支持「\(song.platform.displayName)」")
    }
    try Task.checkCancellation()

    let originalPlatform = song.platform
    let primaryQualities = qualityCandidates(for: entry, requested: requestedQuality)
    let perAttemptTimeout: TimeInterval = 5.5
    let deadline = Date().addingTimeInterval(9)
    let hedgeDelay: TimeInterval = 0.45
    let platformStagger: TimeInterval = 0.35
    let otherSourceGateDelay: TimeInterval = 0.8
    var errors: [String] = []
    var candidatesFound = 0

    // Any loaded script that can resolve URLs can help when the active one is broken
    // on every platform; the active script is still tried first.
    let usableSources = loadedSources.filter { source in
      source.engines.values.contains { $0.actions.isEmpty || $0.actions.contains("musicUrl") }
    }
    let supportedPlatforms = Set(usableSources.flatMap { source in
      source.engines.compactMap { key, value -> Platform? in
        guard value.actions.isEmpty || value.actions.contains("musicUrl") else { return nil }
        return Platform(rawValue: key)
      }
    })
    let fallbackPlatforms = AutoSwitch.fallbackPlatforms(after: originalPlatform, supported: supportedPlatforms)
    let otherSources = Array(
      usableSources
        .filter { $0.id != activeSource.id }
        .sorted { sourceSize($0) < sourceSize($1) }
        .prefix(2)
    )
    let query = song.singer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? song.name
      : "\(song.name) \(song.singer)"

    let primaryAttempt = ResolveAttempt(
      source: activeSource,
      song: song,
      qualities: Array(primaryQualities.prefix(2)),
      delay: 0
    )

    let raced: ResolvedTrack? = await withTaskGroup(of: ResolveEvent.self) { group in
      group.addTask { [self] in
        let result = await self.runOnMain {
          await self.runAttempt(primaryAttempt, timeout: perAttemptTimeout)
        }
        return .primary(source: activeSource, result: result)
      }
      for platform in fallbackPlatforms {
        group.addTask {
          let results = (try? await MusicSearch.search(query, on: platform, limit: 10)) ?? []
          return .searchResult(platform: platform, songs: results)
        }
      }
      group.addTask {
        try? await Task.sleep(nanoseconds: UInt64(hedgeDelay * 1_000_000_000))
        return .hedge
      }
      group.addTask {
        let total = hedgeDelay + otherSourceGateDelay
        try? await Task.sleep(nanoseconds: UInt64(total * 1_000_000_000))
        return .otherSources
      }
      var primaryDone = false
      var hedgeReady = false
      var otherSourcesReady = false
      var pendingSearches = fallbackPlatforms.count
      var candidateByPlatform: [Platform: Song] = [:]
      var launchedActive = Set<Platform>()
      var launchedOther = Set<Platform>()
      var fallbackPending = 0

      while let event = await group.next() {
        switch event {
        case .primary(let source, let result):
          primaryDone = true
          if case .success(let ok) = result {
            group.cancelAll()
            return ResolvedTrack(
              song: song, url: ok.url, quality: ok.quality,
              sourceName: source.info.name, originalPlatform: originalPlatform
            )
          }
          if case .failure(let error) = result, !(error is CancellationError) {
            errors.append(Self.describe(error, platform: originalPlatform))
          }

        case .searchResult(let platform, let results):
          pendingSearches -= 1
          if let match = AutoSwitch.bestMatch(for: song, in: results) {
            candidateByPlatform[platform] = match
            candidatesFound += 1
          }

        case .hedge:
          hedgeReady = true

        case .otherSources:
          otherSourcesReady = true

        case .fallback(let attempt, let result):
          fallbackPending -= 1
          if case .success(let ok) = result {
            group.cancelAll()
            return ResolvedTrack(
              song: attempt.song, url: ok.url, quality: ok.quality,
              sourceName: attempt.source.info.name, originalPlatform: originalPlatform
            )
          }
          if case .failure(let error) = result, !(error is CancellationError) {
            errors.append(Self.describe(error, platform: attempt.song.platform))
          }
        }

        // Active 音源: start as soon as the primary failed or the hedge window passed.
        if hedgeReady || primaryDone {
          for (index, platform) in fallbackPlatforms.enumerated()
          where !launchedActive.contains(platform) && candidateByPlatform[platform] != nil {
            guard let match = candidateByPlatform[platform] else { continue }
            launchedActive.insert(platform)
            let attempts = fallbackAttempts(
              candidate: match,
              sources: [activeSource],
              requestedQuality: requestedQuality,
              platformDelay: Double(index) * platformStagger
            )
            fallbackPending += attempts.count
            for attempt in attempts {
              group.addTask { [self] in
                let result = await self.runOnMain {
                  await self.runAttempt(attempt, timeout: perAttemptTimeout)
                }
                return .fallback(attempt: attempt, result: result)
              }
            }
          }
        }

        // Backup scripts wait for the gate so a healthy active script never pays
        // their load cost (some scripts are 600 KB and slow to initialize).
        if otherSourcesReady, !otherSources.isEmpty {
          for (index, platform) in fallbackPlatforms.enumerated()
          where !launchedOther.contains(platform) && candidateByPlatform[platform] != nil {
            guard let match = candidateByPlatform[platform] else { continue }
            launchedOther.insert(platform)
            let attempts = fallbackAttempts(
              candidate: match,
              sources: otherSources,
              requestedQuality: requestedQuality,
              platformDelay: Double(index) * platformStagger
            )
            fallbackPending += attempts.count
            for attempt in attempts {
              group.addTask { [self] in
                let result = await self.runOnMain {
                  await self.runAttempt(attempt, timeout: perAttemptTimeout)
                }
                return .fallback(attempt: attempt, result: result)
              }
            }
          }
        }

        // If every active-script attempt already failed before the gate, open it early.
        let candidatesReady = pendingSearches == 0
        let activeAllLaunched = candidateByPlatform.keys.allSatisfy { launchedActive.contains($0) }
        if !otherSourcesReady, !otherSources.isEmpty, primaryDone, candidatesReady,
           activeAllLaunched, fallbackPending == 0 {
          otherSourcesReady = true
        }

        let hasUnlaunchedActive = candidateByPlatform.keys.contains { !launchedActive.contains($0) }
        let hasUnlaunchedOther = !otherSources.isEmpty && otherSourcesReady
          && candidateByPlatform.keys.contains { !launchedOther.contains($0) }
        if primaryDone, candidatesReady, !hasUnlaunchedActive, !hasUnlaunchedOther, fallbackPending == 0 {
          group.cancelAll()
          break
        }
      }
      return nil
    }

    if let raced { return raced }
    try Task.checkCancellation()

    // Still nothing: try other scripts on the original platform and any remaining quality.
    if Date() < deadline {
      var stageC: [ResolveAttempt] = []
      for source in otherSources {
        guard let candidateEntry = source.engines[song.platform.rawValue],
              candidateEntry.actions.isEmpty || candidateEntry.actions.contains("musicUrl") else { continue }
        let qualities = Array(qualityCandidates(for: candidateEntry, requested: requestedQuality).prefix(2))
        if !qualities.isEmpty {
          stageC.append(ResolveAttempt(source: source, song: song, qualities: qualities, delay: 0))
        }
      }
      let remaining = Array(primaryQualities.dropFirst(2).prefix(1))
      if !remaining.isEmpty {
        stageC.append(ResolveAttempt(source: activeSource, song: song, qualities: remaining, delay: 0))
      }
      for attempt in stageC {
        guard Date() < deadline else { break }
        try Task.checkCancellation()
        let remainingTime = max(1.5, min(perAttemptTimeout, deadline.timeIntervalSinceNow))
        let result = await runOnMain {
          await self.runAttempt(attempt, timeout: remainingTime)
        }
        if case .success(let ok) = result {
          return ResolvedTrack(
            song: attempt.song, url: ok.url, quality: ok.quality,
            sourceName: attempt.source.info.name, originalPlatform: originalPlatform
          )
        }
        if case .failure(let error) = result, !(error is CancellationError) {
          errors.append(Self.describe(error, platform: attempt.song.platform))
        }
      }
    }

    let first = errors.first ?? "未知错误"
    if candidatesFound == 0 {
      throw ResolveFailure("\(first)（其它平台没有匹配的歌曲）")
    }
    throw ResolveFailure("\(first)（已尝试其它平台均失败）")
  }

  private func fallbackAttempts(
    candidate: Song,
    sources: [LoadedSource],
    requestedQuality: String,
    platformDelay: TimeInterval
  ) -> [ResolveAttempt] {
    var attempts: [ResolveAttempt] = []
    for source in sources {
      guard let candidateEntry = source.engines[candidate.platform.rawValue],
            candidateEntry.actions.isEmpty || candidateEntry.actions.contains("musicUrl") else { continue }
      let qualities = Array(qualityCandidates(for: candidateEntry, requested: requestedQuality).prefix(2))
      guard !qualities.isEmpty else { continue }
      attempts.append(ResolveAttempt(source: source, song: candidate, qualities: qualities, delay: platformDelay))
    }
    return attempts
  }

  private func sourceSize(_ source: LoadedSource) -> Int {
    (try? source.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
  }

  /// LXEngine touches a main-thread-confined JSContext; child tasks must hop
  /// explicitly rather than relying on inherited isolation.
  nonisolated private func runOnMain<T>(_ operation: @escaping @MainActor () async -> T) async -> T {
    let task = Task { @MainActor in await operation() }
    return await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  private func runAttempt(_ attempt: ResolveAttempt, timeout: TimeInterval) async -> Result<AttemptSuccess, Error> {
    do {
      if attempt.delay > 0 {
        try await Task.sleep(nanoseconds: UInt64(attempt.delay * 1_000_000_000))
      }
      try Task.checkCancellation()
      guard let engine = await engine(for: attempt.source) else {
        throw ResolveFailure("\(attempt.source.info.name) 初始化失败")
      }
      try Task.checkCancellation()
      let attemptDeadline = Date().addingTimeInterval(timeout)
      var lastError: Error = ResolveFailure("音源不支持「\(attempt.song.platform.displayName)」")
      for quality in attempt.qualities {
        let remaining = attemptDeadline.timeIntervalSinceNow
        guard remaining > 0.2 else { break }
        try Task.checkCancellation()
        do {
          let url = try await resolveURL(engine: engine, song: attempt.song, quality: quality, timeout: remaining)
          return .success(AttemptSuccess(url: url, quality: quality))
        } catch {
          if Task.isCancelled || error is CancellationError { throw CancellationError() }
          lastError = error
        }
      }
      return .failure(lastError)
    } catch is CancellationError {
      return .failure(CancellationError())
    } catch {
      return .failure(error)
    }
  }

  private static func describe(_ error: Error, platform: Platform) -> String {
    let text = error.localizedDescription.replacingOccurrences(of: "bridge: ", with: "")
    return "\(platform.displayName)：\(text)"
  }

  private func qualityCandidates(for entry: LXEngine.SourceEntry, requested: String) -> [String] {
    let supported = entry.qualitys
    guard !supported.isEmpty else { return [requested] }
    let ordered = Platform.qualityOrder.filter { supported.contains($0) }
      + supported.filter { !Platform.qualityOrder.contains($0) }
    guard let index = ordered.firstIndex(of: requested) else {
      return ordered.isEmpty ? [requested] : ordered
    }
    let lower = Array(ordered[(index + 1)...])
    let higher = Array(ordered[..<index].reversed())
    return [requested] + lower + higher
  }

  private func resolveURL(engine: LXEngine, song: Song, quality: String, timeout: TimeInterval) async throws -> URL {
    let urlString = try await engine.resolve(
      source: song.platform.rawValue,
      quality: quality,
      musicInfo: song.musicInfo,
      timeout: timeout
    )
    guard let url = URL(string: urlString) else {
      throw ResolveFailure("音源返回的地址无效")
    }
    return url
  }

  /// Applies the outcome of a successful resolve, swapping the row and the
  /// platform tabs when a fallback platform actually plays.
  private func adoptResolvedTrack(_ resolved: ResolvedTrack, replacing original: Song) {
    activeQuality = resolved.quality
    let activeName = activeSource?.info.name ?? ""
    let sourceNote = resolved.sourceName.isEmpty || resolved.sourceName == activeName ? "" : "，\(resolved.sourceName)"

    guard resolved.song.platform != original.platform else {
      if resolved.sourceName != activeName, !resolved.sourceName.isEmpty {
        let note = "取链失败，已改用「\(resolved.sourceName)」：\(original.name)（\(resolved.quality)）"
        persistentNotice = note
        message = note
      }
      return
    }
    let previous = original.platform
    let matched = resolved.song

    if let index = songs.firstIndex(where: { $0.id == original.id }) {
      songs[index] = matched
    }
    currentSong = matched
    selection = matched.id

    let preferredQuality = quality
    suppressPlatformSearch = true
    platform = matched.platform
    suppressPlatformSearch = false
    if availableQualities(for: platform).contains(preferredQuality) {
      quality = preferredQuality
    }

    let note = "已自动换源：\(previous.displayName) → \(matched.platform.displayName) · \(matched.name)（\(resolved.quality)\(sourceNote)）"
    persistentNotice = note
    message = note

    let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard query.count >= 2 else { return }
    searchTask?.cancel()
    let target = matched.platform
    searchTask = Task { [weak self] in
      let results = (try? await MusicSearch.search(query, on: target, limit: 40)) ?? []
      guard !Task.isCancelled, let self else { return }
      guard self.platform == target,
            self.keyword.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
      var updated = results
      if !updated.contains(matched) { updated.insert(matched, at: 0) }
      self.songs = updated
      if self.currentSong?.id == matched.id {
        self.selection = matched.id
        self.message = note
      }
    }
  }

  // MARK: - search

  private func scheduleDebouncedSearch() {
    debounceTask?.cancel()
    let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.count >= 2 else { return }
    debounceTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 450_000_000)
      guard !Task.isCancelled else { return }
      await MainActor.run { self?.search() }
    }
  }

  func search() {
    let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    persistentNotice = nil
    checked.removeAll()
    let target = platform
    searchTask?.cancel()
    isSearching = true
    message = "在「\(target.displayName)」搜索…"
    searchTask = Task {
      do {
        let result = try await MusicSearch.search(text, on: target, limit: 40)
        guard !Task.isCancelled, target == platform, text == self.keyword.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        songs = result
        isSearching = false
        message = result.isEmpty ? "没有找到结果" : "「\(target.displayName)」· 找到 \(result.count) 首"
      } catch {
        guard !Task.isCancelled else { return }
        songs = []
        isSearching = false
        message = "「\(target.displayName)」搜索失败：\(error.localizedDescription)"
      }
    }
  }

  // MARK: - playback

  func play(_ song: Song) {
    playContext = nil
    startPlay(song, localPath: song.platform == .local ? song.localPath : nil)
  }

  /// Play a library row from its on-disk file while keeping the original song
  /// identity (platform badge, cover) for completed downloads.
  func play(_ item: LibraryItem) {
    playContext = library.items.map { PlayEntry(song: $0.song, localPath: $0.path) }
    startPlay(item.song, localPath: item.path)
  }

  private func startPlay(_ song: Song, localPath: String?) {
    playTask?.cancel()
    playTask = Task { [weak self] in await self?.playAsync(song, localPath: localPath) }
  }

  func cyclePlayMode() {
    playMode = playMode.next
    message = "播放模式：\(playMode.displayName)"
  }

  private func playAsync(_ song: Song, localPath: String?) async {
    guard !Task.isCancelled else { return }
    if let localPath {
      await playLocalAsync(song, localPath: localPath)
      return
    }
    guard let source = activeSource else {
      message = "请先导入音源脚本"
      return
    }
    guard let entry = source.engines[song.platform.rawValue] else {
      message = "当前音源不支持「\(song.platform.displayName)」"
      return
    }
    guard await engine(for: source) != nil else {
      message = "\(source.info.name) 初始化失败"
      return
    }
    guard !Task.isCancelled else { return }
    audio.stop()
    persistentNotice = nil
    currentLocalPath = nil
    currentSong = song
    lyrics = []
    lyricIndex = nil
    selection = song.id

    let qualities = entry.qualitys
    let chosen = qualities.contains(quality) ? quality : (Platform.qualityOrder.first { qualities.contains($0) } ?? qualities.last ?? "128k")
    self.quality = chosen
    message = "取链中（\(song.platform.displayName) · \(chosen)）…"

    do {
      let resolved = try await resolvePlayback(song: song, requestedQuality: chosen)
      guard !Task.isCancelled else { return }
      adoptResolvedTrack(resolved, replacing: song)
      let playing = resolved.song
      audio.play(url: resolved.url, title: playing.name)
      updateNowPlaying(playing)
      scheduleIdleRelease()
      loadLyrics(for: playing, localPath: nil)
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled else { return }
      message = "取链失败：\(error.localizedDescription)"
    }
  }

  private func playLocalAsync(_ song: Song, localPath: String) async {
    let url = URL(fileURLWithPath: localPath)
    guard FileManager.default.fileExists(atPath: localPath) else {
      message = "本地文件已丢失：\(url.lastPathComponent)"
      return
    }
    audio.stop()
    persistentNotice = nil
    currentSong = song
    currentLocalPath = localPath
    lyrics = []
    lyricIndex = nil
    selection = song.id
    activeQuality = song.platform == .local ? "本地" : "\(song.platform.displayName) · 本地"
    message = "正在播放：\(song.name)"
    audio.playFile(url, title: song.name)
    updateNowPlaying(song)
    scheduleIdleRelease()
    loadLyrics(for: song, localPath: localPath)
  }

  /// Local files prefer sidecar `.lrc` / embedded tags; everything else (and
  /// files without lyrics) falls back to the cross-source lyrics API.
  private func loadLyrics(for song: Song, localPath: String?) {
    Task { [weak self] in
      var lines: [LyricLine] = []
      if let localPath {
        let raw = await MediaProbe.lyricsText(path: localPath)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
          let parsed = LRC.parse(trimmed)
          lines = parsed.isEmpty ? [LyricLine(time: 0, text: trimmed)] : parsed
        }
      }
      if lines.isEmpty, let fetched = try? await LyricsAPI.fetch(for: song), !fetched.isEmpty {
        lines = fetched
      }
      guard let self, self.currentSong?.id == song.id, !lines.isEmpty else { return }
      self.lyrics = lines
    }
  }

  func playSelected() {
    guard let id = selection, let song = songs.first(where: { $0.id == id }) else { return }
    play(song)
  }

  private var currentEntries: [PlayEntry] {
    if let playContext { return playContext }
    return songs.map {
      PlayEntry(song: $0, localPath: $0.platform == .local ? $0.localPath : nil)
    }
  }

  private func currentIndex(in entries: [PlayEntry]) -> Int? {
    guard let current = currentSong else { return nil }
    if let localPath = currentLocalPath,
       let index = entries.firstIndex(where: { $0.localPath == localPath && $0.song.id == current.id }) {
      return index
    }
    return entries.firstIndex(where: { $0.song.id == current.id })
  }

  func step(_ offset: Int) {
    let entries = currentEntries
    guard !entries.isEmpty else { return }
    if offset > 0, playMode == .shuffle, entries.count > 1 {
      let current = currentIndex(in: entries)
      var pick = Int.random(in: 0..<entries.count)
      if pick == current { pick = (pick + 1) % entries.count }
      let entry = entries[pick]
      startPlay(entry.song, localPath: entry.localPath)
      return
    }
    let current = currentIndex(in: entries) ?? -1
    let next = (current + offset + entries.count) % entries.count
    let entry = entries[next]
    startPlay(entry.song, localPath: entry.localPath)
  }

  /// Called once when the audio drains to the end; honours the play mode.
  private func handleTrackEnded() {
    guard currentSong != nil else { return }
    switch playMode {
    case .loopOne:
      if let current = currentSong {
        startPlay(current, localPath: currentLocalPath)
      }
    case .shuffle:
      let entries = currentEntries
      guard !entries.isEmpty else { return }
      let current = currentIndex(in: entries)
      var pick = Int.random(in: 0..<entries.count)
      if entries.count > 1, pick == current { pick = (pick + 1) % entries.count }
      let entry = entries[pick]
      startPlay(entry.song, localPath: entry.localPath)
    case .loopAll:
      step(1)
    }
  }

  private struct PreparedDownload {
    let song: Song
    let url: URL
    let quality: String
    let tags: MetadataWriter.Tags?
  }

  // MARK: - download

  func download(_ song: Song, quality requested: String? = nil) {
    guard song.platform != .local else {
      message = "本地文件无需下载"
      return
    }
    message = "准备下载：\(song.name)…"
    Task {
      do {
        let prepared = try await prepareDownload(song: song, quality: requested, announce: true)
        downloads.begin(
          song: prepared.song, sourceURL: prepared.url, quality: prepared.quality,
          tags: prepared.tags, sidecars: saveSidecars, embed: embedTags
        )
        let actual = prepared.song
        if actual.platform != song.platform {
          message = "已自动换源并加入下载：\(song.platform.displayName) → \(actual.platform.displayName) · \(actual.name)（\(prepared.quality)）"
        } else {
          message = "已加入下载：\(actual.name)（\(prepared.quality)）"
        }
        scheduleIdleRelease()
      } catch {
        message = "下载取链失败：\(error.localizedDescription)"
      }
    }
  }

  private func prepareDownload(song: Song, quality requested: String?, announce: Bool) async throws -> PreparedDownload {
    guard let source = activeSource else { throw ResolveFailure("请先导入音源脚本") }
    guard let entry = source.engines[song.platform.rawValue] else {
      throw ResolveFailure("当前音源不支持「\(song.platform.displayName)」")
    }
    let available = availableQualities(for: song.platform)
    let chosen: String
    if let requested, entry.qualitys.contains(requested) {
      chosen = requested
    } else if available.contains(quality) {
      chosen = quality
    } else {
      chosen = available.first ?? entry.qualitys.last ?? "128k"
    }
    if announce { message = "准备下载：\(song.name)（\(chosen)）" }
    let resolved = try await resolvePlayback(song: song, requestedQuality: chosen)
    let actual = resolved.song
    var tags: MetadataWriter.Tags?
    if embedTags || saveSidecars {
      if announce { message = "获取封面与歌词：\(actual.name)" }
      async let rawLyrics: LyricsAPI.Raw? = try? await LyricsAPI.fetchRaw(for: actual)
      async let coverData: Data? = await CoverAPI.coverData(for: actual)
      let raw = await rawLyrics
      let cover = await coverData
      let lyricText = raw.map { value in
        LRC.serialize(LRC.merge(LRC.parse(value.main), with: LRC.parse(value.translation)))
      }
      tags = MetadataWriter.Tags(
        title: actual.name,
        artist: actual.singer,
        album: actual.album,
        lyrics: lyricText,
        cover: cover,
        coverMime: Self.imageMime(cover)
      )
    }
    return PreparedDownload(song: actual, url: resolved.url, quality: resolved.quality, tags: tags)
  }

  // MARK: - playlist batch download

  func startPlaylistBatchDownload() {
    let input = playlistInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !input.isEmpty else {
      message = "请粘贴歌单链接或歌曲列表"
      return
    }
    batchTask?.cancel()
    batchGeneration += 1
    let generation = batchGeneration
    showingPlaylistImport = false
    isBatchPreparing = true
    batchTotal = 0
    batchDone = 0
    batchFailed = 0
    message = "正在解析歌单…"
    let preferred = platform
    let supported = supportedPlatforms
    batchTask = Task { [weak self] in
      guard let self else { return }
      defer {
        if self.batchGeneration == generation {
          self.isBatchPreparing = false
          self.batchTask = nil
        }
      }
      do {
        let parsed = try await PlaylistImporter.load(input: input, preferredPlatform: preferred, supported: supported)
        guard !Task.isCancelled, self.batchGeneration == generation else { return }
        self.batchTotal = parsed.songs.count
        self.batchDone = 0
        self.batchFailed = 0
        self.message = "歌单「\(parsed.name)」共 \(parsed.songs.count) 首，开始批量下载…"

        for (offset, song) in parsed.songs.enumerated() {
          guard !Task.isCancelled, self.batchGeneration == generation else { break }
          while !Task.isCancelled, self.batchGeneration == generation,
                self.downloads.activeCount >= self.downloads.maxConcurrent {
            try? await Task.sleep(nanoseconds: 150_000_000)
          }
          guard !Task.isCancelled, self.batchGeneration == generation else { break }

          var target = song
          if self.activeSource?.engines[target.platform.rawValue] == nil,
             let firstPlatform = self.supportedPlatforms.first {
            let query = target.singer.isEmpty ? target.name : "\(target.name) \(target.singer)"
            if let hit = try? await MusicSearch.search(query, on: firstPlatform, limit: 3).first {
              target = hit
            }
          }
          if self.downloads.containsActiveOrDone(songID: target.id) {
            self.batchDone += 1
            continue
          }
          self.message = "批量准备 \(offset + 1)/\(parsed.songs.count)：\(target.name)"
          do {
            let prepared = try await self.prepareDownload(song: target, quality: nil, announce: false)
            self.downloads.begin(
              song: prepared.song, sourceURL: prepared.url, quality: prepared.quality,
              tags: prepared.tags, sidecars: self.saveSidecars, embed: self.embedTags
            )
          } catch is CancellationError {
            break
          } catch {
            if Task.isCancelled || self.batchGeneration != generation { break }
            self.batchFailed += 1
          }
          if self.batchGeneration == generation { self.batchDone += 1 }
        }
        guard self.batchGeneration == generation else { return }
        if Task.isCancelled {
          self.message = "已停止批量下载准备（已处理 \(self.batchDone)/\(self.batchTotal) 首）"
        } else {
          self.message = "批量下载已全部加入队列：\(self.batchTotal) 首（失败 \(self.batchFailed) 首）"
        }
        self.scheduleIdleRelease()
      } catch {
        guard self.batchGeneration == generation else { return }
        if !Task.isCancelled {
          self.message = "歌单导入失败：\(error.localizedDescription)"
        }
      }
    }
  }

  func cancelPlaylistBatchDownload() {
    batchGeneration += 1
    batchTask?.cancel()
    batchTask = nil
    isBatchPreparing = false
    message = "已停止批量下载准备"
  }

  func choosePlaylistFile() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.message = "选择歌单文本（txt / m3u / m3u8 / csv）"
    panel.prompt = "导入"
    var types: [UTType] = [.plainText, .commaSeparatedText]
    for ext in ["m3u", "m3u8"] {
      if let type = UTType(filenameExtension: ext) { types.append(type) }
    }
    panel.allowedContentTypes = types
    guard panel.runModal() == .OK, let url = panel.url,
          let text = try? String(contentsOf: url, encoding: .utf8) else { return }
    playlistInput = text
    showingPlaylistImport = true
  }

  /// The row the user picked, falling back to whatever is playing so ⌘D is never
  /// a dead key.
  var selectedSong: Song? {
    if let id = selection, let song = songs.first(where: { $0.id == id }) { return song }
    return currentSong
  }

  func downloadSelected(quality requested: String? = nil) {
    guard let song = selectedSong else { return }
    download(song, quality: requested)
  }


  // MARK: - search multi-select

  func toggleChecked(_ song: Song) {
    if checked.contains(song.id) {
      checked.remove(song.id)
    } else {
      checked.insert(song.id)
    }
  }

  func clearChecked() {
    checked.removeAll()
  }

  func downloadChecked(quality requested: String? = nil) {
    let picked = songs.filter { checked.contains($0.id) }
    guard !picked.isEmpty else { return }
    checked.removeAll()
    message = "已加入下载准备：\(picked.count) 首"
    for song in picked {
      download(song, quality: requested)
    }
  }
  private static func imageMime(_ data: Data?) -> String {
    guard let data, data.count >= 4 else { return "image/jpeg" }
    let bytes = [UInt8](data.prefix(4))
    if bytes[0] == 0x89, bytes[1] == 0x50 { return "image/png" }
    return "image/jpeg"
  }

  // MARK: - now playing / media keys

  private func updateNowPlaying(_ song: Song) {
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: song.name,
      MPMediaItemPropertyArtist: song.singer,
      MPMediaItemPropertyAlbumTitle: song.album,
      MPNowPlayingInfoPropertyPlaybackRate: 1.0,
    ]
    if audio.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = audio.duration }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
  }

  /// Keeps the lock-screen / Control Center progress in step with playback.
  private func refreshNowPlayingElapsed() {
    guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = audio.position
    if audio.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = audio.duration }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
  }

  private func updateNowPlayingRate(_ playing: Bool) {
    guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
    info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = audio.position
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
  }

  private func configureRemoteCommands() {
    let center = MPRemoteCommandCenter.shared()
    center.playCommand.addTarget { [weak self] _ in
      guard let self, !self.audio.isPlaying else { return .commandFailed }
      Task { @MainActor in self.audio.toggle() }
      return .success
    }
    center.pauseCommand.addTarget { [weak self] _ in
      guard let self, self.audio.isPlaying else { return .commandFailed }
      Task { @MainActor in self.audio.toggle() }
      return .success
    }
    center.togglePlayPauseCommand.addTarget { [weak self] _ in
      Task { @MainActor in self?.audio.toggle() }
      return .success
    }
    center.nextTrackCommand.addTarget { [weak self] _ in
      Task { @MainActor in self?.step(1) }
      return .success
    }
    center.previousTrackCommand.addTarget { [weak self] _ in
      Task { @MainActor in self?.step(-1) }
      return .success
    }
    center.changePlaybackPositionCommand.addTarget { [weak self] event in
      guard let self, let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
      Task { @MainActor in self.audio.seek(to: event.positionTime) }
      return .success
    }
  }
}
