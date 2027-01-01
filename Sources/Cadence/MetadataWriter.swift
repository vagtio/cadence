import AVFoundation
import Foundation
import ImageIO

/// Writes cover + lyrics into the downloaded audio file itself:
/// MP3 → ID3v2.3 (USLT / APIC), FLAC → Vorbis comment + PICTURE block,
/// M4A → iTunes metadata atoms via a passthrough AVAssetExportSession.
/// Unsupported containers fall back to `.lrc` / image sidecars.
enum MetadataWriter {

  struct Tags {
    let title: String
    let artist: String
    let album: String
    let lyrics: String?
    let cover: Data?
    let coverMime: String
  }

  /// Returns true when the tags were embedded into the file itself.
  @discardableResult
  static func embed(_ tags: Tags, into file: URL) async -> Bool {
    let ext = file.pathExtension.lowercased()
    if ext == "m4a" || ext == "mp4" {
      return await embedM4A(tags, into: file)
    }
    return await Task.detached(priority: .utility) {
      switch ext {
      case "mp3": return embedMP3(tags, into: file)
      case "flac": return embedFLAC(tags, into: file)
      default: return false
      }
    }.value
  }

  /// Fallback for formats we cannot rewrite: keep the audio as-is and put the
  /// extras beside it.
  @discardableResult
  static func writeSidecars(_ tags: Tags, beside audioFile: URL) -> Bool {
    let base = audioFile.deletingPathExtension()
    var wrote = false
    if let lyrics = tags.lyrics, !lyrics.isEmpty {
      try? Data(lyrics.utf8).write(to: base.appendingPathExtension("lrc"))
      wrote = true
    }
    if let cover = tags.cover, !cover.isEmpty {
      let ext = normalizedMime(tags.coverMime, data: cover).contains("png") ? "png" : "jpg"
      try? cover.write(to: base.appendingPathExtension(ext))
      wrote = true
    }
    return wrote
  }

  // MARK: - MP3 / ID3v2.3

  private static func embedMP3(_ tags: Tags, into file: URL) -> Bool {
    guard let data = try? Data(contentsOf: file) else { return false }

    var frames = Data()
    if !tags.title.isEmpty { frames.append(textFrame("TIT2", tags.title)) }
    if !tags.artist.isEmpty { frames.append(textFrame("TPE1", tags.artist)) }
    if !tags.album.isEmpty { frames.append(textFrame("TALB", tags.album)) }
    if let lyrics = tags.lyrics, !lyrics.isEmpty { frames.append(lyricsFrame(lyrics)) }
    if let cover = tags.cover, !cover.isEmpty {
      frames.append(coverFrame(cover, mime: normalizedMime(tags.coverMime, data: cover)))
    }
    guard !frames.isEmpty else { return false }

    var tag = Data("ID3".utf8)
    tag.append(contentsOf: [0x03, 0x00, 0x00])       // v2.3, revision 0, no flags
    tag.append(synchsafe(frames.count))
    tag.append(frames)

    var output = tag
    output.append(stripExistingTag(data))
    return (try? output.write(to: file, options: .atomic)) != nil
  }

  private static func textFrame(_ id: String, _ value: String) -> Data {
    var payload = Data([0x01])                      // UTF-16 with BOM
    payload.append(utf16(value))
    return frame(id, payload)
  }

  private static func lyricsFrame(_ lyrics: String) -> Data {
    var payload = Data([0x01])                      // encoding
    payload.append(Data("chi".utf8))                // language
    payload.append(utf16(""))                       // empty content descriptor
    payload.append(utf16(lyrics))
    return frame("USLT", payload)
  }

  private static func coverFrame(_ image: Data, mime: String) -> Data {
    var payload = Data([0x00])                      // latin-1 for mime/description
    payload.append(Data(mime.utf8))
    payload.append(0x00)
    payload.append(0x03)                            // picture type: front cover
    payload.append(0x00)                            // empty description
    payload.append(image)
    return frame("APIC", payload)
  }

  private static func frame(_ id: String, _ payload: Data) -> Data {
    var data = Data(id.utf8)
    data.append(bigEndian32(payload.count))
    data.append(contentsOf: [0x00, 0x00])           // frame flags
    data.append(payload)
    return data
  }

  private static func utf16(_ value: String) -> Data {
    var data = Data([0xFF, 0xFE])                   // BOM, little endian
    for unit in value.utf16 {
      data.append(UInt8(unit & 0xFF))
      data.append(UInt8(unit >> 8))
    }
    data.append(contentsOf: [0x00, 0x00])           // terminator
    return data
  }

