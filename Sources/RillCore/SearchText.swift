import Foundation

package enum SearchText {
  package static func fold(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
  }

  package static func words(_ text: String) -> [String] {
    Array(
      Set(
        text.split { character in
          guard let byte = character.asciiValue else { return true }
          return !(97...122).contains(byte) && !(48...57).contains(byte)
        }.map(String.init)))
  }

  package static func isNear(_ query: String, _ word: String) -> Bool {
    if word.hasPrefix(query) { return true }
    let needle = Array(query.utf8), haystack = Array(word.utf8)
    if needle.count >= 2, needle.first == haystack.first,
      (needle.count...(needle.count * 3)).contains(haystack.count)
    {
      var index = 0
      for byte in haystack where index < needle.count {
        if byte == needle[index] { index += 1 }
      }
      if index == needle.count { return true }
    }
    guard needle.count >= 4, !word.contains(where: \.isNumber) else { return false }
    let maximum = min(2, needle.count / 4)
    guard abs(needle.count - haystack.count) <= maximum else { return false }
    var previous = Array(0...haystack.count), beforePrevious = previous
    for i in 1...needle.count {
      var row = [i] + Array(repeating: 0, count: haystack.count)
      for j in 1...haystack.count {
        row[j] = min(
          row[j - 1] + 1, previous[j] + 1,
          previous[j - 1] + (needle[i - 1] == haystack[j - 1] ? 0 : 1))
        if i > 1, j > 1, needle[i - 1] == haystack[j - 2], needle[i - 2] == haystack[j - 1] {
          row[j] = min(row[j], beforePrevious[j - 2] + 1)
        }
      }
      beforePrevious = previous
      previous = row
    }
    return previous[haystack.count] <= maximum
  }
}

package struct SearchApproximation: Sendable {
  package let words: [String]
  package let pinyin: [RomanizedSearchRun]
  package var byteCount: Int {
    words.reduce(0) { $0 + $1.utf8.count }
      + pinyin.reduce(0) { $0 + $1.byteCount }
  }

  package init(_ text: String) throws {
    try Task.checkCancellation()
    words = SearchText.words(text)
    var runs: [RomanizedSearchRun] = []
    var buffer = ""
    func appendRun() throws {
      try Task.checkCancellation()
      if !buffer.isEmpty { runs.append(RomanizedSearchRun(buffer)) }
    }
    for scalar in text.unicodeScalars {
      if (0x3400...0x9FFF).contains(scalar.value) {
        buffer.unicodeScalars.append(scalar)
        if buffer.unicodeScalars.count == 512 {
          try appendRun()
          // Query pinyin is capped at 40 letters; retain overlap across chunks.
          buffer = String(buffer.suffix(40))
        }
      } else if !buffer.isEmpty {
        try appendRun()
        buffer = ""
      }
    }
    try appendRun()
    pinyin = runs
  }
}

package struct RomanizedSearchRun: Sendable {
  let full: String
  let initials: String
  let boundaries: Set<Int>
  package var byteCount: Int { full.utf8.count + initials.utf8.count + boundaries.count * MemoryLayout<Int>.size }

  init(_ text: String) {
    let latin = SearchText.fold(text.applyingTransform(.toLatin, reverse: false) ?? text)
    let syllables = latin.split(whereSeparator: \.isWhitespace)
    full = syllables.joined()
    initials = String(syllables.compactMap(\.first))
    var offsets: Set<Int> = [0], offset = 0
    for syllable in syllables {
      offset += syllable.utf8.count
      offsets.insert(offset)
    }
    boundaries = offsets
  }

  package func matches(_ query: String) -> Bool {
    if initials.contains(query) { return true }
    var start = full.startIndex
    while start < full.endIndex, let range = full.range(of: query, range: start..<full.endIndex) {
      let lower = full.utf8.distance(from: full.startIndex, to: range.lowerBound)
      let upper = lower + query.utf8.count
      if boundaries.contains(lower), boundaries.contains(upper) { return true }
      start = full.index(after: range.lowerBound)
    }
    return false
  }
}
