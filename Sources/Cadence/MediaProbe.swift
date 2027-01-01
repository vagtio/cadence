import AVFoundation
import Foundation

/// Byte-level checks borrowed from RuiC-MusicDock's download pipeline: recognise
/// real containers before trusting a URL, reject error pages / preview clips, and
/// validate cover images.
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

  // MARK: - download validation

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
  // MARK: - actual quality

  /// Describes what an audio payload really is, rather than trusting the quality
  /// token an 音源 script was asked for. 音源 scripts routinely fall back to MP3
  /// when the requested lossless version does not exist upstream.
  struct AudioQuality {
    let family: String
    let bitDepth: Int?
    let sampleRate: Double?
    let bitrateKbps: Int?

    var label: String {
      switch family {
      case "flac":
        return bitDepth.map { "FLAC \($0)bit" } ?? "FLAC"
      case "mp3":
        return bitrateKbps.map { "MP3 \($0)K" } ?? "MP3"
      case "aac":
        return bitrateKbps.map { "AAC \($0)K" } ?? "AAC"
      case "alac":
        return bitDepth.map { "ALAC \($0)bit" } ?? "ALAC"
      case "ogg":
        return bitrateKbps.map { "OGG \($0)K" } ?? "OGG"
      case "m4a":
        return "M4A"
      case "wav":
        return "WAV"
      case "aiff":
        return "AIFF"
      case "ape":
        return "APE"
      default:
        return family.uppercased()
      }
    }
  }

  static func audioQuality(
    of url: URL,
    file: AVAudioFile? = nil,
    duration: Double? = nil,
    fileSize: Int64? = nil
  ) -> String? {
    inspectAudioQuality(of: url, file: file, duration: duration, fileSize: fileSize)?.label
  }

  static func inspectAudioQuality(
    of url: URL,
    file: AVAudioFile? = nil,
    duration: Double? = nil,
    fileSize: Int64? = nil
  ) -> AudioQuality? {
    let prefix = readPrefix(of: url, count: 64)
    guard !prefix.isEmpty else { return nil }
    let size = fileSize
      ?? Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    let probeFile = file ?? (try? AVAudioFile(forReading: url))
    let formatID = (probeFile?.fileFormat.settings[AVFormatIDKey] as? UInt32) ?? 0
    let fileSampleRate = probeFile?.fileFormat.sampleRate
    let actualDuration = duration ?? {
      guard let probeFile, probeFile.fileFormat.sampleRate > 0 else { return nil }
      let seconds = Double(probeFile.length) / probeFile.fileFormat.sampleRate
      return seconds.isFinite && seconds > 0 ? seconds : nil
    }()
    let ext = audioExtension(prefix: prefix)

    let family: String
    switch formatID {
    case kAudioFormatFLAC:
      family = "flac"
    case kAudioFormatMPEGLayer3:
      family = "mp3"
    case kAudioFormatAppleLossless:
      family = "alac"
    case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2,
         kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD:
      family = "aac"
    case kAudioFormatOpus:
      family = "ogg"
    default:
      switch ext {
      case "flac": family = "flac"
      case "mp3": family = "mp3"
      case "m4a": family = "m4a"
      case "ogg": family = "ogg"
      case "wav": family = "wav"
      case "aiff": family = "aiff"
      case "ape": family = "ape"
      default: return nil
      }
    }

    var bitDepth: Int?
    var sampleRate = fileSampleRate
    var bitrateKbps: Int?

    if family == "flac" {
      if let info = flacStreamInfo(prefix) {
        bitDepth = info.bits
        if let rate = info.sampleRate { sampleRate = rate }
      }
    } else if family == "alac" {
      if let description = probeFile?.fileFormat.description,
         let range = description.range(of: #"from \d+-bit source"#, options: .regularExpression) {
        let digits = description[range].filter(\.isNumber)
        if let bits = Int(digits) { bitDepth = bits }
      }
    } else if family == "mp3" {
      if let info = mp3FrameInfo(of: url, prefix: prefix) {
        bitrateKbps = info.bitrate
        if sampleRate == nil { sampleRate = info.sampleRate }
      }
      if bitrateKbps == nil, size > 0, let actualDuration, actualDuration > 0 {
        bitrateKbps = roundedBitrate(Double(size) * 8 / actualDuration / 1000)
      }
    } else if family == "aac" || family == "ogg" {
      if size > 0, let actualDuration, actualDuration > 0 {
        bitrateKbps = roundedBitrate(Double(size) * 8 / actualDuration / 1000)
      }
    }

    return AudioQuality(
      family: family, bitDepth: bitDepth, sampleRate: sampleRate, bitrateKbps: bitrateKbps
    )
  }

  private static func readPrefix(of url: URL, count: Int) -> Data {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
    defer { try? handle.close() }
    return (try? handle.read(upToCount: count)) ?? Data()
  }

  private static func readBytes(of url: URL, offset: UInt64, count: Int) -> Data {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
    defer { try? handle.close() }
    do {
      try handle.seek(toOffset: offset)
      return try handle.read(upToCount: count) ?? Data()
    } catch {
      return Data()
    }
  }

  private static func flacStreamInfo(_ prefix: Data) -> (bits: Int?, sampleRate: Double?)? {
    guard prefix.count >= 26, prefix.prefix(4) == Data("fLaC".utf8) else { return nil }
    let bytes = [UInt8](prefix.prefix(26))
    let sampleRate = (Int(bytes[18]) << 12) | (Int(bytes[19]) << 4) | (Int(bytes[20]) >> 4)
    let bits = ((Int(bytes[20] & 0x01) << 4) | (Int(bytes[21]) >> 4)) + 1
    return (bits, sampleRate > 0 ? Double(sampleRate) : nil)
  }

  private static func mp3FrameInfo(of url: URL, prefix: Data) -> (bitrate: Int, sampleRate: Double)? {
    let bytes = [UInt8](prefix)
    var offset = 0
    if bytes.count >= 10, bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 {
      let tagSize = (Int(bytes[6] & 0x7F) << 21) | (Int(bytes[7] & 0x7F) << 14)
        | (Int(bytes[8] & 0x7F) << 7) | Int(bytes[9] & 0x7F)
      offset = 10 + tagSize
      if bytes[5] & 0x10 != 0 { offset += 10 }
      let header = [UInt8](readBytes(of: url, offset: UInt64(offset), count: 4))
      if let info = parseMP3Header(header) { return info }
      return nil
    }
    while offset + 4 <= bytes.count {
      if let info = parseMP3Header(Array(bytes[offset..<(offset + 4)])) { return info }
      offset += 1
    }
    return nil
  }

  private static func parseMP3Header(_ bytes: [UInt8]) -> (bitrate: Int, sampleRate: Double)? {
    guard bytes.count >= 4,
          bytes[0] == 0xFF, (bytes[1] & 0xE0) == 0xE0 else { return nil }
    let version = (bytes[1] >> 3) & 0x03
    let layer = (bytes[1] >> 1) & 0x03
    let bitrateIndex = Int((bytes[2] >> 4) & 0x0F)
    let sampleRateIndex = Int((bytes[2] >> 2) & 0x03)
    guard layer == 1, bitrateIndex > 0, bitrateIndex < 15, sampleRateIndex < 3 else { return nil }
    let mpeg1: [Int] = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
    let mpeg2: [Int] = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
    let bitrate = version == 3 ? mpeg1[bitrateIndex] : mpeg2[bitrateIndex]
    let rates: [Double]
    if version == 3 {
      rates = [44_100, 48_000, 32_000]
    } else if version == 2 {
      rates = [22_050, 24_000, 16_000]
    } else {
      rates = [11_025, 12_000, 8_000]
    }
    return (bitrate, rates[sampleRateIndex])
  }

  private static func roundedBitrate(_ kbps: Double) -> Int {
    let standard: [Int] = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
    return standard.min(by: { abs(Double($0) - kbps) < abs(Double($1) - kbps) }) ?? Int(kbps.rounded())
  }
}
