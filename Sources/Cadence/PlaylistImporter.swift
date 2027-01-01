import Foundation

struct PlaylistImportError: LocalizedError {
  let message: String

  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

/// Parses share links from 网易云 / QQ / 酷狗 / 酷我, or a plain list of
/// "歌名 - 歌手" lines, into playable `Song` values for batch download.
enum PlaylistImporter {

  struct Result {
    let name: String
    let songs: [Song]
  }

  private static let userAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

  static func load(input: String, preferredPlatform: Platform, supported: [Platform]) async throws -> Result {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { throw PlaylistImportError("请输入歌单链接或歌曲列表") }
    if let url = extractURL(text) {
      return try await fetch(url)
    }
    return try await loadLines(text, preferredPlatform: preferredPlatform, supported: supported)
  }

  // MARK: - URL dispatch

  private static func extractURL(_ text: String) -> URL? {
    guard let range = text.range(of: #"https?://[^\s"'<>]+"#, options: .regularExpression) else {
      return nil
    }
    let raw = String(text[range])
      .trimmingCharacters(in: CharacterSet(charactersIn: ".,;，。；、)）"))
    return URL(string: raw)
  }

  private static func fetch(_ url: URL) async throws -> Result {
    var target = url
    if let host = url.host?.lowercased(), !isKnownHost(host) {
      if let resolved = await followRedirect(url) { target = resolved }
    }
    let host = target.host?.lowercased() ?? ""
    if host.contains("music.163.com") || host.contains("163cn.tv") {
      return try await fetchNetease(target)
    }
    if host.contains("y.qq.com") {
      return try await fetchQQ(target)
    }
    if host.contains("kugou.com") {
      return try await fetchKugou(target)
    }
    if host.contains("kuwo.cn") {
      return try await fetchKuwo(target)
    }
    throw PlaylistImportError("暂不支持该歌单链接（支持网易云 / QQ / 酷狗 / 酷我）")
  }

  private static func isKnownHost(_ host: String) -> Bool {
    ["music.163.com", "163cn.tv", "y.qq.com", "kugou.com", "kuwo.cn"].contains { host.contains($0) }
  }

  private static func followRedirect(_ url: URL) async -> URL? {
    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    request.timeoutInterval = 8
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    guard let (_, response) = try? await URLSession.shared.data(for: request) else { return nil }
    return response.url
  }

  private static func firstMatch(_ text: String, _ pattern: String) -> String? {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
      return nil
    }
    let range = NSRange(text.startIndex..., in: text)
    guard let match = regex.firstMatch(in: text, range: range),
          match.numberOfRanges > 1,
          let valueRange = Range(match.range(at: 1), in: text) else { return nil }
    return String(text[valueRange])
  }

