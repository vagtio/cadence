import AppKit
import Foundation

/// Stable short key for a local file path, used as `Song.key` so the artwork
/// cache filename and persisted IDs stay short and deterministic across launches.
enum LocalKey {
  static func make(path: String) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in path.utf8 {
      hash ^= UInt64(byte)
      hash &*= 0x100000001b3
    }
    return "local-" + String(hash, radix: 16)
  }
}

/// One song in the persistent library: either a completed download (keeps its
/// platform identity for badges/covers) or a user-imported local file.
struct LibraryItem: Codable, Identifiable, Hashable {
  var song: Song
  var path: String
  var size: Int64
  var quality: String
  var addedAt: Date

  var id: String { path }
  var filename: String { (path as NSString).lastPathComponent }
  var fileExists: Bool { FileManager.default.fileExists(atPath: path) }

  var qualityLabel: String {
    switch quality.lowercased() {
    case "flac": return "无损"
    case "320k": return "320K"
    case "192k": return "192K"
    case "128k": return "128K"
    case "": return "未知"
    default: return quality.uppercased()
    }
  }

  var sizeText: String {
    if size <= 0 { return "—" }
    return String(format: "%.1f MB", Double(size) / 1_048_576)
  }

  var dateText: String {
    Self.formatter.string(from: addedAt)
  }

  private static let formatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter
  }()
}

/// 本地曲库 — JSON-backed records of downloads and imported files.
@MainActor
final class LibraryStore: ObservableObject {
  static let shared = LibraryStore()

  @Published private(set) var items: [LibraryItem] = []
  private let fileURL: URL
  private let persists: Bool

  static let audioExtensions: Set<String> = [
    "mp3", "m4a", "flac", "wav", "aiff", "aif", "ogg", "opus", "aac", "ape", "alac",
  ]

  static var defaultURL: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return base.appendingPathComponent("Cadence/library.json")
  }

  init(fileURL: URL? = nil, persists: Bool = true) {
    self.persists = persists
    self.fileURL = fileURL ?? Self.defaultURL
    if persists { load() }
  }

  var songs: [Song] { items.map(\.song) }
  var totalBytes: Int64 { items.reduce(0) { $0 + $1.size } }

  func load() {
    guard let data = try? Data(contentsOf: fileURL) else { return }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let decoded = try? decoder.decode([LibraryItem].self, from: data) else { return }
    items = decoded.sorted { $0.addedAt > $1.addedAt }
  }

  func save() {
    guard persists else { return }
    try? FileManager.default.createDirectory(
      at: fileURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(items) {
      try? data.write(to: fileURL, options: .atomic)
    }
  }

  @discardableResult
  func record(song: Song, path: String, size: Int64, quality: String, addedAt: Date = Date()) -> LibraryItem {
    var storedSong = song
    storedSong.localPath = path
    let item = LibraryItem(song: storedSong, path: path, size: size, quality: quality, addedAt: addedAt)
    if let index = items.firstIndex(where: { $0.path == path }) {
      items[index] = item
    } else {
      items.insert(item, at: 0)
    }
    items.sort { $0.addedAt > $1.addedAt }
    save()
    return item
  }

  func remove(_ item: LibraryItem) {
    items.removeAll { $0.path == item.path }
    save()
  }

  /// Import files (or folders' direct children) into the library. Audio tags are
  /// read via AVFoundation; a same-name `.lrc` is picked up automatically by
  /// MediaProbe at playback time. Files are referenced in place, never copied.
  @discardableResult
  func importFiles(_ urls: [URL]) async -> [LibraryItem] {
    var audioURLs: [URL] = []
    for url in urls {
      let standardized = url.standardizedFileURL
      var isDirectory: ObjCBool = false
      if FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory),
         isDirectory.boolValue {
        let children = (try? FileManager.default.contentsOfDirectory(
          at: standardized,
          includingPropertiesForKeys: nil,
          options: [.skipsHiddenFiles]
        )) ?? []
        audioURLs.append(contentsOf: children.filter { Self.audioExtensions.contains($0.pathExtension.lowercased()) })
      } else if Self.audioExtensions.contains(standardized.pathExtension.lowercased()) {
        audioURLs.append(standardized)
      }
    }

    var added: [LibraryItem] = []
    var seen = Set<String>()
    for url in audioURLs {
      let path = url.path
      guard !seen.contains(path) else { continue }
      seen.insert(path)
      let ext = url.pathExtension.lowercased()
      let metadata = await MediaProbe.readMetadata(path: path)
      guard metadata.duration > 0 else { continue }

      let name = metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? url.deletingPathExtension().lastPathComponent
        : metadata.title
      let singer = metadata.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? "未知歌手"
        : metadata.artist
      let key = LocalKey.make(path: path)
      let song = Song(
        platform: .local,
        key: key,
        name: name,
        singer: singer,
        album: metadata.album,
        duration: metadata.duration,
        picture: nil,
        ids: [:],
        localPath: path
      )
      let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      let quality = Self.quality(for: ext)
      added.append(record(song: song, path: path, size: size, quality: quality))
    }
    return added
  }

  private static func quality(for ext: String) -> String {
    switch ext {
    case "flac", "wav", "aiff", "aif", "ape", "alac": return "flac"
    default: return ext.uppercased()
    }
  }
}
