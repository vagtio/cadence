import AppKit
import Foundation
import OSLog

private struct DownloadFailure: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

/// Persisted record shown on the 下载 page after a restart.
private struct DownloadRecord: Codable {
  let song: Song
  let path: String
  let size: Int64
  let quality: String
  let actualQuality: String?
  let extras: String?
}
/// Downloads resolved 音源 URLs to disk with per-item progress.
///
/// A per-download `URLSession` with a session-level `URLSessionDownloadDelegate`
/// is used instead of `URLSession.shared.download(for:)`: the shared async API
/// never delivers `didWriteData` callbacks to a task delegate, so the UI was
/// stuck at 0% until the file finished. (Iterating `bytes(for:)` byte by byte is
/// far too slow for the 20–50 MB FLAC files these 音源 return.)
@MainActor
final class DownloadManager: ObservableObject {

  enum State: Equatable {
    case queued
    case downloading
    case done
    case failed(String)
  }

  struct Item: Identifiable {
    let id = UUID()
    let song: Song
    let quality: String
    var state: State = .queued
    var progress: Double = 0
    var fileURL: URL?
    var bytes: Int64 = 0
    var totalBytes: Int64 = 0
    /// Quality detected from the finished file (e.g. "MP3 320K"), as opposed to
    /// the token requested from the 音源 script (which may silently fall back).
    var actualQuality: String?
    /// Human readable note about what was written (embedded tags or sidecars).
    var extras: String?

    var displayQuality: String { actualQuality ?? QualityLabel.short(quality) }
    var isFinished: Bool { state == .done }
  }

  @Published private(set) var items: [Item] = []
  @Published var directory: URL {
    didSet { if persistsDirectory { UserDefaults.standard.set(directory.path, forKey: Self.directoryKey) } }
  }

  /// Self-tests and one-off helpers must not overwrite the user's chosen folder.
  private let persistsDirectory: Bool
  /// JSON file backing the download history; nil for self-test managers.
  private let historyURL: URL?

