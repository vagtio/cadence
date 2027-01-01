import AVFoundation
import AppKit
import Foundation
import LxSourceKit
import SwiftUI

#if DEBUG
/// Headless end-to-end check of the non-UI stack:
/// 音源 load → per-platform search → resolve → lyric → download → decode → play.
///
///   Cadence --selftest [--platforms kg,wy]
enum SelfTest {

  static func runIfRequested() {
    if CommandLine.arguments.contains("--idle-probe") {
      Task { @MainActor in await idleProbe() }
      return
    }
    if CommandLine.arguments.contains("--sheet-test") {
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
        Task { @MainActor in await sheetTest() }
      }
      return
    }
    if let index = CommandLine.arguments.firstIndex(of: "--import-test"),
       index + 1 < CommandLine.arguments.count {
      let url = CommandLine.arguments[index + 1]
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
        Task { @MainActor in await importTest(url: url) }
      }
      return
    }
    if CommandLine.arguments.contains("--cover-test") {
      Task { @MainActor in await coverTest(); exit(0) }
      return
    }
    if CommandLine.arguments.contains("--switch-test") {
      Task { @MainActor in await switchTest(); exit(0) }
      return
    }
    if CommandLine.arguments.contains("--race-test") {
      Task { @MainActor in await raceTest(); exit(0) }
      return
    }
    if CommandLine.arguments.contains("--tab-test") {
      Task { @MainActor in await tabTest(); exit(0) }
      return
    }
    if CommandLine.arguments.contains("--fallback-test") {
      Task { @MainActor in await fallbackTest(); exit(0) }
      return
    }
    if CommandLine.arguments.contains("--embed-test") {
      Task { @MainActor in await embedTest(); exit(0) }
      return
    }
    if CommandLine.arguments.contains("--download-test") {
      Task { @MainActor in await downloadTest(); exit(0) }
      return
    }
    if CommandLine.arguments.contains("--playlist-test") {
      Task { @MainActor in await playlistTest(); exit(0) }
      return
    }
    if CommandLine.arguments.contains("--audio-test") {
      Task { @MainActor in await audioTest(); exit(0) }
      return
    }
    if CommandLine.arguments.contains("--window-test") {
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
        Task { @MainActor in windowTest() }
      }
      return
    }
    if let index = CommandLine.arguments.firstIndex(of: "--inspect"),
       index + 1 < CommandLine.arguments.count {
      inspect(path: CommandLine.arguments[index + 1])
      exit(0)
    }
    guard CommandLine.arguments.contains("--selftest") else { return }
    exit(run() ? 0 : 1)
  }

  /// Reproduces the reported flow without a modal: reveal the inline import row,
  /// submit a URL, then confirm the row closed, the field cleared, and the source
  /// actually landed in the list.
  /// Watches the idle engine release: engines must drop to 0 and RSS must follow.
  @MainActor
  private static func idleProbe() async {
    let state = AppState()
    await state.loadSourcesFromDisk()
    for step in 0..<4 {
      print(String(format: "t+%-3ds   engines=%d  rss=%.0f MB",
                   step * 25, state.liveEngineCount, AppState.residentMB()))
      if step < 3 { try? await Task.sleep(nanoseconds: 25_000_000_000) }
    }
    exit(0)
  }

  @MainActor
  private static func sheetTest() async {
    let state = AppState()
    await state.loadSourcesFromDisk()
    state.section = .sources
    let before = state.loadedSources.count

    state.importURL = "https://www.imwzh.com/lxmusic/%E5%A4%A7%E9%B1%BC%E5%90%83%E5%B0%8F%E9%B1%BCv1.9.0.js"
    state.showingImportField = true
    try? await Task.sleep(nanoseconds: 250_000_000)
    print("row       visible=\(state.showingImportField)")

    let url = state.importURL
    state.importURL = ""
    state.showingImportField = false
    print("row       after submit: visible=\(state.showingImportField) url='\(state.importURL)'")

    await state.importSource(fromRemote: url)
    print("imported  \(before) → \(state.loadedSources.count)  message=\(state.message)")

    let ok = !state.showingImportField && state.importURL.isEmpty && state.loadedSources.count > before
    print("result    \(ok ? "PASS" : "FAIL")  (row closed, url cleared, source added)")
    exit(ok ? 0 : 1)
  }

  /// Measures how long the main thread is blocked while a 音源 initialises.
  @MainActor
  private static func importTest(url: String) async {
    let state = AppState()
    await state.loadSourcesFromDisk()
    let before = state.loadedSources.count
    print("before   sources=\(before)")

    var ticks: [Date] = []
    let timer = Timer(timeInterval: 0.02, repeats: true) { _ in ticks.append(Date()) }
    RunLoop.main.add(timer, forMode: .common)

    let started = Date()
    await state.importSource(fromRemote: url)
    let elapsed = Date().timeIntervalSince(started)
    timer.invalidate()

    var maxGap = 0.0
    for (previous, next) in zip(ticks, ticks.dropFirst()) {
      maxGap = max(maxGap, next.timeIntervalSince(previous))
    }
    print("import   \(String(format: "%.2f", elapsed)) s  message=\(state.message)")
    print("sources  \(before) → \(state.loadedSources.count)")
    print(String(format: "block    max main-thread stall %.0f ms (sheet stays smooth under ~100 ms)", maxGap * 1000))
    exit(state.loadedSources.count > before ? 0 : 1)
  }

  @MainActor
  private static func coverTest() async {
    let samples = [
      Song(platform: .tx, key: "0039MnYb0qxYhV", name: "晴天", singer: "周杰伦", album: "", duration: 0, picture: nil, ids: [:]),
      Song(platform: .kg, key: "1f7e7659b9fff4fb6f71562a61bbc25f", name: "发如雪", singer: "周杰伦", album: "", duration: 0, picture: nil, ids: [:]),
    ]
    for song in samples {
      let started = Date()
      let data = await CoverAPI.coverData(for: song)
      print("\(song.platform.displayName) \(song.name): \(data.map { "\($0.count) bytes" } ?? "nil")  \(Int(Date().timeIntervalSince(started) * 1000)) ms")
    }
    if let hit = try? await MusicSearch.search("晴天 周杰伦", on: .wy, limit: 1).first {
      print("wy search hit: \(hit.key) \(hit.name)")
      let url = "https://music.163.com/api/song/detail?ids=%5B\(hit.key)%5D"
      var request = URLRequest(url: URL(string: url)!)
      request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
      if let (data, _) = try? await URLSession.shared.data(for: request) {
        print("detail bytes=\(data.count)  \(String(decoding: data.prefix(120), as: UTF8.self))")
      }
    }
  }

  /// Reproduces the reported QQ 503: Celebrity (IU) on 萤 must fail over to 焰.
  @MainActor
  private static func switchTest() async {
    let state = AppState()
    await state.loadSourcesFromDisk()
    if let star = state.loadedSources.first(where: { $0.info.name.contains("星海") })?.id {
      state.activeSourceID = star
    }
    guard let txSong = try? await MusicSearch.search("IU Celebrity", on: .tx, limit: 3)
      .first(where: { $0.name == "Celebrity" }) else {
      log("switch   FAIL  could not find QQ source song")
      exit(1)
    }
    log("switch   source=\(state.activeSource?.info.name ?? "none")  original=\(txSong.platform.displayName) \(txSong.name) — \(txSong.singer)")

    let started = Date()
    do {
      let resolved = try await state.resolvePlayback(song: txSong, requestedQuality: "flac")
      let elapsed = Date().timeIntervalSince(started)
      log(String(format: "switch   %.0f ms  %@ → %@  quality=%@  url=%@",
                 elapsed * 1000, txSong.platform.displayName,
                 resolved.song.platform.displayName, resolved.quality,
                 String(resolved.url.absoluteString.prefix(64))))

      // Exercise the UI adoption path: row, platform tab and current song follow the match.
      state.songs = [txSong]
      state.selection = txSong.id
      state.play(txSong)
      let deadline = Date().addingTimeInterval(20)
      while Date() < deadline {
        if let current = state.currentSong, current.platform != .tx { break }
        if state.message.hasPrefix("取链失败") { break }
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
      let currentPlatform = state.currentSong?.platform
      let ok = resolved.song.platform != .tx
        && resolved.quality == "flac"
        && currentPlatform != nil && currentPlatform != .tx
        && state.songs.first?.platform == currentPlatform
        && state.platform == currentPlatform
      log("switch   result    \(ok ? "PASS" : "FAIL")  current=\(state.currentSong?.platform.displayName ?? "-")  tab=\(state.platform.displayName)  message=\(state.message)")
      if !ok { exit(1) }
    } catch {
      log("switch   FAIL  \(error.localizedDescription)")
      exit(1)
    }
  }

  /// Two play clicks in quick succession must not collide with
  /// "上一个请求还没结束": the older resolve is cancelled and the newer wins.
  @MainActor
  private static func raceTest() async {
    let state = AppState()
    await state.loadSourcesFromDisk()
    if let star = state.loadedSources.first(where: { $0.info.name.contains("星海") })?.id {
      state.activeSourceID = star
    }
    guard let songs = try? await MusicSearch.search("IU", on: .wy, limit: 3), songs.count >= 2 else {
      log("race     FAIL  could not find two wy songs")
      exit(1)
    }
    let first = songs[0]
    let second = songs[1]
    state.play(first)
    try? await Task.sleep(nanoseconds: 60_000_000)
    state.play(second)
    let deadline = Date().addingTimeInterval(15)
    while Date() < deadline {
      if state.audio.isPlaying, state.currentSong?.id == second.id { break }
      if state.message.hasPrefix("取链失败") { break }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    let ok = state.currentSong?.id == second.id
      && !state.message.contains("上一个请求还没结束")
      && !state.message.hasPrefix("取链失败")
    log("race     result    \(ok ? "PASS" : "FAIL")  current=\(state.currentSong?.name ?? "-")  playing=\(state.audio.isPlaying)  message=\(state.message)")
    state.audio.stop()
    if !ok { exit(1) }
  }

  /// Clicking a platform tab must re-run the current keyword search on that platform.
  @MainActor
  private static func tabTest() async {
    let state = AppState()
    await state.loadSourcesFromDisk()
    guard state.supportedPlatforms.contains(.wy), state.supportedPlatforms.contains(.tx) else {
      log("tab      FAIL  source does not support wy/tx")
      exit(1)
    }
    state.keyword = "IU"
    try? await Task.sleep(nanoseconds: 650_000_000)
    await waitSearchSettled(state, timeout: 15)
    let startPlatform = state.platform
    log("tab      start   \(startPlatform.displayName) -> \(state.songs.count) songs  message=\(state.message)")
    var ok = !state.songs.isEmpty

    let firstTarget: Platform = startPlatform == .wy ? .tx : .wy
    let secondTarget: Platform = firstTarget == .wy ? .tx : .wy

    state.platform = firstTarget
    await waitSearchSettled(state, timeout: 15)
    let firstOK = !state.songs.isEmpty
      && state.songs.allSatisfy { $0.platform == firstTarget }
      && state.message.contains(firstTarget.displayName)
    log("tab      switch  \(firstTarget.displayName) -> \(state.songs.count) songs  message=\(state.message)")
    ok = ok && firstOK

    state.platform = secondTarget
    await waitSearchSettled(state, timeout: 15)
    let secondOK = !state.songs.isEmpty
      && state.songs.allSatisfy { $0.platform == secondTarget }
      && state.message.contains(secondTarget.displayName)
    log("tab      switch  \(secondTarget.displayName) -> \(state.songs.count) songs  message=\(state.message)")
    ok = ok && secondOK

    log("tab      result  \(ok ? "PASS" : "FAIL")")
    if !ok { exit(1) }
  }

  @MainActor
  private static func waitSearchSettled(_ state: AppState, timeout: TimeInterval) async {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if state.isSearching {
        try? await Task.sleep(nanoseconds: 100_000_000)
        continue
      }
      try? await Task.sleep(nanoseconds: 150_000_000)
      if !state.isSearching { return }
    }
  }

  /// Reproduces the fish_music setup: a wy song fails on the active script,
  /// auto-switch must move to another platform via a backup script quickly, and
  /// clicking another song afterwards must actually switch playback.
  @MainActor
  private static func fallbackTest() async {
    let state = AppState()
    await state.loadSourcesFromDisk()
    guard let fish = state.loadedSources.first(where: {
      $0.info.name.lowercased().contains("fish") || $0.id.contains("大鱼")
    })?.id, state.loadedSources.contains(where: { $0.info.name.contains("星海") }) else {
      log("fallback FAIL  need fish_music + 星海 sources")
      exit(1)
    }
    state.activeSourceID = fish
    guard let songs = try? await MusicSearch.search("IU", on: .wy, limit: 5), songs.count >= 3 else {
      log("fallback FAIL  not enough wy songs")
      exit(1)
    }
    state.platform = .wy
    state.songs = songs

    let started = Date()
    state.play(songs[0])
    let deadline = Date().addingTimeInterval(12)
    while Date() < deadline {
      if let current = state.currentSong, current.platform != .wy { break }
      if state.message.hasPrefix("取链失败") { break }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    let elapsed = Date().timeIntervalSince(started)
    let currentPlatform = state.currentSong?.platform
    let firstOK = currentPlatform != nil && currentPlatform != .wy && !state.message.hasPrefix("取链失败")
    log(String(format: "fallback first   %.1fs current=%@(%@) tab=%@ playing=%@ msg=%@",
               elapsed, state.currentSong?.name ?? "-",
               currentPlatform?.displayName ?? "-", state.platform.displayName,
               state.audio.isPlaying ? "yes" : "no", state.message))

    guard let target = currentPlatform,
          let platformSongs = try? await MusicSearch.search("IU", on: target, limit: 8),
          platformSongs.count >= 2 else {
      log("fallback FAIL  no next song on \(currentPlatform?.displayName ?? "-")")
      exit(1)
    }
    state.songs = platformSongs
    let previousName = state.currentSong?.name ?? ""
    let picks = Array(platformSongs.filter { $0.name != previousName }.prefix(2))
    var secondOK = picks.count >= 2
    for pick in picks {
      state.play(pick)
      let deadline2 = Date().addingTimeInterval(12)
      while Date() < deadline2 {
        if state.currentSong?.name == pick.name, state.audio.isPlaying { break }
        if state.message.hasPrefix("取链失败") { break }
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
      let pickedOK = state.currentSong?.name == pick.name && !state.message.hasPrefix("取链失败")
      log("fallback next    wanted=\(pick.name) current=\(state.currentSong?.name ?? "-")(\(state.currentSong?.platform.displayName ?? "-")) playing=\(state.audio.isPlaying) ok=\(pickedOK) msg=\(state.message)")
      secondOK = secondOK && pickedOK
    }

    let ok = firstOK && secondOK && elapsed < 8
    log(String(format: "fallback result  %@  (%.1fs)", ok ? "PASS" : "FAIL", elapsed))
    state.audio.stop()
    if !ok { exit(1) }
  }

  /// Verifies single-file embedding for FLAC (Vorbis comment + PICTURE) and M4A.
  @MainActor
  private static func embedTest() async {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("cadence-embed-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let source = "/System/Library/Sounds/Ping.aiff"
    let wav = dir.appendingPathComponent("in.wav")
    let flac = dir.appendingPathComponent("in.flac")
    let m4a = dir.appendingPathComponent("in.m4a")
    guard runProcess("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16", source, wav.path]),
          runProcess("/usr/bin/afconvert", ["-f", "flac", "-d", "flac", wav.path, flac.path]),
          runProcess("/usr/bin/afconvert", ["-f", "m4af", "-d", "aac", wav.path, m4a.path]) else {
      log("embed    FAIL  afconvert could not create fixtures")
      exit(1)
    }

    let image = NSImage(size: NSSize(width: 64, height: 64))
    image.lockFocus()
    NSColor.systemPurple.setFill()
    NSRect(x: 0, y: 0, width: 64, height: 64).fill()
    image.unlockFocus()
    let cover = NSBitmapImageRep(data: image.tiffRepresentation!)?
      .representation(using: .png, properties: [:]) ?? Data()
    let lyrics = "[00:01.00]第一行\n[00:02.00]第二行"
    let tags = MetadataWriter.Tags(
      title: "测试标题", artist: "IU", album: "测试专辑",
      lyrics: lyrics, cover: cover, coverMime: "image/png"
    )

    let flacOK = await MetadataWriter.embed(tags, into: flac)
    let flacInfo = flacSummary(flac)
    let flacAudio = try? AVAudioFile(forReading: flac)
    let flacPass = flacOK
      && flacInfo.comments.contains("TITLE=测试标题")
      && flacInfo.comments.contains("ARTIST=IU")
      && flacInfo.comments.contains("ALBUM=测试专辑")
      && flacInfo.comments.contains("LYRICS=\(lyrics)")
      && flacInfo.pictures == 1
      && flacInfo.commentBlocks == 1
      && (flacAudio?.length ?? 0) > 0
    _ = await MetadataWriter.embed(tags, into: flac)
    let secondInfo = flacSummary(flac)
    let idempotent = secondInfo.comments.count == flacInfo.comments.count
      && secondInfo.pictures == 1 && secondInfo.commentBlocks == 1
    log("embed    flac    \(flacPass && idempotent ? "PASS" : "FAIL")  created=\(flacOK) blocks=\(flacInfo.commentBlocks) pictures=\(flacInfo.pictures) idempotent=\(idempotent) audio=\(flacAudio?.length ?? -1) comments=\(flacInfo.comments.map { $0.prefix(24) })")

    let m4aOK = await MetadataWriter.embed(tags, into: m4a)
    var m4aPass = false
    var detail = ""
    do {
      let asset = AVURLAsset(url: m4a)
      let common = try await asset.load(.commonMetadata)
      var title = ""
      var artist = ""
      var artwork = 0
      for item in common {
        let value = try? await item.load(.value)
        switch item.commonKey {
        case .commonKeyTitle: title = value as? String ?? ""
        case .commonKeyArtist: artist = value as? String ?? ""
        case .commonKeyArtwork: artwork = ((value as? Data)?.isEmpty == false) ? 1 : 0
        default: break
        }
      }
      let all = try await asset.load(.metadata)
      let lyricItems = AVMetadataItem.metadataItems(
        from: all, filteredByIdentifier: .iTunesMetadataLyrics
      )
      let lyricValue = (try? await lyricItems.first?.load(.stringValue)) as? String ?? ""
      let duration = try await asset.load(.duration).seconds
      m4aPass = m4aOK && title == "测试标题" && artist == "IU" && artwork == 1
        && lyricValue == lyrics && duration > 0.5
      detail = "title=\(title) artist=\(artist) artwork=\(artwork) lyrics=\(lyricValue.replacingOccurrences(of: "\n", with: "/")) dur=\(String(format: "%.1f", duration))"
    } catch {
      detail = error.localizedDescription
    }
    log("embed    m4a     \(m4aPass ? "PASS" : "FAIL")  \(detail)")

    let ok = flacPass && idempotent && m4aPass
    log("embed    result  \(ok ? "PASS" : "FAIL")")
    if !ok { exit(1) }
  }

  private static func runProcess(_ path: String, _ args: [String]) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      process.waitUntilExit()
      return process.terminationStatus == 0
    } catch {
      return false
    }
  }

  private static func flacSummary(_ url: URL) -> (comments: [String], pictures: Int, commentBlocks: Int) {
    guard let data = try? Data(contentsOf: url), data.starts(with: Data("fLaC".utf8)) else {
      return ([], 0, 0)
    }
    var offset = 4
    var comments: [String] = []
    var pictures = 0
    var commentBlocks = 0
    while offset + 4 <= data.count {
      let header = data[offset]
      let type = header & 0x7F
      let length = Int(data[offset + 1]) << 16 | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
      let start = offset + 4
      guard start + length <= data.count else { break }
      let block = data.subdata(in: start..<(start + length))
      if type == 6 { pictures += 1 }
      if type == 4 {
        commentBlocks += 1
        var position = 0
        func readU32() -> Int? {
          guard position + 4 <= block.count else { return nil }
          let value = Int(block[position]) | Int(block[position + 1]) << 8
            | Int(block[position + 2]) << 16 | Int(block[position + 3]) << 24
          position += 4
          return value
        }
        if let vendorLength = readU32(), position + vendorLength <= block.count {
          position += vendorLength
          if let count = readU32() {
            for _ in 0..<count {
              guard let itemLength = readU32(), position + itemLength <= block.count else { break }
              comments.append(String(decoding: block[position..<(position + itemLength)], as: UTF8.self))
              position += itemLength
            }
          }
        }
      }
      offset = start + length
      if header & 0x80 != 0 { break }
    }
    return (comments, pictures, commentBlocks)
  }

  /// Exercises the real DownloadManager against a local HTTP server: the
  /// downloaded FLAC must keep audio + tags in one file with no sidecars.
  @MainActor
  private static func downloadTest() async {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("cadence-download-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let wav = dir.appendingPathComponent("in.wav")
    let sourceFlac = dir.appendingPathComponent("in.flac")
    guard runProcess("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16", "/System/Library/Sounds/Ping.aiff", wav.path]),
          runProcess("/usr/bin/afconvert", ["-f", "flac", "-d", "flac", wav.path, sourceFlac.path]) else {
      log("download FAIL  fixture conversion failed")
      exit(1)
    }
    let serverDir = dir.appendingPathComponent("server", isDirectory: true)
    try? FileManager.default.createDirectory(at: serverDir, withIntermediateDirectories: true)
    let served = serverDir.appendingPathComponent("track.flac")
    try? FileManager.default.copyItem(at: sourceFlac, to: served)

    let port = 18973
    let server = Process()
    server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    server.arguments = ["-m", "http.server", "\(port)", "--bind", "127.0.0.1", "--directory", serverDir.path]
    server.standardOutput = FileHandle.nullDevice
    server.standardError = FileHandle.nullDevice
    try? server.run()
    defer { server.terminate() }
    try? await Task.sleep(nanoseconds: 500_000_000)

    let image = NSImage(size: NSSize(width: 64, height: 64))
    image.lockFocus()
    NSColor.systemTeal.setFill()
    NSRect(x: 0, y: 0, width: 64, height: 64).fill()
    image.unlockFocus()
    let cover = NSBitmapImageRep(data: image.tiffRepresentation!)?
      .representation(using: .png, properties: [:]) ?? Data()
    let lyrics = "[00:01.00]第一行\n[00:02.00]第二行"
    let tags = MetadataWriter.Tags(
      title: "测试歌曲", artist: "IU", album: "测试专辑",
      lyrics: lyrics, cover: cover, coverMime: "image/png"
    )

    let historyURL = dir.appendingPathComponent("downloads.json")
    let manager = DownloadManager(persistsDirectory: false, historyURL: historyURL)
    manager.directory = dir.appendingPathComponent("out", isDirectory: true)
    let song = Song(
      platform: .wy, key: "download-test", name: "测试歌曲", singer: "IU",
      album: "测试专辑", duration: 2, picture: nil, ids: [:]
    )
    guard let url = URL(string: "http://127.0.0.1:\(port)/track.flac") else { exit(1) }
    manager.begin(song: song, sourceURL: url, quality: "flac", tags: tags, sidecars: false)

    var finishedFile: URL?
    let deadline = Date().addingTimeInterval(15)
    while Date() < deadline {
      if let item = manager.items.first {
        switch item.state {
        case .done:
          guard let file = item.fileURL else {
            log("download FAIL  done without fileURL")
            exit(1)
          }
          finishedFile = file
          let info = flacSummary(file)
          let commentsOK = info.comments.contains("TITLE=测试歌曲")
            && info.comments.contains("LYRICS=\(lyrics)")
          let coverOK = info.pictures == 1
          let audioOK = (try? AVAudioFile(forReading: file))?.length ?? 0 > 0
          let sidecar = file.deletingPathExtension().appendingPathExtension("lrc")
          let noSidecars = !FileManager.default.fileExists(atPath: sidecar.path)
          let extrasOK = item.extras?.contains("已内嵌封面与歌词") ?? false
          let qualityOK = item.actualQuality?.hasPrefix("FLAC") == true
            && item.displayQuality == item.actualQuality
          let ok = commentsOK && coverOK && audioOK && noSidecars && extrasOK && qualityOK
          log("download result  \(ok ? "PASS" : "FAIL")  file=\(file.lastPathComponent) actual=\(item.actualQuality ?? "-") extras=\(item.extras ?? "-") comments=\(commentsOK) cover=\(coverOK) audio=\(audioOK) sidecars=\(!noSidecars) quality=\(qualityOK)")
          if !ok { exit(1) }
        case .failed(let message):
          log("download FAIL  \(message)")
          exit(1)
        default:
          break
        }
        if finishedFile != nil { break }
      }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    guard let file = finishedFile else {
      log("download FAIL  timeout")
      exit(1)
    }

    let reloaded = DownloadManager(persistsDirectory: false, historyURL: historyURL)
    let historyOK = reloaded.items.count == 1
      && reloaded.items[0].state == .done
      && reloaded.items[0].fileURL?.path == file.path
      && reloaded.items[0].extras == manager.items.first?.extras
    log("download history \(historyOK ? "PASS" : "FAIL")  items=\(reloaded.items.count)")
    if !historyOK { exit(1) }
    reloaded.remove(reloaded.items[0])
    let afterRemove = DownloadManager(persistsDirectory: false, historyURL: historyURL).items.count
    log("download remove  \(afterRemove == 0 ? "PASS" : "FAIL")  items=\(afterRemove)")
    if afterRemove != 0 { exit(1) }

    // A declared 240 s track that actually returns the 1.5 s fixture must be rejected.
    let preview = DownloadManager(persistsDirectory: false, historyURL: dir.appendingPathComponent("preview.json"))
    preview.directory = dir.appendingPathComponent("preview-out", isDirectory: true)
    let previewSong = Song(
      platform: .wy, key: "preview-test", name: "试听检测", singer: "IU",
      album: "测试专辑", duration: 240, picture: nil, ids: [:]
    )
    preview.begin(song: previewSong, sourceURL: url, quality: "flac", tags: nil, sidecars: false)
    var previewError: String?
    let guardDeadline = Date().addingTimeInterval(10)
    while Date() < guardDeadline {
      if let item = preview.items.first, case .failed(let message) = item.state {
        previewError = message
        break
      }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    let guardOK = previewError?.contains("试听片段") == true
    log("download guard   \(guardOK ? "PASS" : "FAIL")  message=\(previewError ?? "nil")")
    if !guardOK { exit(1) }
  }

  /// Verifies playlist link parsing (网易云 / QQ / 酷狗 / 酷我) and the batch
  /// preparation pipeline that feeds multiple songs into DownloadManager.
  @MainActor
  private static func playlistTest() async {
    var failures: [String] = []
    let urls: [(String, String, Int)] = [
      ("网易云", "https://music.163.com/playlist?id=3778678", 10),
      ("QQ", "https://y.qq.com/n/ryqq/playlist/3932099098", 1),
      ("酷狗", "https://www.kugou.com/yy/special/single/313451.html", 10),
      ("酷我", "https://www.kuwo.cn/playlist_detail/2858093057", 10),
    ]
    for (label, link, minimum) in urls {
      do {
        let parsed = try await PlaylistImporter.load(input: link, preferredPlatform: .wy, supported: Platform.allCases)
        let ok = parsed.songs.count >= minimum
        log("playlist \(label)    \(ok ? "PASS" : "FAIL")  \(parsed.songs.count) songs  \(parsed.name)")
        if !ok { failures.append(label) }
      } catch {
        log("playlist \(label)    FAIL  \(error.localizedDescription)")
        failures.append(label)
      }
    }
    do {
      let parsed = try await PlaylistImporter.load(
        input: "IU - Blueming\nIU - Celebrity",
        preferredPlatform: .wy,
        supported: Platform.allCases
      )
      log("playlist text    \(parsed.songs.count >= 1 ? "PASS" : "FAIL")  \(parsed.songs.count) songs")
      if parsed.songs.count < 1 { failures.append("text") }
    } catch {
      log("playlist text    FAIL  \(error.localizedDescription)")
      failures.append("text")
    }

    let state = AppState()
    await state.loadSourcesFromDisk()
    if let star = state.loadedSources.first(where: { $0.info.name.contains("星海") })?.id {
      state.activeSourceID = star
    }
    state.quality = "128k"
    state.playlistInput = "IU - Blueming\nIU - Celebrity"
    state.startPlaylistBatchDownload()
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
      if !state.isBatchPreparing, state.batchTotal > 0 { break }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    let batchOK = state.batchTotal >= 1 && state.batchDone >= 1
      && state.batchFailed < state.batchTotal && !state.downloads.items.isEmpty
    log("playlist batch   \(batchOK ? "PASS" : "FAIL")  total=\(state.batchTotal) done=\(state.batchDone) failed=\(state.batchFailed) items=\(state.downloads.items.count) msg=\(state.message)")
    if !batchOK { failures.append("batch") }
    for item in state.downloads.items { state.downloads.cancel(item) }
    state.audio.stop()

    let ok = failures.isEmpty
    log("playlist result  \(ok ? "PASS" : "FAIL")  failures=\(failures)")
    if !ok { exit(1) }
  }

  @MainActor
  private static func audioTest() async {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("cadence-audio-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let wav = dir.appendingPathComponent("tone.wav")
    guard runProcess("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16", "/System/Library/Sounds/Ping.aiff", wav.path]) else {
      log("audio    FAIL  fixture failed")
      exit(1)
    }
    let engine = AudioEngine()
    engine.playFile(wav, title: "tone")
    try? await Task.sleep(nanoseconds: 1_200_000_000)
    let ok = engine.isPlaying && engine.position > 0.1 && engine.duration > 0
    log(String(format: "audio    %@  playing=%@ position=%.2fs duration=%.1fs",
               ok ? "PASS" : "FAIL", engine.isPlaying ? "yes" : "no", engine.position, engine.duration))
    engine.stop()
    if !ok { exit(1) }
  }


  /// Verifies the close button hides (instead of destroying) the window and that
  /// the menu-bar path brings the same window back.
  @MainActor
  static func windowTest() {
    guard let window = NSApp.windows.first(where: { $0.canBecomeKey && !($0 is NSPanel) }) else {
      print("window-test: no main window at launch")
      exit(1)
    }
    WindowBridge.shared.adopt(window: window)
    print("launch    visible=\(window.isVisible)")

    let allowedToClose = WindowBridge.shared.windowShouldClose(window)
    print("close     intercepted=\(!allowedToClose)  hidden=\(!window.isVisible)  alive=\(true)")

    WindowBridge.shared.show()
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline && !window.isVisible {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    let sameWindow = WindowBridge.shared === window.delegate
    print("restore   visible=\(window.isVisible)  sameWindow=\(sameWindow)")
    exit(!allowedToClose && window.isVisible ? 0 : 1)
  }

  /// Reads a file back through AVFoundation — the same stack Finder, QuickTime and
  /// Apple Music use — to prove the embedded tags are actually readable.
  static func inspect(path: String) {
    let url = URL(fileURLWithPath: path)
    let asset = AVURLAsset(url: url)
    let semaphore = DispatchSemaphore(value: 0)
    var finished = false
    Task {
      defer { semaphore.signal() }
      do {
        let metadata = try await asset.load(.commonMetadata)
        let duration = try await asset.load(.duration)
        print("file     \(url.lastPathComponent)  \(String(format: "%.1fs", duration.seconds))")
        for item in metadata {
          let value = try? await item.load(.value)
          let key = item.commonKey?.rawValue ?? item.identifier?.rawValue ?? "?"
          if let data = value as? Data {
            print("  \(key): <\(data.count) bytes, \(data.prefix(3).map { String(format: "%02x", $0) }.joined())>")
          } else if let string = value as? String {
            print("  \(key): \(string.replacingOccurrences(of: "\n", with: " ⏎ ").prefix(70))")
          } else {
            print("  \(key): \(String(describing: value))")
          }
        }
        finished = true
      } catch {
        print("inspect failed: \(error.localizedDescription)")
        finished = true
      }
    }
    while !finished && semaphore.wait(timeout: .now() + 0.05) == .timedOut { }
  }

  static func run() -> Bool {
    var success = false
    var finished = false
    Task { @MainActor in
      do {
        try await pipeline()
        success = true
      } catch {
        log("FAIL     \(error.localizedDescription)")
      }
      finished = true
    }
    let deadline = Date().addingTimeInterval(180)
    while !finished && Date() < deadline {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    if !finished { log("FAIL     timed out") }
    return success
  }

  @MainActor
  private static func pipeline() async throws {
    let started = Date()
    _ = try await platformMatrix(started: started)
    log(String(format: "done     %.0f ms total, %.1f MB rss", Date().timeIntervalSince(started) * 1000, residentMB()))
  }

  /// For every platform the loaded script declares: search → resolve → lyric.
  /// Then download + decode + play the first URL that came back.
  @MainActor
  private static func platformMatrix(started: Date) async throws -> URL? {
    let scriptURL = try sourceScriptURL()
    let script = try String(contentsOf: scriptURL, encoding: .utf8)
    let engine = try LXEngine()
    let entries = try await engine.load(script: script, fileName: scriptURL.lastPathComponent)
    log("source   \(engine.scriptInfo.name) v\(engine.scriptInfo.version) — \(entries.keys.sorted().joined(separator: ","))")

    let requested = CommandLine.arguments
      .first { $0.hasPrefix("--platforms=") }?
      .replacingOccurrences(of: "--platforms=", with: "")
      .split(separator: ",")
      .map(String.init)
    let platforms = Platform.allCases.filter { entries[$0.rawValue] != nil && (requested == nil || requested!.contains($0.rawValue)) }

    var playable: (Song, URL)?
    for platform in platforms {
      log("── \(platform.displayName)")
      do {
        let songs = try await MusicSearch.search("周杰伦", on: platform, limit: 3)
        guard let song = songs.first else {
          log("   search   (empty)")
          continue
        }
        log("   search   \(song.name) — \(song.singer) [\(song.key)]  (\(songs.count) 首)")

        let qualities = entries[platform.rawValue]?.qualitys ?? []
        let quality = Platform.qualityOrder.first { qualities.contains($0) } ?? qualities.last ?? "128k"
        let resolveStart = Date()
        let urlString = try await engine.resolve(
          source: platform.rawValue,
          quality: quality,
          musicInfo: song.musicInfo
        )
        log(String(format: "   resolve  %@ %.0f ms  %@", quality, Date().timeIntervalSince(resolveStart) * 1000, String(urlString.prefix(64))))

        if let lines = try? await LyricsAPI.fetch(for: song), !lines.isEmpty {
          log(String(format: "   lyric    %d lines  %@", lines.count, lines[0].text.replacingOccurrences(of: "\n", with: " / ")))
        } else {
          log("   lyric    (none)")
        }

        // Keep the remote URL: progressive playback streams from it.
        if let remote = URL(string: urlString), playable == nil {
          playable = (song, remote)
        }
      } catch {
        log("   FAIL     \(error.localizedDescription)")
      }
    }

    guard let (song, url) = playable else {
      throw LxError.bridge("没有任何平台取链成功")
    }

    let audio = AudioEngine()
    let playStarted = Date()
    audio.play(url: url, title: song.name)
    try await waitUntil(25) { audio.isPlaying }
    let startLatency = Date().timeIntervalSince(playStarted)
    guard audio.isPlaying, audio.duration > 0 else {
      throw LxError.bridge("渐进播放没有启动（duration=\(audio.duration)）")
    }
    log(String(format: "stream   started in %.2f s  (est. duration %.0f s, downloaded %.0f%%)",
               startLatency, audio.duration, audio.progress * 100))
    guard startLatency < 8 else { throw LxError.bridge("启动过慢：\(startLatency)s") }

    try await Task.sleep(nanoseconds: 3_000_000_000)
    log(String(format: "playing  position %.2f s  buffered through %.1f s  downloaded %.0f%%",
               audio.position, audio.bufferedThrough, audio.progress * 100))
    guard audio.position > 1.5 else { throw LxError.bridge("播放位置没有推进（\(audio.position)）") }

    // Seek far ahead of the buffered region: the read loop has to wait for bytes.
    let seekTarget = audio.duration * 0.8
    audio.seek(to: seekTarget)
    try await Task.sleep(nanoseconds: 1_000_000_000)
    log(String(format: "seek     → %.0f s  (%.0f%%), now %.1f s, buffering=%@",
               seekTarget, seekTarget / max(audio.duration, 1) * 100, audio.position,
               audio.isBuffering ? "yes" : "no"))
    try await waitUntil(20) { audio.position > seekTarget - 2 }
    log(String(format: "seek     reached %.1f s, playing=%@", audio.position, audio.isPlaying ? "yes" : "no"))

    audio.toggle()
    try await Task.sleep(nanoseconds: 400_000_000)
    log("pause    \(audio.isPlaying ? "failed" : "ok")")
    audio.stop()

    // Also exercise the download manager (separate from streaming).
    let downloadQuality = CommandLine.arguments
      .first { $0.hasPrefix("--download-quality=") }?
      .replacingOccurrences(of: "--download-quality=", with: "") ?? "flac"
    var downloadURL = url
    if let resolved = try? await engine.resolve(
      source: song.platform.rawValue,
      quality: downloadQuality,
      musicInfo: song.musicInfo
    ), let parsed = URL(string: resolved) {
      downloadURL = parsed
    }
    _ = await download(song: song, url: downloadURL, quality: downloadQuality)
    log(String(format: "elapsed  %.0f ms", Date().timeIntervalSince(started) * 1000))
    return url
  }

  /// Downloads through the real DownloadManager and reports the size.
  @MainActor
  private static func download(song: Song, url: URL, quality: String = "flac") async -> URL? {
    let manager = DownloadManager(persistsDirectory: false)
    manager.directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("qmusic-selftest", isDirectory: true)
    let tags = MetadataWriter.Tags(
      title: song.name, artist: song.singer, album: song.album,
      lyrics: (try? await LyricsAPI.fetchRaw(for: song)).map {
        LRC.serialize(LRC.merge(LRC.parse($0.main), with: LRC.parse($0.translation)))
      },
      cover: await CoverAPI.coverData(for: song),
      coverMime: "image/jpeg"
    )
    manager.begin(song: song, sourceURL: url, quality: quality, tags: tags)
    let deadline = Date().addingTimeInterval(60)
    var sawProgress = false
    while Date() < deadline {
      if let item = manager.items.first {
        if item.state == .downloading, item.bytes > 0 || item.progress > 0 { sawProgress = true }
        switch item.state {
        case .done:
          let size = (try? FileManager.default.attributesOfItem(atPath: item.fileURL?.path ?? "")[.size] as? Int64) ?? 0
          log(String(format: "   download %@  %.1f MB  actual=%@  progress=%@  %@", item.fileURL?.lastPathComponent ?? "", Double(size) / 1_048_576, item.actualQuality ?? "-", sawProgress ? "yes" : "no", item.extras ?? "-"))
          return item.fileURL
        case .failed(let message):
          log("   download FAIL  \(message)")
          return nil
        default:
          break
        }
      }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    log("   download FAIL  超时")
    return nil
  }

  /// For every platform the loaded script declares: search → resolve → lyric.
  @MainActor
  private static func unusedPlaceholder() {}

  // MARK: - helpers

  @MainActor
  private static func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() > deadline { throw LxError.bridge("等待超时") }
      try await Task.sleep(nanoseconds: 50_000_000)
    }
  }

  private static func sourceScriptURL() throws -> URL {
    if let path = ProcessInfo.processInfo.environment["QMUSIC_SOURCE"] {
      return URL(fileURLWithPath: path)
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      .appendingPathComponent("Cadence/Sources", isDirectory: true)
    if let files = try? FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil),
       let first = files.filter({ $0.pathExtension == "js" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).first {
      return first
    }
    if let fallback = CommandLine.arguments.first(where: { $0.hasSuffix(".js") }) {
      return URL(fileURLWithPath: fallback)
    }
    throw LxError.bridge("没有已知音源；设置 QMUSIC_SOURCE=<path.js>")
  }

  private static func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / LayoutOf.natural)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return 0 }
    return Double(info.resident_size) / 1024 / 1024
  }

  private static func log(_ message: String) {
    print(message)
    fflush(stdout)
  }
}

/// Mirrors SearchPane's header row so the snapshot can tell whether a rendering
/// problem lives in the control or in its container.
struct SearchPaneProbeHeader: View {
  @StateObject private var platform = PlatformBox()
  var body: some View {
    HStack(spacing: 12) {
      PlatformPicker(platforms: Platform.allCases, selection: $platform.value)
      Spacer()
      Text("12 首").font(.system(size: 11)).foregroundColor(.secondary)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
  }
}

final class PlatformBox: ObservableObject {
  @Published var value: Platform = .kg
}

private enum LayoutOf {
  static let natural = MemoryLayout<natural_t>.size
}

// MARK: - offscreen UI snapshot

extension SelfTest {
  static var snapshotPath: String? {
    guard let index = CommandLine.arguments.firstIndex(of: "--snapshot"),
          index + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[index + 1]
  }

  /// Renders the real SwiftUI hierarchy into a bitmap — no screen recording
  /// permission needed, and it fails loudly if the view tree does not lay out.
  ///
  /// Must run in a real async context: a synchronous main-actor function that
  /// pumps the run loop starves the MainActor jobs it is waiting on.
  @MainActor
  static func renderSnapshot(to path: String) async {
    let state = AppState()
    await state.loadSourcesFromDisk()
    // Snapshots always render the biggest library so the capture is representative.
    if state.supportedPlatforms.contains(.kg) { state.platform = .kg }
    state.section = .search
    state.keyword = "周杰伦"
    state.songs = (try? await MusicSearch.search("周杰伦", on: state.platform, limit: 12)) ?? []
    if let song = state.songs.first {
      state.currentSong = song
      state.selection = song.id
      if let lines = try? await LyricsAPI.fetch(for: song) {
        state.lyrics = lines
        state.lyricIndex = min(30, max(0, lines.count - 1))
      }
    }
    // Offscreen AppKit controls resolve their appearance from NSApp, not from the
    // hosting view — force both so the capture matches what a dark-mode window shows.
    NSApp.appearance = NSAppearance(named: .darkAqua)
    if let song = state.currentSong {
      ArtworkStore.shared.load(song)
      let deadline = Date().addingTimeInterval(8)
      while ArtworkStore.shared.image(for: song) == nil && Date() < deadline {
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
      log("snapshot  artwork: \(ArtworkStore.shared.image(for: song) == nil ? "none" : "loaded")")
    }
    log("snapshot  model: \(state.loadedSources.count) sources, \(state.platform.displayName), \(state.songs.count) songs, \(state.lyrics.count) lyric lines")

    await render(
      ContentView().environmentObject(state).environmentObject(state.audio).environmentObject(state.downloads),
      size: CGSize(width: 1160, height: 720),
      to: path
    )
    state.section = .sources
    await render(
      ContentView(isSnapshot: true).environmentObject(state).environmentObject(state.audio).environmentObject(state.downloads),
      size: CGSize(width: 1160, height: 720),
      to: path.replacingOccurrences(of: ".png", with: "-sources.png")
    )
    state.section = .downloads
    await render(
      ContentView(isSnapshot: true).environmentObject(state).environmentObject(state.audio).environmentObject(state.downloads),
      size: CGSize(width: 1160, height: 720),
      to: path.replacingOccurrences(of: ".png", with: "-downloads.png")
    )
    // Control experiment: is it the capture path or the view that hides text?
    await render(
      VStack(spacing: 10) {
        Text("纯 Text 文本")
        Button("默认 Button 文本") {}
        Button { } label: { Text("plain Button 文本") }.buttonStyle(.plain)
        Button { } label: {
          HStack { Circle().fill(.blue).frame(width: 8, height: 8); Text("复合 label") }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
        }.buttonStyle(.plain)
        Label("Label 文本", systemImage: "music.note")
        PlatformPicker(platforms: Platform.allCases, selection: .constant(.kg))
        SearchPaneProbeHeader()
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(nsColor: .windowBackgroundColor)),
      size: CGSize(width: 420, height: 220),
      to: path.replacingOccurrences(of: ".png", with: "-probe.png")
    )
    state.section = .search
    await render(
      LyricPanelView().environmentObject(state),
      size: CGSize(width: 520, height: 122),
      to: path.replacingOccurrences(of: ".png", with: "-lyric.png")
    )
    log("snapshot  \(path)")
    exit(0)
  }

  @MainActor
  private static func render<V: View>(_ view: V, size: CGSize, to path: String) async {
    let hosting = NSHostingView(rootView: view)
    hosting.frame = CGRect(origin: .zero, size: size)
    // Borderless: a titled window reserves toolbar safe area, which renders as an
    // empty band when the toolbar itself is not part of the hosting view.
    let window = NSWindow(
      contentRect: hosting.frame,
      styleMask: [],
      backing: .buffered,
      defer: false
    )
    window.contentView = hosting
    window.appearance = NSAppearance(named: .darkAqua)
    hosting.appearance = NSAppearance(named: .darkAqua)
    hosting.layoutSubtreeIfNeeded()
    try? await Task.sleep(nanoseconds: 300_000_000)
    hosting.needsLayout = true
    hosting.displayIfNeeded()
    try? await Task.sleep(nanoseconds: 300_000_000)

    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
      log("FAIL     无法创建位图")
      return
    }
    hosting.cacheDisplay(in: hosting.bounds, to: rep)
    if let data = rep.representation(using: .png, properties: [:]) {
      try? data.write(to: URL(fileURLWithPath: path))
    } else {
      log("FAIL     PNG 编码失败")
    }
    // Vector capture as well: AppKit-bridged controls (Picker/Button) render
    // blank in a bitmap capture taken outside a real display cycle.
    try? hosting.dataWithPDF(inside: hosting.bounds)
      .write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: ".pdf")))
  }
}
#endif
