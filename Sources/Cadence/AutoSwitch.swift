import Foundation

/// Error surfaced to the UI when every resolve attempt failed.
struct ResolveFailure: LocalizedError {
  let message: String

  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

/// Cross-platform fallback used when the active 音源 cannot resolve a link on a
/// song's own platform. QQ ↔ 网易云 are tried first because their catalogues
/// overlap heavily and either upstream can be down on its own.
enum AutoSwitch {

  /// Fallback order for `platform`: QQ ↔ 网易云 first, then 酷狗/酷我.
  static func fallbackPlatforms(after platform: Platform, supported: Set<Platform>) -> [Platform] {
    var order: [Platform]
    switch platform {
    case .tx: order = [.wy]
    case .wy: order = [.tx]
    default: order = [.tx, .wy]
    }
    for candidate in [Platform.kg, .kw, .tx, .wy] where !order.contains(candidate) {
      order.append(candidate)
    }
    return order.filter { $0 != platform && supported.contains($0) }
  }

  /// Picks the best-scoring track from one platform's search results.
  static func bestMatch(for song: Song, in results: [Song]) -> Song? {
    var best: (song: Song, score: Double)?
    for candidate in results {
      guard let value = score(candidate, matching: song) else { continue }
      if best == nil || value > best!.score {
        best = (candidate, value)
      }
    }
    return best?.song
  }

  // MARK: - matching

  /// Returns nil when the candidate is clearly a different track or a different
  /// artist; otherwise a 0...1 match score.
  static func score(_ candidate: Song, matching original: Song) -> Double? {
    let nameScore = nameSimilarity(candidate.name, original.name)
    guard nameScore >= 0.72 else { return nil }

    let originalSinger = original.singer.trimmingCharacters(in: .whitespacesAndNewlines)
    let artistScore = originalSinger.isEmpty ? 0.6 : artistSimilarity(candidate.singer, original.singer)
    if !originalSinger.isEmpty, artistScore < 0.4 { return nil }

    var score = nameScore * 0.70 + artistScore * 0.26
    if original.duration > 0, candidate.duration > 0 {
      let delta = abs(original.duration - candidate.duration)
      score += max(0, 1 - delta / 25.0) * 0.04
    } else {
      score += 0.02
    }
    score *= variantPenalty(candidate: candidate.name, original: original.name)
    return score >= 0.62 ? score : nil
  }

  static func nameSimilarity(_ a: String, _ b: String) -> Double {
    let x = normalized(a)
    let y = normalized(b)
    guard !x.isEmpty, !y.isEmpty else { return 0 }
    if x == y { return 1 }
    if x.count >= 2, y.count >= 2, x.contains(y) || y.contains(x) {
      let shorter = Double(min(x.count, y.count))
      let longer = Double(max(x.count, y.count))
      return 0.70 + 0.20 * (shorter / longer)
    }
    return dice(x, y)
  }

  static func artistSimilarity(_ a: String, _ b: String) -> Double {
    let x = normalized(a)
    let y = normalized(b)
    guard !x.isEmpty, !y.isEmpty else { return 0 }
    if x == y { return 1 }
    if x.count >= 2, y.count >= 2, x.contains(y) || y.contains(x) { return 0.85 }

    let setA = Set(tokens(a))
    let setB = Set(tokens(b))
    if !setA.isEmpty, !setB.isEmpty {
      let overlap = setA.intersection(setB).count
      if overlap > 0 {
        let ratio = Double(overlap) / Double(max(setA.count, setB.count))
        return min(0.8, 0.35 + 0.45 * ratio)
      }
    }
    return dice(x, y) * 0.6
  }

  private static let variantMarkers = [
    "live", "acoustic", "instrumental", "inst", "remix", "cover", "karaoke",
    "demo", "伴奏", "现场", "翻唱", "纯音乐", "铃声", "dj", "降调", "升调",
  ]

  private static func variantPenalty(candidate: String, original: String) -> Double {
    let rawCandidate = candidate.lowercased()
    let rawOriginal = original.lowercased()
    for marker in variantMarkers where rawCandidate.contains(marker) && !rawOriginal.contains(marker) {
      return 0.55
    }
    return 1
  }

  private static func normalized(_ text: String) -> String {
    let folded = text.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: nil
    )
    return String(folded.filter { $0.isLetter || $0.isNumber })
  }

  private static func tokens(_ text: String) -> [String] {
    text
      .components(separatedBy: CharacterSet(charactersIn: "/,，、&;；|()（）[]【】-–— "))
      .map { normalized($0) }
      .filter { !$0.isEmpty }
  }

  private static func bigrams(_ text: String) -> [String: Int] {
    let chars = Array(text)
    guard chars.count > 1 else { return chars.isEmpty ? [:] : [text: 1] }
    var counts: [String: Int] = [:]
    for index in 0..<(chars.count - 1) {
      let gram = String([chars[index], chars[index + 1]])
      counts[gram, default: 0] += 1
    }
    return counts
  }

  private static func dice(_ a: String, _ b: String) -> Double {
    if a == b { return 1 }
    let x = bigrams(a)
    let y = bigrams(b)
    let countA = x.values.reduce(0, +)
    let countB = y.values.reduce(0, +)
    guard countA > 0, countB > 0 else { return 0 }
    var overlap = 0
    for (gram, count) in x {
      if let other = y[gram] { overlap += min(count, other) }
    }
    return 2.0 * Double(overlap) / Double(countA + countB)
  }
}