  private static let directoryKey = "downloadDirectory"
  private static var defaultHistoryURL: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return base.appendingPathComponent("Cadence/downloads.json")
  }
  private static let log = Logger(subsystem: "dev.cadence.player", category: "download")
  private var tasks: [UUID: Task<Void, Never>] = [:]
  private var queued: [(id: UUID, song: Song, url: URL, tags: MetadataWriter.Tags?, sidecars: Bool, embed: Bool)] = []
  /// User-selectable worker count for simultaneous downloads (1...6).
  @Published var maxConcurrent: Int = 3 {
    didSet {
      if persistsDirectory {
        UserDefaults.standard.set(maxConcurrent, forKey: "downloadConcurrency")
      }
      drainQueue()
    }
  }

  init(persistsDirectory: Bool = true, historyURL: URL? = nil) {
    Migration.runIfNeeded()
    self.persistsDirectory = persistsDirectory
    self.historyURL = historyURL ?? (persistsDirectory ? Self.defaultHistoryURL : nil)
    let fallback = FileManager.default
      .urls(for: .musicDirectory, in: .userDomainMask).first?
      .appendingPathComponent("Cadence", isDirectory: true)
      ?? FileManager.default.temporaryDirectory.appendingPathComponent("Cadence")
    if let stored = UserDefaults.standard.string(forKey: Self.directoryKey), !stored.isEmpty {
      directory = URL(fileURLWithPath: stored)
    } else {
      directory = fallback
    }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    if persistsDirectory {
      let stored = UserDefaults.standard.integer(forKey: "downloadConcurrency")
      if stored > 0 { maxConcurrent = min(6, max(1, stored)) }
    }
    loadHistory()
  }

  var activeCount: Int {
    items.filter { $0.state == .queued || $0.state == .downloading }.count
  }

  // MARK: - public API

  func begin(song: Song, sourceURL: URL, quality: String, tags: MetadataWriter.Tags?, sidecars: Bool = false, embed: Bool = true) {
    // Clicking download twice should not queue the same file twice.
    if items.contains(where: { item in
      guard item.song.id == song.id, item.quality == quality else { return false }
      switch item.state {
      case .queued, .downloading: return true
      case .done, .failed: return false
      }
    }) {
      return
    }
    let item = Item(song: song, quality: quality)
    items.insert(item, at: 0)
    let identifier = item.id
    if tasks.count >= maxConcurrent {
      queued.append((identifier, song, sourceURL, tags, sidecars, embed))
    } else {
      start(identifier: identifier, song: song, url: sourceURL, tags: tags, sidecars: sidecars, embed: embed)
    }
  }

  func containsActiveOrDone(songID: String) -> Bool {
    items.contains { item in
      guard item.song.id == songID else { return false }
      switch item.state {
      case .queued, .downloading, .done: return true
      case .failed: return false
      }
    }
  }

  func cancel(_ item: Item) {
    if let index = queued.firstIndex(where: { $0.id == item.id }) {
      queued.remove(at: index)
    }
    tasks[item.id]?.cancel()
    tasks[item.id] = nil
    update(item.id) { $0.state = .failed("已取消") }
    drainQueue()
  }

  func remove(_ item: Item) {
    queued.removeAll { $0.id == item.id }
    tasks[item.id]?.cancel()
    tasks[item.id] = nil
    items.removeAll { $0.id == item.id }
    drainQueue()
    drainQueue()
    saveHistory()
  }

  func clearFinished() {
    items.removeAll { $0.state == .done }
    saveHistory()
  }

  func reveal(_ item: Item) {
    guard let fileURL = item.fileURL else { return }
    if FileManager.default.fileExists(atPath: fileURL.path) {
      NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    } else {
      NSWorkspace.shared.open(fileURL.deletingLastPathComponent())
    }
  }

  func openDirectory() {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    NSWorkspace.shared.open(directory)
  }

  // MARK: - work

  private func start(identifier: UUID, song: Song, url: URL, tags: MetadataWriter.Tags?, sidecars: Bool, embed: Bool) {
    tasks[identifier] = Task { [weak self] in
      await self?.run(identifier: identifier, song: song, sourceURL: url, tags: tags, sidecars: sidecars, embed: embed)
      await MainActor.run { self?.drainQueue() }
    }
  }

  private func drainQueue() {
    while tasks.count < maxConcurrent, !queued.isEmpty {
      let next = queued.removeFirst()
      update(next.id) { $0.state = .downloading }
      start(identifier: next.id, song: next.song, url: next.url, tags: next.tags, sidecars: next.sidecars, embed: next.embed)
    }
  }

  private func run(identifier: UUID, song: Song, sourceURL: URL, tags: MetadataWriter.Tags?, sidecars: Bool, embed: Bool) async {
    update(identifier) { $0.state = .downloading }
    let folder = directory
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

      var request = URLRequest(url: sourceURL)
      request.timeoutInterval = 60
      let staged = FileManager.default.temporaryDirectory
        .appendingPathComponent("cadence-download-\(identifier.uuidString).tmp")
      try? FileManager.default.removeItem(at: staged)
      defer {
        if FileManager.default.fileExists(atPath: staged.path) {
          try? FileManager.default.removeItem(at: staged)
        }
      }

      let throttle = ProgressThrottle()
      let (temporary, http) = try await Self.fetch(
        request: request,
        destination: staged,
        onProgress: { [weak self] written, expected in
          guard let self, let update = throttle.accept(written: written, expected: expected) else { return }
          Task { @MainActor in
            self.update(identifier) {
              $0.progress = update.progress
              $0.bytes = update.bytes
              if update.total > 0 { $0.totalBytes = update.total }
            }
          }
        }
      )
      try Task.checkCancellation()

      guard (200..<300).contains(http.statusCode) else {
        throw URLError(.badServerResponse)
      }
      let contentType = http.value(forHTTPHeaderField: "Content-Type")
      let size = Int64((try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      var prefix = Data()
      if let handle = try? FileHandle(forReadingFrom: temporary) {
        prefix = (try? handle.read(upToCount: 64)) ?? Data()
        try? handle.close()
      }
      let actual = await MediaProbe.duration(of: temporary)
      if let failure = MediaProbe.validationFailure(
        songDuration: song.duration, actualDuration: actual, size: size,
        prefix: prefix, contentType: contentType
      ) {
        throw DownloadFailure(failure)
      }
      let ext = MediaProbe.audioExtension(prefix: prefix)
        ?? Self.fileExtension(for: sourceURL, contentType: contentType)
      let destination = Self.uniqueURL(folder.appendingPathComponent("\(song.fileBaseName).\(ext)"))
      if FileManager.default.fileExists(atPath: destination.path) {
        try? FileManager.default.removeItem(at: destination)
      }
      try FileManager.default.moveItem(at: temporary, to: destination)
      let detectedQuality = MediaProbe.audioQuality(
        of: destination, duration: actual, fileSize: size
      )
      var extras: String?
      if let tags {
        let hasLyrics = !(tags.lyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasCover = !(tags.cover?.isEmpty ?? true)
        var kinds: [String] = []
        if hasCover { kinds.append("封面") }
        if hasLyrics { kinds.append("歌词") }
        let label = kinds.isEmpty ? "标签" : kinds.joined(separator: "与")

        let embedded = embed ? await MetadataWriter.embed(tags, into: destination) : false
        var sidecarsWrote = false
        if sidecars || !embedded {
          sidecarsWrote = MetadataWriter.writeSidecars(tags, beside: destination)
        }
        if embedded {
          extras = sidecarsWrote ? "已内嵌\(label) · 另存同名文件" : "已内嵌\(label)"
        } else if sidecarsWrote {
          extras = "\(label)已存为同名文件"
        }
      }

      update(identifier) {
        $0.progress = 1
        $0.bytes = size
        $0.totalBytes = size
        $0.state = .done
        $0.fileURL = destination
        $0.actualQuality = detectedQuality
        $0.extras = extras
      }
      saveHistory()
      Self.log.info("downloaded \(destination.lastPathComponent, privacy: .public)")
    } catch is CancellationError {
      update(identifier) { $0.state = .failed("已取消") }
    } catch {
      update(identifier) { $0.state = .failed(error.localizedDescription) }
    }
    tasks[identifier] = nil
  }

  // MARK: - history

  private func loadHistory() {
    guard let historyURL, let data = try? Data(contentsOf: historyURL),
          let records = try? JSONDecoder().decode([DownloadRecord].self, from: data) else { return }
    let loaded: [Item] = records.compactMap { record in
      guard FileManager.default.fileExists(atPath: record.path) else { return nil }
      var item = Item(song: record.song, quality: record.quality)
      item.state = .done
      item.progress = 1
      let fileURL = URL(fileURLWithPath: record.path)
      item.fileURL = fileURL
      item.bytes = record.size
      item.actualQuality = record.actualQuality ?? MediaProbe.audioQuality(of: fileURL)
      item.extras = record.extras
      return item
    }
    items.append(contentsOf: loaded)
  }

  private func saveHistory() {
    guard let historyURL else { return }
    let records: [DownloadRecord] = items.compactMap { item in
      guard item.state == .done, let fileURL = item.fileURL else { return nil }
      return DownloadRecord(
        song: item.song, path: fileURL.path, size: item.bytes,
        quality: item.quality, actualQuality: item.actualQuality, extras: item.extras
      )
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(records) else { return }
    try? FileManager.default.createDirectory(
      at: historyURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try? data.write(to: historyURL, options: .atomic)
  }

  private func update(_ identifier: UUID, _ mutate: (inout Item) -> Void) {
    guard let index = items.firstIndex(where: { $0.id == identifier }) else { return }
    mutate(&items[index])
  }

  // MARK: - helpers

  /// URLSession delegate callbacks are serial; only push a UI update when the
  /// displayed percentage actually changes (max ~100 updates per file).
  private final class ProgressThrottle {
    private var lastPercent = -1
    private var lastStep = -1

    func accept(written: Int64, expected: Int64) -> (progress: Double, bytes: Int64, total: Int64)? {
      if expected > 0 {
        let percent = Int(Double(written) / Double(expected) * 100)
        guard percent != lastPercent else { return nil }
        lastPercent = percent
        return (min(0.99, Double(written) / Double(expected)), written, expected)
      }
      // No Content-Length (chunked response): still refresh bytes every 256 KB.
      let step = Int(written / 262_144)
      guard step != lastStep else { return nil }
      lastStep = step
      return (0, written, 0)
    }
  }

  /// Runs one download on its own session so the session-level delegate actually
  /// receives `didWriteData` callbacks. `URLSession.shared.download(for:delegate:)`
  /// ignores task delegates for progress; this bridges the classic task delegate
  /// to async/await and moves the finished file out before URLSession deletes it.
  private final class StreamDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: (Int64, Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>?
    private var completed: Result<(URL, HTTPURLResponse), Error>?
    private var downloadedFile: URL?
    private var httpResponse: HTTPURLResponse?
    private var failure: Error?

    init(destination: URL, onProgress: @escaping (Int64, Int64) -> Void) {
      self.destination = destination
      self.onProgress = onProgress
    }

    func attach(_ continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>) {
      lock.lock()
      if let completed {
        lock.unlock()
        continuation.resume(with: completed)
      } else {
        self.continuation = continuation
        lock.unlock()
      }
    }

    func urlSession(
      _ session: URLSession,
      downloadTask: URLSessionDownloadTask,
      didWriteData bytesWritten: Int64,
      totalBytesWritten: Int64,
      totalBytesExpectedToWrite: Int64
    ) {
      onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
      _ session: URLSession,
      downloadTask: URLSessionDownloadTask,
      didFinishDownloadingTo location: URL
    ) {
      do {
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: location, to: destination)
        lock.lock()
        downloadedFile = destination
        httpResponse = downloadTask.response as? HTTPURLResponse
        lock.unlock()
      } catch {
        lock.lock()
        failure = error
        lock.unlock()
      }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
      let outcome: Result<(URL, HTTPURLResponse), Error>
      lock.lock()
      if let error {
        let mapped: Error = (error as? URLError)?.code == .cancelled ? CancellationError() : error
        outcome = .failure(mapped)
      } else if let failure {
        outcome = .failure(failure)
      } else if let downloadedFile, let httpResponse {
        outcome = .success((downloadedFile, httpResponse))
      } else {
        outcome = .failure(URLError(.badServerResponse))
      }
      completed = outcome
      let pending = continuation
      continuation = nil
      lock.unlock()
      if let pending {
        switch outcome {
        case .success(let value): pending.resume(returning: value)
        case .failure(let error): pending.resume(throwing: error)
        }
      }
    }
  }

  private static func fetch(
    request: URLRequest,
    destination: URL,
    onProgress: @escaping (Int64, Int64) -> Void
  ) async throws -> (URL, HTTPURLResponse) {
    let delegate = StreamDelegate(destination: destination, onProgress: onProgress)
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 60
    configuration.timeoutIntervalForResource = 600
    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    let task = session.downloadTask(with: request)
    defer { session.finishTasksAndInvalidate() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        delegate.attach(continuation)
        task.resume()
      }
    } onCancel: {
      task.cancel()
    }
  }

  private static func uniqueURL(_ url: URL) -> URL {
    var candidate = url
    var counter = 2
    while FileManager.default.fileExists(atPath: candidate.path) {
      let base = url.deletingPathExtension().lastPathComponent
      candidate = url.deletingLastPathComponent()
        .appendingPathComponent("\(base) \(counter).\(url.pathExtension)")
      counter += 1
    }
    return candidate
  }

  private static func fileExtension(for url: URL, contentType: String?) -> String {
    let known: Set<String> = ["mp3", "flac", "m4a", "aac", "ogg", "wav", "opus"]
    let pathExtension = url.pathExtension.lowercased()
    if known.contains(pathExtension) { return pathExtension }
    switch contentType?.lowercased() ?? "" {
    case let type where type.contains("flac"): return "flac"
    case let type where type.contains("mp4") || type.contains("m4a"): return "m4a"
    case let type where type.contains("ogg"): return "ogg"
    case let type where type.contains("wav"): return "wav"
    default: return "mp3"
    }
  }
}
