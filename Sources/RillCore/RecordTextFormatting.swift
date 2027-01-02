import Foundation

public enum RecordTextFormatting {
  private static func regex(_ pattern: String) -> NSRegularExpression {
    do {
      return try NSRegularExpression(pattern: pattern, options: [])
    } catch {
      preconditionFailure("Invalid regex pattern '\(pattern)': \(error)")
    }
  }

  private static let structuralMarkdownPattern = regex(
    #"(?m)^\s{0,3}(#{1,6}\s+\S+|>\s+\S+|[-*+]\s+\S+|\d+\.\s+\S+|```|~~~|\|.+\|)"#
  )
  private static let linkMarkdownPattern = regex(
    #"\[[^\]]+\]\([^)]+\)"#
  )
  private static let imageMarkdownPattern = regex(
    #"!\[([^\]]*)\]\([^)]+\)"#
  )
  private static let markdownLinkCapturePattern = regex(
    #"\[([^\]]+)\]\([^)]+\)"#
  )
  private static let headingPrefixPattern = regex(
    #"(?m)^\s{0,3}#{1,6}\s*"#
  )
  private static let quotePrefixPattern = regex(
    #"(?m)^\s{0,3}>\s*"#
  )
  private static let unorderedListPrefixPattern = regex(
    #"(?m)^\s{0,3}[-*+]\s*"#
  )
  private static let orderedListPrefixPattern = regex(
    #"(?m)^\s{0,3}\d+\.\s*"#
  )
  private static let codeFencePattern = regex(
    #"(?m)^\s*(```|~~~)\s*"#
  )
  private static let emphasisDelimiterPattern = regex(
    #"(\*\*|__|~~|`|\*|_)"#
  )
  private static let tablePipePattern = regex(
    #"\|"#
  )
  private static let strongEmphasisPattern = regex(
    #"(\*\*|__)[^\n]+?(\*\*|__)"#
  )
  private static let inlineCodePattern = regex(
    #"`[^`\n]+`"#
  )

  public static func normalizedSummary(_ text: String) -> String {
    normalizedPrefixSummary(text, limit: nil)
  }

  public static func isLikelyMarkdown(_ text: String) -> Bool {
    guard let start = text.firstIndex(where: { !$0.isWhitespace }),
      let end = text.lastIndex(where: { !$0.isWhitespace })
    else {
      return false
    }
    let nextAfterEnd = text.index(after: end)
    let trimmedUTF8 = text.utf8[start..<nextAfterEnd]

    if containsCodeFence(trimmedUTF8) {
      return true
    }

    var lazyTrimmed: String?
    func trimmedString() -> String {
      if let lazyTrimmed { return lazyTrimmed }
      let resolved =
        (start == text.startIndex && nextAfterEnd == text.endIndex)
        ? text : String(text[start..<nextAfterEnd])
      lazyTrimmed = resolved
      return resolved
    }

    if containsBytePair(trimmedUTF8, UInt8(ascii: "]"), UInt8(ascii: "(")),
      matches(linkMarkdownPattern, in: trimmedString())
    {
      return true
    }
    if containsDoubleDelimiter(trimmedUTF8),
      matches(strongEmphasisPattern, in: trimmedString())
    {
      return true
    }

    switch matchesStructuralMarkdown(trimmedUTF8) {
    case .matched:
      return true
    case .notMatched:
      return false
    case .fallback:
      return matches(structuralMarkdownPattern, in: trimmedString())
    }
  }

  private enum StructuralMarkdownMatch {
    case matched
    case notMatched
    case fallback
  }

  private static func containsCodeFence(_ bytes: String.UTF8View.SubSequence) -> Bool {
    var tickStreak = 0
    var tildeStreak = 0
    for byte in bytes {
      if byte == UInt8(ascii: "`") {
        tickStreak += 1
        if tickStreak == 3 { return true }
        tildeStreak = 0
      } else if byte == UInt8(ascii: "~") {
        tildeStreak += 1
        if tildeStreak == 3 { return true }
        tickStreak = 0
      } else {
        tickStreak = 0
        tildeStreak = 0
      }
    }
    return false
  }

  private static func containsBytePair(
    _ bytes: String.UTF8View.SubSequence,
    _ first: UInt8,
    _ second: UInt8
  ) -> Bool {
    var matchedFirst = false
    for byte in bytes {
      if matchedFirst && byte == second { return true }
      matchedFirst = (byte == first)
    }
    return false
  }

  private static func containsDoubleDelimiter(_ bytes: String.UTF8View.SubSequence) -> Bool {
    var prev: UInt8 = 0
    for byte in bytes {
      if byte == prev && (byte == UInt8(ascii: "*") || byte == UInt8(ascii: "_")) {
        return true
      }
      prev = byte
    }
    return false
  }

