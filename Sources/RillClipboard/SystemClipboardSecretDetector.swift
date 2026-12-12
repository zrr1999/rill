import Foundation

/// Only used for passive capture. A match rejects the whole copy, including alternate representations.
enum SystemClipboardSecretDetector {
  static func containsSecret(in text: String) -> Bool {
    guard !text.isEmpty else { return false }
    let range = NSRange(location: 0, length: text.utf16.count)
    return patterns.contains { $0.rangeOfFirstMatch(in: text, range: range).location != NSNotFound }
  }

  // Match a distinguishing prefix or context anywhere in the copy. Length alone would drop hashes and IDs.
  private static let patterns = [
    #"-----BEGIN (?:(?:RSA |DSA |EC |OPENSSH |ENCRYPTED )?PRIVATE KEY|PGP PRIVATE KEY BLOCK)-----"#,
    #"(?<![A-Za-z0-9])(?:sk-|[sr]k_(?:live|test)_|gh[pousr]_|github_pat_|glpat-|hf_|xox[baprs]-)[A-Za-z0-9_-]{20}"#,
    #"(?<![A-Za-z0-9])(?:AIza[A-Za-z0-9_-]{35}|(?:AKIA|ASIA)[A-Z0-9]{16}(?![A-Za-z0-9]))"#,
    // Require a boundary outside the base64url alphabet so a long JWT segment is only scanned once.
    #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{6,}+\.[A-Za-z0-9_-]{2,}+\.[A-Za-z0-9_-]{16}"#,
    #"(?i)(?<![a-z0-9])bearer\h+[a-z0-9._~+/-]{16}"#,
    // For assignments also require a digit to avoid common variable names and placeholders.
    #"(?i)(?<![a-z0-9])(?:api[_-]?key|(?:(?:access|auth|refresh)[_-]?)?token|client[_-]?secret|secret[_-]?(?:access[_-]?)?key)"#
      + #"["']?\h*[=:]\h*["']?(?=[a-z0-9._~+/-]{0,63}[0-9])[a-z0-9._~+/-]{16}"#,
  ].map { try! NSRegularExpression(pattern: $0) }
}