  private static func bigEndian32(_ value: Int) -> Data {
    let v = UInt32(clamping: value)
    return Data([UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)])
  }

  /// The tag header length field is synchsafe in every ID3v2 version.
  private static func synchsafe(_ value: Int) -> Data {
    let v = UInt32(clamping: value)
    return Data([
      UInt8((v >> 21) & 0x7F), UInt8((v >> 14) & 0x7F),
      UInt8((v >> 7) & 0x7F), UInt8(v & 0x7F),
    ])
  }

  private static func decodeSynchsafe(_ bytes: Data) -> Int {
    let slice = [UInt8](bytes.prefix(4))
    guard slice.count == 4 else { return 0 }
    return (Int(slice[0] & 0x7F) << 21) | (Int(slice[1] & 0x7F) << 14)
      | (Int(slice[2] & 0x7F) << 7) | Int(slice[3] & 0x7F)
  }

  /// Drops an existing ID3v2 tag so re-downloading never stacks tags.
  private static func stripExistingTag(_ data: Data) -> Data {
    guard data.count > 10, data.starts(with: Data("ID3".utf8)) else { return data }
    let size = decodeSynchsafe(data.subdata(in: 6..<10))
    let total = 10 + size
    guard total > 0, total < data.count else { return data }
    return data.subdata(in: total..<data.count)
  }

  // MARK: - FLAC

  private struct FlacBlock {
    let type: UInt8
    let data: Data
  }

  private static func embedFLAC(_ tags: Tags, into file: URL) -> Bool {
    guard let data = try? Data(contentsOf: file), data.count > 4,
          data.starts(with: Data("fLaC".utf8)) else { return false }

    var blocks: [FlacBlock] = []
    var offset = 4
    var sawLast = false
    while offset + 4 <= data.count {
      let header = data[offset]
      let isLast = header & 0x80 != 0
      let type = header & 0x7F
      let length = Int(data[offset + 1]) << 16 | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
      let start = offset + 4
      guard start + length <= data.count else { return false }
      blocks.append(FlacBlock(type: type, data: data.subdata(in: start..<(start + length))))
      offset = start + length
      if isLast {
        sawLast = true
        break
      }
    }
    guard sawLast, let streamInfo = blocks.first, streamInfo.type == 0 else { return false }
    let audio = data.subdata(in: offset..<data.count)
    let hasCover = tags.cover != nil && !(tags.cover?.isEmpty ?? true)

    var rebuilt: [FlacBlock] = [streamInfo]
    if let comment = buildVorbisComment(existing: blocks.first(where: { $0.type == 4 })?.data, tags: tags) {
      rebuilt.append(FlacBlock(type: 4, data: comment))
    }
    if hasCover, let cover = tags.cover {
      let picture = buildFlacPicture(cover: cover, mime: tags.coverMime)
      rebuilt.append(FlacBlock(type: 6, data: picture))
    }
    for block in blocks.dropFirst() {
      if block.type == 0 || block.type == 1 || block.type == 4 { continue }
      if block.type == 6, hasCover { continue }
      rebuilt.append(block)
    }

    var output = Data("fLaC".utf8)
    for (index, block) in rebuilt.enumerated() {
      let isLast = index == rebuilt.count - 1
      let length = block.data.count
      guard length <= 0xFF_FFFF else { return false }
      output.append(block.type | (isLast ? 0x80 : 0))
      output.append(UInt8((length >> 16) & 0xFF))
      output.append(UInt8((length >> 8) & 0xFF))
      output.append(UInt8(length & 0xFF))
      output.append(block.data)
    }
    output.append(audio)
    return (try? output.write(to: file, options: .atomic)) != nil
  }

  private static func buildVorbisComment(existing: Data?, tags: Tags) -> Data? {
    let parsed = existing.flatMap(parseVorbisComment)
    let vendor = parsed?.vendor.isEmpty == false ? parsed!.vendor : "Cadence"
    let owned: Set<String> = ["TITLE", "ARTIST", "ALBUM", "LYRICS", "UNSYNCEDLYRICS"]
    var comments = (parsed?.comments ?? []).filter { comment in
      guard let key = comment.split(separator: "=", maxSplits: 1).first else { return true }
      return !owned.contains(key.uppercased())
    }
    if !tags.title.isEmpty { comments.append("TITLE=\(tags.title)") }
    if !tags.artist.isEmpty { comments.append("ARTIST=\(tags.artist)") }
    if !tags.album.isEmpty { comments.append("ALBUM=\(tags.album)") }
    if let lyrics = tags.lyrics, !lyrics.isEmpty { comments.append("LYRICS=\(lyrics)") }
    guard !comments.isEmpty else { return nil }

    var output = Data()
    let vendorData = Data(vendor.utf8)
    appendLE32(&output, UInt32(vendorData.count))
    output.append(vendorData)
    appendLE32(&output, UInt32(comments.count))
    for comment in comments {
      let bytes = Data(comment.utf8)
      appendLE32(&output, UInt32(bytes.count))
      output.append(bytes)
    }
    return output
  }

  private static func parseVorbisComment(_ data: Data) -> (vendor: String, comments: [String])? {
    var offset = 0
    func readLength() -> Int? {
      guard offset + 4 <= data.count else { return nil }
      let value = UInt32(data[offset]) | UInt32(data[offset + 1]) << 8
        | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
      offset += 4
      return Int(value)
    }
    guard let vendorLength = readLength(), offset + vendorLength <= data.count else { return nil }
    let vendor = String(decoding: data[offset..<(offset + vendorLength)], as: UTF8.self)
    offset += vendorLength
    guard let count = readLength() else { return nil }
    var comments: [String] = []
    for _ in 0..<count {
      guard let length = readLength(), offset + length <= data.count else { break }
      comments.append(String(decoding: data[offset..<(offset + length)], as: UTF8.self))
      offset += length
    }
    return (vendor, comments)
  }

  private static func buildFlacPicture(cover: Data, mime: String) -> Data {
    let resolvedMime = normalizedMime(mime, data: cover)
    let (width, height) = imageDimensions(cover)
    var output = Data()
    appendBE32(&output, 3)                          // front cover
    let mimeData = Data(resolvedMime.utf8)
    appendBE32(&output, UInt32(mimeData.count))
    output.append(mimeData)
    appendBE32(&output, 0)                          // empty description
    appendBE32(&output, UInt32(width))
    appendBE32(&output, UInt32(height))
    appendBE32(&output, 24)                         // colour depth
    appendBE32(&output, 0)                          // indexed colours
    appendBE32(&output, UInt32(cover.count))        // picture data length
    output.append(cover)
    return output
  }

  private static func appendLE32(_ output: inout Data, _ value: UInt32) {
    output.append(UInt8(value & 0xFF))
    output.append(UInt8((value >> 8) & 0xFF))
    output.append(UInt8((value >> 16) & 0xFF))
    output.append(UInt8((value >> 24) & 0xFF))
  }

  private static func appendBE32(_ output: inout Data, _ value: UInt32) {
    output.append(UInt8((value >> 24) & 0xFF))
    output.append(UInt8((value >> 16) & 0xFF))
    output.append(UInt8((value >> 8) & 0xFF))
    output.append(UInt8(value & 0xFF))
  }

  // MARK: - M4A / MP4

  private static func embedM4A(_ tags: Tags, into file: URL) async -> Bool {
    let isMP4 = file.pathExtension.lowercased() == "mp4"
    let temp = file.deletingLastPathComponent()
      .appendingPathComponent(".cadence-\(UUID().uuidString).\(isMP4 ? "mp4" : "m4a")")
    let asset = AVURLAsset(url: file)
    guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
      return false
    }
    export.outputURL = temp
    export.outputFileType = isMP4 ? .mp4 : .m4a

    var items: [AVMetadataItem] = []
    func add(_ identifier: AVMetadataIdentifier, _ value: NSCopying & NSObjectProtocol) {
      let item = AVMutableMetadataItem()
      item.identifier = identifier
      item.value = value
      item.extendedLanguageTag = "und"
      items.append(item)
    }
    if !tags.title.isEmpty { add(.iTunesMetadataSongName, tags.title as NSString) }
    if !tags.artist.isEmpty { add(.iTunesMetadataArtist, tags.artist as NSString) }
    if !tags.album.isEmpty { add(.iTunesMetadataAlbum, tags.album as NSString) }
    if let lyrics = tags.lyrics, !lyrics.isEmpty { add(.iTunesMetadataLyrics, lyrics as NSString) }
    if let cover = tags.cover, !cover.isEmpty { add(.iTunesMetadataCoverArt, cover as NSData) }
    export.metadata = items

    let completed: Bool = await withCheckedContinuation { continuation in
      export.exportAsynchronously {
        continuation.resume(returning: export.status == .completed)
      }
    }
    guard completed else {
      try? FileManager.default.removeItem(at: temp)
      return false
    }
    do {
      _ = try FileManager.default.replaceItemAt(file, withItemAt: temp)
      return true
    } catch {
      try? FileManager.default.removeItem(at: temp)
      return false
    }
  }

  // MARK: - image helpers

  private static func normalizedMime(_ mime: String, data: Data) -> String {
    let bytes = [UInt8](data.prefix(12))
    if bytes.count >= 8, Array(bytes[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
      return "image/png"
    }
    if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return "image/jpeg" }
    if bytes.count >= 6, String(bytes: bytes[0..<4], encoding: .ascii) == "GIF8" { return "image/gif" }
    if bytes.count >= 12,
       String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF",
       String(bytes: bytes[8..<12], encoding: .ascii) == "WEBP" { return "image/webp" }
    return mime.isEmpty ? "image/jpeg" : mime
  }

  private static func imageDimensions(_ data: Data) -> (Int, Int) {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
      return (0, 0)
    }
    let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
    let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
    return (width, height)
  }
}