  private static func matchesStructuralMarkdown(
    _ bytes: String.UTF8View.SubSequence
  ) -> StructuralMarkdownMatch {
    let end = bytes.endIndex
    var index = bytes.startIndex

    @inline(__always)
    func isASCIIWhitespace(_ byte: UInt8) -> Bool {
      byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    @inline(__always)
    func isASCIILineBreakOrUnicodeBreak(_ pos: String.UTF8View.Index) -> Bool {
      let byte = bytes[pos]
      if byte == 0x0A || byte == 0x0B || byte == 0x0C || byte == 0x0D { return true }
      if byte == 0xC2 {
        let next = bytes.index(after: pos)
        return next < end && bytes[next] == 0x85
      }
      if byte == 0xE2 {
        let next = bytes.index(after: pos)
        if next < end && bytes[next] == 0x80 {
          let third = bytes.index(after: next)
          return third < end && (bytes[third] == 0xA8 || bytes[third] == 0xA9)
        }
      }
      return false
    }

    while index < end {
      var linePos = index
      var spaces = 0
      while linePos < end && spaces < 3 {
        let b = bytes[linePos]
        if b == 0x20 || b == 0x09 {
          spaces += 1
          bytes.formIndex(after: &linePos)
          continue
        }
        if b >= 0x80 || b == 0x0B || b == 0x0C {
          return .fallback
        }
        break
      }

      if linePos < end {
        let head = bytes[linePos]
        if head >= 0x80 {
          // Non-ASCII leading char may be Unicode whitespace/digits for \s{0,3} or \d+\.
          if !(head >= 0xE4 && head <= 0xE9) {
            return .fallback
          }
        } else if head == UInt8(ascii: "#") {
          var cursor = linePos
          var hashCount = 0
          while cursor < end && bytes[cursor] == UInt8(ascii: "#") && hashCount < 7 {
            hashCount += 1
            bytes.formIndex(after: &cursor)
          }
          if hashCount <= 6 && cursor < end {
            let next = bytes[cursor]
            if next >= 0x80 { return .fallback }
            if isASCIIWhitespace(next) { return .matched }
          }
        } else if head == UInt8(ascii: ">") || head == UInt8(ascii: "-") || head == UInt8(ascii: "*")
          || head == UInt8(ascii: "+")
        {
          let nextIdx = bytes.index(after: linePos)
          if nextIdx < end {
            let next = bytes[nextIdx]
            if next >= 0x80 { return .fallback }
            if isASCIIWhitespace(next) { return .matched }
          }
        } else if head >= UInt8(ascii: "0") && head <= UInt8(ascii: "9") {
          var cursor = bytes.index(after: linePos)
          while cursor < end {
            let b = bytes[cursor]
            if b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") {
              bytes.formIndex(after: &cursor)
              continue
            }
            if b >= 0x80 { return .fallback }
            break
          }
          if cursor < end && bytes[cursor] == UInt8(ascii: ".") {
            let afterDot = bytes.index(after: cursor)
            if afterDot < end {
              let next = bytes[afterDot]
              if next >= 0x80 { return .fallback }
              if isASCIIWhitespace(next) { return .matched }
            }
          }
        } else if head == UInt8(ascii: "|") {
          var cursor = bytes.index(after: linePos)
          var innerCount = 0
          while cursor < end && !isASCIILineBreakOrUnicodeBreak(cursor) {
            if bytes[cursor] == UInt8(ascii: "|") {
              if innerCount > 0 { return .matched }
              innerCount = 0
            } else {
              innerCount += 1
            }
            bytes.formIndex(after: &cursor)
          }
        } else if head == UInt8(ascii: "`") || head == UInt8(ascii: "~") {
          var cursor = linePos
          var streak = 0
          while cursor < end && bytes[cursor] == head && streak < 3 {
            streak += 1
            bytes.formIndex(after: &cursor)
          }
          if streak == 3 { return .matched }
        }
      }

      while linePos < end {
        let b = bytes[linePos]
        if b == 0x0A {
          bytes.formIndex(after: &linePos)
          break
        }
        if b == 0x0D {
          bytes.formIndex(after: &linePos)
          if linePos < end && bytes[linePos] == 0x0A {
            bytes.formIndex(after: &linePos)
          }
          break
        }
        if b == 0x0B || b == 0x0C || b == 0xC2 || b == 0xE2 {
          if b == 0x0B || b == 0x0C {
            bytes.formIndex(after: &linePos)
            break
          }
          if b == 0xC2 {
            let next = bytes.index(after: linePos)
            if next < end && bytes[next] == 0x85 {
              linePos = bytes.index(after: next)
              break
            }
          } else if b == 0xE2 {
            let next = bytes.index(after: linePos)
            if next < end && bytes[next] == 0x80 {
              let third = bytes.index(after: next)
              if third < end && (bytes[third] == 0xA8 || bytes[third] == 0xA9) {
                linePos = bytes.index(after: third)
                break
              }
            }
          }
        }
        bytes.formIndex(after: &linePos)
      }
      index = linePos
    }
    return .notMatched
  }

