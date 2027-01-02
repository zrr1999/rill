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

  package static func containsThreeConsecutiveASCIIDigits(_ text: some StringProtocol) -> Bool {
    var streak = 0
    for byte in text.utf8 {
      if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
        streak += 1
        if streak == 3 { return true }
      } else {
        streak = 0
      }
    }
    return false
  }

  package static func isNear(_ query: String, _ word: String) -> Bool {
    if word.hasPrefix(query) { return true }
    let queryUTF8 = query.utf8
    let wordUTF8 = word.utf8
    let needleCount = queryUTF8.count
    let haystackCount = wordUTF8.count
    if needleCount >= 2, queryUTF8.first == wordUTF8.first,
      (needleCount...(needleCount * 3)).contains(haystackCount)
    {
      var queryIndex = queryUTF8.startIndex
      for byte in wordUTF8 where byte == queryUTF8[queryIndex] {
        queryUTF8.formIndex(after: &queryIndex)
        if queryIndex == queryUTF8.endIndex { return true }
      }
    }
    let maximum = min(2, needleCount / 4)
    guard needleCount >= 4,
      abs(needleCount - haystackCount) <= maximum,
      !word.contains(where: \.isNumber)
    else { return false }

    let needle = Array(queryUTF8)
    let haystack = Array(wordUTF8)
    var beforePrevious = Array(0...haystackCount)
    var previous = beforePrevious
    var current = [Int](repeating: 0, count: haystackCount + 1)
    for i in 1...needleCount {
      current[0] = i
      for j in 1...haystackCount {
        var cost = min(
          current[j - 1] + 1,
          previous[j] + 1,
          previous[j - 1] + (needle[i - 1] == haystack[j - 1] ? 0 : 1)
        )
        if i > 1, j > 1, needle[i - 1] == haystack[j - 2], needle[i - 2] == haystack[j - 1] {
          cost = min(cost, beforePrevious[j - 2] + 1)
        }
        current[j] = cost
      }
      swap(&beforePrevious, &previous)
      swap(&previous, &current)
    }
    return previous[haystackCount] <= maximum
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
    var bufferScalarCount = 0
    func appendRun() throws {
      try Task.checkCancellation()
      if !buffer.isEmpty { runs.append(RomanizedSearchRun(buffer)) }
    }
    for scalar in text.unicodeScalars {
      if (0x3400...0x9FFF).contains(scalar.value) {
        buffer.unicodeScalars.append(scalar)
        bufferScalarCount += 1
        if bufferScalarCount == 512 {
          try appendRun()
          // Query pinyin is capped at 40 letters; retain overlap across chunks.
          let overlapStart = buffer.unicodeScalars.index(
            buffer.unicodeScalars.endIndex,
            offsetBy: -40
          )
          buffer = String(buffer.unicodeScalars[overlapStart...])
          bufferScalarCount = 40
        }
      } else if !buffer.isEmpty {
        try appendRun()
        buffer = ""
        bufferScalarCount = 0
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
