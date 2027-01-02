import Foundation

enum QwenStreamingText {
  private static let completeEnvelopeRegex = try? NSRegularExpression(
    pattern: #"(?i)(?:^|\s|(?<=<\|im_end\|>))language[ \t]+(?:(?!\blanguage\b)[^<\r\n]){0,64}<asr_text>"#
  )
  private static let specialTokenRegex = try? NSRegularExpression(
    pattern: #"<\|[^|\r\n]{1,64}\|>"#
  )

  /// Qwen's automatic-language streaming path currently decodes its response
  /// envelope as ordinary text (`language None<asr_text>`). The offline API
  /// parses that envelope, but the upstream incremental session does not. Keep
  /// protocol markers out of the user-visible projection, including a second
  /// partial envelope emitted while a window is being restarted.
  static func sanitize(_ rawCandidate: String) -> String {
    let trimmedRawCandidate = rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !isIncompleteQwenLanguageEnvelope(trimmedRawCandidate) else { return "" }
    guard trimmedRawCandidate.utf8.contains(UInt8(ascii: "<")) else { return trimmedRawCandidate }

    var candidate = trimmedRawCandidate
    if let end = candidate.range(of: "<|im_end|>", options: .backwards),
      isIncompleteQwenLanguageEnvelope(candidate[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines))
    {
      candidate.removeSubrange(end.lowerBound...)
    }
    if candidate.utf8.contains(UInt8(ascii: "<")), let completeEnvelopeRegex {
      let range = NSRange(candidate.startIndex..., in: candidate)
      candidate = completeEnvelopeRegex.stringByReplacingMatches(in: candidate, range: range, withTemplate: " ")
    }

    if candidate.contains("<asr_text>") {
      candidate = candidate.replacingOccurrences(of: "<asr_text>", with: " ")
    }
    if candidate.utf8.contains(UInt8(ascii: "<")), let specialTokenRegex {
      let range = NSRange(candidate.startIndex..., in: candidate)
      candidate = specialTokenRegex.stringByReplacingMatches(
        in: candidate,
        range: range,
        withTemplate: " "
      )
    }

    return candidate.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Incremental decoding exposes the automatic-language response envelope one
  /// token at a time: `language`, `language Chi`, then
  /// `language Chinese<asr_text>`. Until the marker is complete, none of that
  /// prefix is transcript text. Bound the hold to the envelope's 64-character
  /// language field so a genuine longer utterance cannot be hidden forever if
  /// an upstream decoder stops emitting the protocol marker.
  private static func isIncompleteQwenLanguageEnvelope(_ candidate: String) -> Bool {
    guard candidate.count <= 96,
      let firstByte = candidate.utf8.first,
      firstByte == UInt8(ascii: "l") || firstByte == UInt8(ascii: "L")
    else {
      return false
    }
    guard let prefix = candidate.range(of: #"(?i)^language(?:\s+|$)"#, options: .regularExpression) else { return false }
    let field = candidate[prefix.upperBound...]
    if field.isEmpty { return true }
    let label = field.prefix { $0.isLetter || $0 == "-" || $0 == " " }
    let words = label.split(separator: " ")
    guard !words.isEmpty, label.count <= 64,
      words.allSatisfy({ $0.first?.isUppercase == true }) || ["none", "auto", "chinese", "english", "cantonese"].contains(label.lowercased())
    else { return false }
    let marker = field.dropFirst(label.count).lowercased()
    return marker != "<asr_text>" && "<asr_text>".hasPrefix(marker)
  }

}