  #if os(macOS)
    public static func renderedMarkdown(_ text: String) -> AttributedString? {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard isLikelyMarkdown(trimmed) else { return nil }

      let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .full,
        failurePolicy: .returnPartiallyParsedIfPossible
      )
      return try? AttributedString(markdown: trimmed, options: options)
    }
  #endif

  public static func summaryText(_ text: String) -> String {
    guard isLikelyMarkdown(text) else {
      return normalizedPrefixSummary(text, limit: nil)
    }

    let stripped = stripMarkdown(text)
    let summarized = normalizedPrefixSummary(stripped, limit: nil)
    return summarized.isEmpty ? normalizedPrefixSummary(text, limit: nil) : summarized
  }

  public static func previewText(_ text: String, limit: Int = 280) -> String {
    guard limit > 0 else { return "" }
    guard isLikelyMarkdown(text) else {
      return normalizedPrefixSummary(text, limit: limit)
    }

    let stripped = stripMarkdown(text)
    let preview = normalizedPrefixSummary(stripped, limit: limit)
    return preview.isEmpty ? normalizedPrefixSummary(text, limit: limit) : preview
  }

  private static func stripMarkdown(_ text: String) -> String {
    var stripped = text
    if stripped.contains("!["), stripped.contains("](") {
      stripped = replacingMatches(of: imageMarkdownPattern, in: stripped, with: "$1")
    }
    if stripped.contains("](") {
      stripped = replacingMatches(of: markdownLinkCapturePattern, in: stripped, with: "$1")
    }
    if stripped.contains("#") {
      stripped = replacingMatches(of: headingPrefixPattern, in: stripped, with: "")
    }
    if stripped.contains(">") {
      stripped = replacingMatches(of: quotePrefixPattern, in: stripped, with: "")
    }
    if stripped.contains("-") || stripped.contains("*") || stripped.contains("+") {
      stripped = replacingMatches(of: unorderedListPrefixPattern, in: stripped, with: "")
    }
    if stripped.contains(".") {
      stripped = replacingMatches(of: orderedListPrefixPattern, in: stripped, with: "")
    }
    if stripped.contains("```") || stripped.contains("~~~") {
      stripped = replacingMatches(of: codeFencePattern, in: stripped, with: "")
    }
    if stripped.contains("*") || stripped.contains("_") || stripped.contains("~") || stripped.contains("`") {
      stripped = replacingMatches(of: emphasisDelimiterPattern, in: stripped, with: "")
    }
    if stripped.contains("|") {
      stripped = stripped.replacingOccurrences(of: "|", with: " ")
    }
    return stripped
  }

  private static func normalizedPrefixSummary(_ text: String, limit: Int?) -> String {
    if let limit, limit <= 0 { return "" }
    var textCopy = text
    if let asciiResult = textCopy.withUTF8({ bytes -> String? in
      for byte in bytes where byte >= 0x80 { return nil }
      guard !bytes.isEmpty else { return "" }

      @inline(__always)
      func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
      }

      var output: [UInt8] = []
      output.reserveCapacity(min(bytes.count, limit ?? bytes.count))
      var pendingSpace = false
      var exceeded = false

      for byte in bytes {
        if isASCIIWhitespace(byte) {
          if !output.isEmpty {
            pendingSpace = true
          }
          continue
        }
        if pendingSpace {
          if let limit, output.count >= limit {
            exceeded = true
            break
          }
          output.append(0x20)
          pendingSpace = false
        }
        if let limit, output.count >= limit {
          exceeded = true
          break
        }
        output.append(byte)
      }

      guard exceeded, let limit else {
        return String(decoding: output, as: UTF8.self)
      }
      if limit == 1 { return "…" }
      var prefixEnd = limit - 1
      while prefixEnd > 0 && isASCIIWhitespace(output[prefixEnd - 1]) {
        prefixEnd -= 1
      }
      var finalBytes = Array(output[..<prefixEnd])
      finalBytes.append(contentsOf: "…".utf8)
      return String(decoding: finalBytes, as: UTF8.self)
    }) {
      return asciiResult
    }

    var result = ""
    if let limit {
      result.reserveCapacity(min(text.utf8.count, limit * 3))
    } else {
      result.reserveCapacity(text.utf8.count)
    }
    var count = 0
    var pendingSpace = false
    var exceeded = false

    for character in text {
      if character.isWhitespace {
        if count > 0 {
          pendingSpace = true
        }
        continue
      }
      if pendingSpace {
        if let limit, count >= limit {
          exceeded = true
          break
        }
        result.append(" ")
        count += 1
        pendingSpace = false
      }
      if let limit, count >= limit {
        exceeded = true
        break
      }
      result.append(character)
      count += 1
    }

    guard exceeded, let limit else {
      return result
    }
    guard limit > 1 else { return "…" }

    let truncated =
      result
      .prefix(limit - 1)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return "\(truncated)…"
  }

  private static func matches(_ expression: NSRegularExpression, in text: String) -> Bool {
    let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
    return expression.firstMatch(in: text, options: [], range: fullRange) != nil
  }

  private static func replacingMatches(
    of expression: NSRegularExpression,
    in text: String,
    with template: String
  ) -> String {
    let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
    return expression.stringByReplacingMatches(in: text, options: [], range: fullRange, withTemplate: template)
  }
}
