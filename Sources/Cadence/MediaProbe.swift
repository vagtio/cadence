import AVFoundation
import Foundation
import CoreFoundation

/// Byte-level checks borrowed from RuiC-MusicDock's download pipeline: recognise
/// real containers before trusting a URL, reject error pages / preview clips, and
/// validate cover images. Also reads local file tags via AVFoundation.
enum MediaProbe {

  enum ImageKind: String {
    case jpg, png, webp, gif
  }

  // MARK: - magic bytes

  static func imageKind(_ data: Data) -> ImageKind? {
    if data.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpg }
    if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
    if data.count >= 12, data.prefix(4) == Data("RIFF".utf8), data[8..<12] == Data("WEBP".utf8) {
      return .webp
    }
    if data.count >= 6,
       data.prefix(6) == Data("GIF87a".utf8) || data.prefix(6) == Data("GIF89a".utf8) {
      return .gif
    }
    return nil
  }

  /// Audio container extension detected from the first bytes, or nil when the
  /// payload is not a recognised audio file.
  static func audioExtension(prefix: Data) -> String? {
    if prefix.starts(with: Data("fLaC".utf8)) { return "flac" }
    if prefix.starts(with: Data("OggS".utf8)) { return "ogg" }
    if prefix.starts(with: Data("ID3".utf8)) { return "mp3" }
    if prefix.count >= 12, prefix.prefix(4) == Data("RIFF".utf8),
       prefix[8..<12] == Data("WAVE".utf8) { return "wav" }
    if prefix.starts(with: Data("FORM".utf8)) { return "aiff" }
    if prefix.starts(with: Data("MAC ".utf8)) { return "ape" }
    if prefix.count >= 12, prefix[4..<8] == Data("ftyp".utf8) { return "m4a" }
    if prefix.count >= 2, prefix[0] == 0xFF, (prefix[1] & 0xE0) == 0xE0 { return "mp3" }
    return nil
  }

  /// True when a payload that failed audio sniffing looks like a JSON/HTML error.
  static func errorPageMarker(prefix: Data, contentType: String?) -> Bool {
    if audioExtension(prefix: prefix) != nil { return false }
    let type = (contentType ?? "").lowercased()
    if type.contains("text/html") || type.contains("application/json") { return true }
    guard let text = String(data: prefix.prefix(24), encoding: .utf8) else { return false }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.hasPrefix("<") || trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
  }

  // MARK: - duration

  static func duration(of url: URL) async -> Double? {
    let asset = AVURLAsset(url: url)
    if let duration = try? await asset.load(.duration) {
      let seconds = duration.seconds
      if seconds.isFinite, seconds > 0 { return seconds }
    }
    // AVURLAsset refuses some containers (e.g. FLAC) on older macOS; AVAudioFile
    // decodes them, so fall back when the asset reports nothing.
    if let file = try? AVAudioFile(forReading: url) {
      let rate = file.processingFormat.sampleRate
      if rate > 0 {
        let seconds = Double(file.length) / rate
        if seconds.isFinite, seconds > 0 { return seconds }
      }
    }
    return nil
  }

  // MARK: - local tags

  /// Read title/artist/album/duration/embedded artwork/lyrics from a local file.
  static func readMetadata(path: String) async -> LocalMetadata {
    var result = LocalMetadata()
    let url = URL(fileURLWithPath: path)
    let asset = AVURLAsset(url: url)
    if let duration = try? await asset.load(.duration), duration.seconds.isFinite {
      result.duration = max(0, duration.seconds)
    }

    let common = (try? await asset.load(.commonMetadata)) ?? []
    for item in common {
      guard let value = try? await item.load(.value) else { continue }
      switch item.commonKey {
      case .commonKeyTitle:
        if let text = value as? String, !text.isEmpty { result.title = text }
      case .commonKeyArtist:
        if let text = value as? String, !text.isEmpty { result.artist = text }
      case .commonKeyAlbumName:
        if let text = value as? String, !text.isEmpty { result.album = text }
      case .commonKeyArtwork:
        if let data = value as? Data, result.artwork == nil, imageKind(data) != nil {
          result.artwork = data
        }
      default:
        break
      }
    }

    let all = (try? await asset.load(.metadata)) ?? []
    let lyricIdentifiers: [AVMetadataIdentifier] = [
      .iTunesMetadataLyrics,
      .id3MetadataUnsynchronizedLyric,
      .id3MetadataSynchronizedLyric,
    ]
    for identifier in lyricIdentifiers where result.lyrics.isEmpty {
      let items = AVMetadataItem.metadataItems(from: all, filteredByIdentifier: identifier)
      for item in items {
        if let value = try? await item.load(.stringValue),
           !value.isEmpty {
          result.lyrics = value
          break
        }
      }
    }
    for item in all {
      let identifier = (item.identifier?.rawValue ?? "").lowercased()
      if result.lyrics.isEmpty, identifier.contains("lyric") {
        if let value = try? await item.load(.stringValue),
           !value.isEmpty {
          result.lyrics = value
          continue
        }
        if let value = try? await item.load(.value) as? String, !value.isEmpty {
          result.lyrics = value
          continue
        }
      }
      let wantsArt = identifier.contains("artwork") || identifier.contains("cover") || identifier.contains("picture")
      if wantsArt, result.artwork == nil,
         let value = try? await item.load(.value), let data = value as? Data,
         imageKind(data) != nil {
        result.artwork = data
      }
    }

    if result.lyrics.isEmpty {
      result.lyrics = sidecarLyrics(path: path) ?? ""
    }
    return result
  }

  /// Embedded artwork bytes for a local file (used by the cover pipeline).
  static func artworkData(path: String) async -> Data? {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let common = (try? await asset.load(.commonMetadata)) ?? []
    for item in common where item.commonKey == .commonKeyArtwork {
      guard let value = try? await item.load(.value), let data = value as? Data,
            imageKind(data) != nil else { continue }
      return data
    }
    let all = (try? await asset.load(.metadata)) ?? []
    for item in all {
      let identifier = (item.identifier?.rawValue ?? "").lowercased()
      guard identifier.contains("artwork") || identifier.contains("cover") || identifier.contains("picture") else { continue }
      guard let value = try? await item.load(.value), let data = value as? Data,
            imageKind(data) != nil else { continue }
      return data
    }
    return nil
  }

  /// Lyrics for display/embedding: sidecar `.lrc` first (always fresh), then
  /// embedded tag text.
  static func lyricsText(path: String) async -> String {
    if let sidecar = sidecarLyrics(path: path), !sidecar.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return sidecar
    }
    let metadata = await readMetadata(path: path)
    return metadata.lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : metadata.lyrics
  }

  static func sidecarLyrics(path: String) -> String? {
    let url = URL(fileURLWithPath: path)
      .deletingPathExtension()
      .appendingPathExtension("lrc")
    guard let data = try? Data(contentsOf: url) else { return nil }
    if let text = String(data: data, encoding: .utf8) { return stripBOM(text) }
    let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
      CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
    ))
    return String(data: data, encoding: gb18030).map(stripBOM)
  }

  static func stripBOM(_ text: String) -> String {
    text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
  }

  /// Validates a finished download before it is promoted to its final filename.
  /// Returns a user-facing failure message, or nil when the file looks complete.
  static func validationFailure(
    songDuration: Double,
    actualDuration: Double?,
    size: Int64,
    prefix: Data,
    contentType: String?
  ) -> String? {
    if size < 1024 { return "文件过小（\(size) B），可能不是完整音频" }
    if errorPageMarker(prefix: prefix, contentType: contentType) {
      return "服务器返回的不是音频文件（可能是错误页或试听受限）"
    }
    if let actual = actualDuration, actual > 0 {
      if songDuration >= 30 {
        let limit = min(songDuration * 0.6, songDuration - 15)
        if actual < limit {
          return "只拿到 \(Int(actual.rounded())) 秒试听片段（完整 \(Int(songDuration.rounded())) 秒），已丢弃"
        }
      }
      let bitrate = Double(size) * 8 / actual
      if bitrate < 48_000 {
        return "音质异常（\(Int(bitrate / 1000)) kbps），可能不是完整文件"
      }
    }
    return nil
  }
}

struct LocalMetadata {
  var title = ""
  var artist = ""
  var album = ""
  var duration: Double = 0
  var artwork: Data?
  var lyrics = ""
}