  private static func queryValue(_ name: String, in url: URL) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?
      .queryItems?
      .first { $0.name.lowercased() == name.lowercased() }?
      .value
  }

  // MARK: - 网易云

  private static func fetchNetease(_ url: URL) async throws -> Result {
    let raw = url.absoluteString
    guard let id = queryValue("id", in: url)
      ?? firstMatch(raw, #"/playlist/(\d+)"#)
      ?? firstMatch(raw, #"[?&#]id=(\d+)"#) else {
      throw PlaylistImportError("网易云歌单链接里没有找到 id")
    }
    var components = URLComponents(string: "https://music.163.com/api/playlist/detail")!
    components.queryItems = [URLQueryItem(name: "id", value: id)]
    let object = try await getJSON(components.url!, referer: "https://music.163.com/")
    guard let result = object["result"] as? [String: Any],
          let tracks = result["tracks"] as? [[String: Any]] else {
      throw PlaylistImportError("网易云歌单解析失败")
    }
    let name = result["name"] as? String ?? "网易云歌单"
    let songs: [Song] = tracks.compactMap { item in
      guard let sid = item["id"] as? Int, let title = item["name"] as? String, !title.isEmpty else {
        return nil
      }
      let artists = (item["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
      let album = item["album"] as? [String: Any]
      let albumId = (album?["id"] as? Int).map(String.init) ?? ""
      return Song(
        platform: .wy,
        key: String(sid),
        name: title,
        singer: artists.joined(separator: "/"),
        album: album?["name"] as? String ?? "",
        duration: Double(item["duration"] as? Int ?? 0) / 1000,
        picture: album?["picUrl"] as? String,
        ids: ["songmid": String(sid), "songId": String(sid), "albumId": albumId]
      )
    }
    guard !songs.isEmpty else { throw PlaylistImportError("网易云歌单里没有可下载的歌曲") }
    return Result(name: name, songs: songs)
  }

  // MARK: - QQ 音乐

  private static func fetchQQ(_ url: URL) async throws -> Result {
    let raw = url.absoluteString
    guard let id = firstMatch(raw, #"/playlist/(\d+)"#)
      ?? queryValue("disstid", in: url)
      ?? queryValue("id", in: url)
      ?? firstMatch(raw, #"[?&]id=(\d+)"#) else {
      throw PlaylistImportError("QQ 歌单链接里没有找到 id")
    }
    let api = "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg"
      + "?type=1&json=1&utf8=1&disstid=\(id)"
      + "&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
    guard let apiURL = URL(string: api) else { throw PlaylistImportError("QQ 歌单链接无效") }
    let object = try await getJSON(apiURL, referer: "https://y.qq.com/")
    guard let cdlist = object["cdlist"] as? [[String: Any]], let first = cdlist.first else {
      throw PlaylistImportError("QQ 歌单解析失败")
    }
    let name = first["dissname"] as? String ?? "QQ 歌单"
    let list = first["songlist"] as? [[String: Any]] ?? []
    let songs: [Song] = list.compactMap { item in
      guard let mid = (item["songmid"] as? String) ?? (item["mid"] as? String), !mid.isEmpty else { return nil }
      let title = item["songname"] as? String ?? item["name"] as? String ?? item["title"] as? String ?? ""
      guard !title.isEmpty else { return nil }
      let singers = (item["singer"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
      let mediaMid = item["strMediaMid"] as? String ?? mid
      let songId: String
      if let value = item["songid"] as? Int { songId = String(value) }
      else if let value = item["songid"] as? NSNumber { songId = value.stringValue }
      else if let value = item["id"] as? Int { songId = String(value) }
      else if let value = item["id"] as? NSNumber { songId = value.stringValue }
      else { songId = "" }
      return Song(
        platform: .tx,
        key: mid,
        name: title,
        singer: singers.joined(separator: "/"),
        album: (item["albumname"] as? String)
          ?? ((item["album"] as? [String: Any])?["name"] as? String) ?? "",
        duration: Double(item["interval"] as? Int ?? 0),
        picture: nil,
        ids: ["songmid": mid, "strMediaMid": mediaMid, "songId": songId]
      )
    }
    guard !songs.isEmpty else { throw PlaylistImportError("QQ 歌单里没有可下载的歌曲") }
    return Result(name: name, songs: songs)
  }

  // MARK: - 酷狗

  private static func fetchKugou(_ url: URL) async throws -> Result {
    let raw = url.absoluteString
    guard let id = firstMatch(raw, #"special/single/(\d+)"#)
      ?? firstMatch(raw, #"plist/list/(\d+)"#)
      ?? queryValue("specialid", in: url)
      ?? firstMatch(raw, #"/(\d+)\.html"#) else {
      throw PlaylistImportError("酷狗歌单链接里没有找到 id")
    }
    func pageURL(_ page: Int) -> URL? {
      URL(string: "http://mobilecdn.kugou.com/api/v3/special/song?specialid=\(id)&page=\(page)&pagesize=100&version=8990")
    }
    guard let firstURL = pageURL(1),
          let firstObject = try? await getJSON(firstURL, referer: "https://www.kugou.com/"),
          let firstData = firstObject["data"] as? [String: Any] else {
      throw PlaylistImportError("酷狗歌单解析失败")
    }
    var songs = parseKugouSongs(firstData["info"] as? [[String: Any]] ?? [])
    let total = firstData["total"] as? Int ?? songs.count
    let lastPage = min(20, max(1, (min(total, 500) + 99) / 100))
    if lastPage > 1 {
      let extra: [(Int, [Song])] = await withTaskGroup(of: (Int, [Song]).self) { group in
        for page in 2...lastPage {
          guard let pageURL = pageURL(page) else { continue }
          group.addTask {
            guard let object = try? await getJSON(pageURL, referer: "https://www.kugou.com/"),
                  let data = object["data"] as? [String: Any] else { return (page, []) }
            return (page, parseKugouSongs(data["info"] as? [[String: Any]] ?? []))
          }
        }
        var pages: [(Int, [Song])] = []
        for await item in group { pages.append(item) }
        return pages.sorted { $0.0 < $1.0 }
      }
      for (_, list) in extra { songs.append(contentsOf: list) }
    }
    guard !songs.isEmpty else { throw PlaylistImportError("酷狗歌单解析失败") }
    return Result(name: "酷狗歌单", songs: Array(songs.prefix(500)))
  }

  private static func parseKugouSongs(_ info: [[String: Any]]) -> [Song] {
    var songs: [Song] = []
    for item in info {
      guard let hash = item["hash"] as? String, let filename = item["filename"] as? String else {
        continue
      }
      var singer = ""
      var title = filename
      if let range = filename.range(of: " - ") {
        singer = String(filename[..<range.lowerBound])
        title = String(filename[range.upperBound...])
      }
      title = title.trimmingCharacters(in: .whitespaces)
      guard !title.isEmpty else { continue }
      let key = hash.lowercased()
      let albumId = String(describing: item["album_id"] ?? "")
      songs.append(Song(
        platform: .kg,
        key: key,
        name: title,
        singer: singer,
        album: item["album_name"] as? String ?? "",
        duration: Double(item["duration"] as? Int ?? 0),
        picture: nil,
        ids: ["hash": key, "songmid": key, "albumId": albumId]
      ))
    }
    return songs
  }

  // MARK: - 酷我

  private static func fetchKuwo(_ url: URL) async throws -> Result {
    let raw = url.absoluteString
    guard let id = firstMatch(raw, #"playlist(?:_detail)?/(\d+)"#)
      ?? queryValue("pid", in: url) else {
      throw PlaylistImportError("酷我歌单链接里没有找到 id")
    }
    var songs: [Song] = []
    var total = Int.max
    var playlistName = "酷我歌单"
    for page in 0..<5 {
      let api = "http://nplserver.kuwo.cn/pl.svc?op=getlistinfo&pid=\(id)&pn=\(page)&rn=100"
        + "&encode=utf8&keyset=pl2012&identity=kuwo&pcmp4=1&vipver=MUSIC_9.0.5.0_W1&newver=1"
      guard let apiURL = URL(string: api) else { break }
      guard let object = try? await getJSON(apiURL, referer: "https://www.kuwo.cn/"),
            let music = object["musiclist"] as? [[String: Any]], !music.isEmpty else { break }
      if page == 0, let info = object["info"] as? String, !info.isEmpty {
        playlistName = info
      }
      if let value = object["total"] as? Int { total = value }
      for item in music {
        let rid = String(describing: item["rid"] ?? item["id"] ?? "")
        guard !rid.isEmpty, rid != "0" else { continue }
        let title = item["name"] as? String ?? item["songname"] as? String ?? ""
        guard !title.isEmpty else { continue }
        let artist = item["artist"] as? String ?? item["FARTIST"] as? String ?? ""
        let album = item["album"] as? String ?? ""
        let duration = Double(String(describing: item["duration"] ?? "0")) ?? 0
        songs.append(Song(
          platform: .kw,
          key: rid,
          name: title,
          singer: artist,
          album: album,
          duration: duration,
          picture: item["musicPic"] as? String,
          ids: ["rid": rid, "songmid": rid]
        ))
      }
      if songs.count >= total || songs.count >= 500 { break }
    }
    guard !songs.isEmpty else { throw PlaylistImportError("酷我歌单解析失败或不是公开歌单") }
    return Result(name: playlistName, songs: songs)
  }

  // MARK: - plain text list

  private static func loadLines(
    _ text: String,
    preferredPlatform: Platform,
    supported: [Platform]
  ) async throws -> Result {
    var queries: [String] = []
    for rawLine in text.split(whereSeparator: \.isNewline) {
      var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty else { continue }
      if line.hasPrefix("#EXTINF:") {
        if let comma = line.lastIndex(of: ",") {
          line = String(line[line.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
        } else {
          continue
        }
      } else if line.hasPrefix("#") {
        continue
      }
      if line.hasPrefix("\""), line.hasSuffix("\""), line.count > 1 {
        line = String(line.dropFirst().dropLast())
      }
      if !line.isEmpty { queries.append(line) }
      if queries.count >= 200 { break }
    }
    guard !queries.isEmpty else { throw PlaylistImportError("没有找到可识别的歌曲") }

    let platforms = [preferredPlatform] + supported.filter { $0 != preferredPlatform }
    var songs: [Song] = []
    var missing = 0
    var start = 0
    while start < queries.count {
      let chunk = Array(queries[start..<min(start + 6, queries.count)])
      let hits = await withTaskGroup(of: (Int, Song?).self) { group in
        for (offset, query) in chunk.enumerated() {
          group.addTask { (offset, await findSong(query, platforms: platforms)) }
        }
        var result = [(Int, Song?)](repeating: (0, nil), count: chunk.count)
        for await (offset, song) in group {
          if offset < result.count { result[offset] = (offset, song) }
        }
        return result.map(\.1)
      }
      for song in hits {
        guard let song else {
          missing += 1
          continue
        }
        if !songs.contains(where: { $0.id == song.id }) { songs.append(song) }
      }
      start += chunk.count
    }
    guard !songs.isEmpty else { throw PlaylistImportError("没有搜索到可下载的歌曲") }
    let name = missing > 0 ? "文本列表（\(songs.count) 首，\(missing) 首未找到）" : "文本列表"
    return Result(name: name, songs: songs)
  }

  private static func findSong(_ query: String, platforms: [Platform]) async -> Song? {
    for platform in platforms {
      if let first = try? await MusicSearch.search(query, on: platform, limit: 3).first {
        return first
      }
    }
    return nil
  }

  // MARK: - transport

  private static func getJSON(_ url: URL, referer: String?) async throws -> [String: Any] {
    var request = URLRequest(url: url)
    request.timeoutInterval = 12
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw PlaylistImportError("歌单接口返回 HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
    }
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw PlaylistImportError("歌单接口返回格式无法识别")
    }
    return object
  }
}
