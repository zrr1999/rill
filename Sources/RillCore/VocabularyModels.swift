import Foundation
import Synchronization

public enum VocabularyRuleKind: String, Codable, Sendable, Equatable {
  case mapping
  case hotword
}

public enum VocabularyMatchMode: String, Codable, Sendable, Equatable {
  case exactPhrase
  case wordBoundary
  case regex
}

public struct VocabularyRuleScope: Codable, Sendable, Equatable, Hashable {
  public var bundleIdentifier: String?
  public var recordCollectionID: UUID?
  public var locale: String?

  public init(
    bundleIdentifier: String? = nil,
    recordCollectionID: UUID? = nil,
    locale: String? = nil
  ) {
    self.bundleIdentifier = bundleIdentifier
    self.recordCollectionID = recordCollectionID
    self.locale = locale
  }

  public func matches(_ context: VocabularyRuleContext) -> Bool {
    if let bundleIdentifier, bundleIdentifier != context.bundleIdentifier {
      return false
    }
    if let recordCollectionID, recordCollectionID != context.recordCollectionID {
      return false
    }
    if let locale, locale != context.locale {
      return false
    }
    return true
  }

  public static let any = VocabularyRuleScope()

  private enum CodingKeys: String, CodingKey {
    case bundleIdentifier
    case recordCollectionID
    case legacyClipboardGroupID = "clipboardGroupID"
    case locale
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
    recordCollectionID =
      try container.decodeIfPresent(UUID.self, forKey: .recordCollectionID)
      ?? container.decodeIfPresent(UUID.self, forKey: .legacyClipboardGroupID)
    locale = try container.decodeIfPresent(String.self, forKey: .locale)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(bundleIdentifier, forKey: .bundleIdentifier)
    try container.encodeIfPresent(recordCollectionID, forKey: .recordCollectionID)
    try container.encodeIfPresent(locale, forKey: .locale)
  }
}

public struct VocabularyRule: Identifiable, Codable, Sendable, Equatable {
  public var id: UUID
  public var kind: VocabularyRuleKind
  public var enabled: Bool
  public var pattern: String
  public var replacement: String
  public var matchMode: VocabularyMatchMode
  public var caseSensitive: Bool
  public var scope: VocabularyRuleScope
  public var priority: Int
  public var createdAt: Date

  public init(
    id: UUID = UUID(),
    kind: VocabularyRuleKind = .mapping,
    enabled: Bool = true,
    pattern: String,
    replacement: String,
    matchMode: VocabularyMatchMode = .exactPhrase,
    caseSensitive: Bool = false,
    scope: VocabularyRuleScope = .init(),
    priority: Int = 0,
    createdAt: Date = Date()
  ) {
    self.id = id
    self.kind = kind
    self.enabled = enabled
    self.pattern = pattern
    self.replacement = replacement
    self.matchMode = matchMode
    self.caseSensitive = caseSensitive
    self.scope = scope
    self.priority = priority
    self.createdAt = createdAt
  }
}

public struct VocabularyRuleContext: Codable, Sendable, Equatable {
  public var bundleIdentifier: String?
  public var recordCollectionID: UUID?
  public var locale: String?

  public init(
    bundleIdentifier: String? = nil,
    recordCollectionID: UUID? = nil,
    locale: String? = nil
  ) {
    self.bundleIdentifier = bundleIdentifier
    self.recordCollectionID = recordCollectionID
    self.locale = locale
  }

  public init(
    contextSnapshot: ContextSnapshot,
    recordCollectionID: UUID? = nil,
    locale: String? = nil
  ) {
    self.init(
      bundleIdentifier: contextSnapshot.focus.bundleIdentifier,
      recordCollectionID: recordCollectionID,
      locale: locale
    )
  }

  private enum CodingKeys: String, CodingKey {
    case bundleIdentifier
    case recordCollectionID
    case legacyClipboardGroupID = "clipboardGroupID"
    case locale
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
    recordCollectionID =
      try container.decodeIfPresent(UUID.self, forKey: .recordCollectionID)
      ?? container.decodeIfPresent(UUID.self, forKey: .legacyClipboardGroupID)
    locale = try container.decodeIfPresent(String.self, forKey: .locale)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(bundleIdentifier, forKey: .bundleIdentifier)
    try container.encodeIfPresent(recordCollectionID, forKey: .recordCollectionID)
    try container.encodeIfPresent(locale, forKey: .locale)
  }
}

public enum VocabularyApplicationIssueKind: String, Codable, Sendable, Equatable {
  case emptyPattern
  case invalidRegex
}

public struct VocabularyApplicationIssue: Error, Codable, Sendable, Equatable {
  public var ruleID: UUID
  public var kind: VocabularyApplicationIssueKind
  public var message: String

  public init(ruleID: UUID, kind: VocabularyApplicationIssueKind, message: String) {
    self.ruleID = ruleID
    self.kind = kind
    self.message = message
  }
}

public struct VocabularyRuleApplication: Codable, Sendable, Equatable {
  public var ruleID: UUID
  public var pattern: String
  public var replacement: String
  public var matchCount: Int

  public init(ruleID: UUID, pattern: String, replacement: String, matchCount: Int) {
    self.ruleID = ruleID
    self.pattern = pattern
    self.replacement = replacement
    self.matchCount = matchCount
  }
}

public struct VocabularyApplicationResult: Codable, Sendable, Equatable {
  public var text: String
  public var applications: [VocabularyRuleApplication]
  public var issues: [VocabularyApplicationIssue]

  public init(
    text: String,
    applications: [VocabularyRuleApplication] = [],
    issues: [VocabularyApplicationIssue] = []
  ) {
    self.text = text
    self.applications = applications
    self.issues = issues
  }

  public var changed: Bool {
    applications.contains { $0.matchCount > 0 }
  }
}

public enum VocabularyRuleApplicator {
  public static func apply(
    text: String,
    rules: [VocabularyRule],
    context: VocabularyRuleContext = .init()
  ) -> VocabularyApplicationResult {
    var output = text
    var applications: [VocabularyRuleApplication] = []
    var issues: [VocabularyApplicationIssue] = []

    for rule in orderedApplicableRules(rules, context: context) {
      let replacement = replacing(in: output, with: rule)
      switch replacement {
      case .success(let result):
        output = result.text
        if result.matchCount > 0 {
          applications.append(
            VocabularyRuleApplication(
              ruleID: rule.id,
              pattern: rule.pattern,
              replacement: rule.replacement,
              matchCount: result.matchCount
            )
          )
        }
      case .failure(let issue):
        issues.append(issue)
      }
    }

    return VocabularyApplicationResult(text: output, applications: applications, issues: issues)
  }

  private static func orderedApplicableRules(
    _ rules: [VocabularyRule],
    context: VocabularyRuleContext
  ) -> [VocabularyRule] {
    rules
      .filter { rule in
        rule.enabled && rule.kind == .mapping && rule.scope.matches(context)
      }
      .sorted { lhs, rhs in
        if lhs.priority != rhs.priority {
          return lhs.priority > rhs.priority
        }
        if lhs.createdAt != rhs.createdAt {
          return lhs.createdAt < rhs.createdAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
      }
  }

  private struct RegexCacheKey: Hashable, Sendable {
    let pattern: String
    let caseSensitive: Bool
  }

  private struct CompiledRegex: @unchecked Sendable {
    let value: NSRegularExpression
  }

  private struct RegexCache: Sendable {
    private static let capacity = 256
    private var entries: [RegexCacheKey: CompiledRegex] = [:]
    private var insertionOrder: [RegexCacheKey] = []
    private var evictCursor = 0

    mutating func regex(for key: RegexCacheKey) throws -> NSRegularExpression {
      if let cached = entries[key] {
        return cached.value
      }
      let options: NSRegularExpression.Options = key.caseSensitive ? [] : [.caseInsensitive]
      let compiled = try NSRegularExpression(pattern: key.pattern, options: options)
      if insertionOrder.count < Self.capacity {
        insertionOrder.append(key)
      } else {
        entries.removeValue(forKey: insertionOrder[evictCursor])
        insertionOrder[evictCursor] = key
        evictCursor = (evictCursor + 1) % Self.capacity
      }
      entries[key] = CompiledRegex(value: compiled)
      return compiled
    }
  }

  private static let regexCache = Mutex(RegexCache())

  private static func replacingASCIIExactPhrase(
    in text: String,
    pattern: String,
    replacement: String,
    caseSensitive: Bool
  ) -> (text: String, matchCount: Int)? {
    var textCopy = text
    var patternCopy = pattern
    return textCopy.withUTF8 { textBytes in
      patternCopy.withUTF8 { patternBytes in
        for byte in patternBytes where byte >= 0x80 { return nil }
        for byte in textBytes where byte >= 0x80 { return nil }
        let needleCount = patternBytes.count
        let hayCount = textBytes.count
        guard needleCount > 0, hayCount >= needleCount else {
          return (text, 0)
        }

        @inline(__always)
        func asciiEqual(_ a: UInt8, _ b: UInt8) -> Bool {
          if a == b { return true }
          guard !caseSensitive else { return false }
          let lowerA = (a >= 0x41 && a <= 0x5A) ? (a | 0x20) : a
          let lowerB = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
          return lowerA == lowerB
        }

        let firstTarget = patternBytes[0]
        let limit = hayCount - needleCount
        var cursor = 0
        var matchCount = 0
        var outputBytes: [UInt8] = []
        let replacementUTF8 = replacement.utf8

        var index = 0
        while index <= limit {
          if asciiEqual(textBytes[index], firstTarget) {
            var matched = true
            var inner = 1
            while inner < needleCount {
              if !asciiEqual(textBytes[index + inner], patternBytes[inner]) {
                matched = false
                break
              }
              inner += 1
            }
            if matched {
              if matchCount == 0 {
                outputBytes.reserveCapacity(hayCount + replacementUTF8.count)
              }
              if cursor < index {
                outputBytes.append(contentsOf: textBytes[cursor..<index])
              }
              outputBytes.append(contentsOf: replacementUTF8)
              matchCount += 1
              index += needleCount
              cursor = index
              continue
            }
          }
          index += 1
        }

        guard matchCount > 0 else { return (text, 0) }
        if cursor < hayCount {
          outputBytes.append(contentsOf: textBytes[cursor..<hayCount])
        }
        return (String(decoding: outputBytes, as: UTF8.self), matchCount)
      }
    }
  }

  private static func replacing(
    in text: String,
    with rule: VocabularyRule
  ) -> Result<(text: String, matchCount: Int), VocabularyApplicationIssue> {
    guard !rule.pattern.isEmpty else {
      return .failure(
        VocabularyApplicationIssue(
          ruleID: rule.id,
          kind: .emptyPattern,
          message: "Vocabulary rule pattern is empty."
        )
      )
    }

    if rule.matchMode == .exactPhrase,
      let fastResult = replacingASCIIExactPhrase(
        in: text,
        pattern: rule.pattern,
        replacement: rule.replacement,
        caseSensitive: rule.caseSensitive
      )
    {
      return .success(fastResult)
    }

    let pattern: String
    switch rule.matchMode {
    case .exactPhrase:
      pattern = NSRegularExpression.escapedPattern(for: rule.pattern)
    case .wordBoundary:
      pattern = "\\b\(NSRegularExpression.escapedPattern(for: rule.pattern))\\b"
    case .regex:
      pattern = rule.pattern
    }

    do {
      let key = RegexCacheKey(pattern: pattern, caseSensitive: rule.caseSensitive)
      let regex = try regexCache.withLock { cache in
        try cache.regex(for: key)
      }
      let range = NSRange(text.startIndex..<text.endIndex, in: text)
      let matches = regex.matches(in: text, options: [], range: range)
      guard !matches.isEmpty else {
        return .success((text, 0))
      }

      let mutable = NSMutableString(string: text)
      for match in matches.reversed() {
        mutable.replaceCharacters(in: match.range, with: rule.replacement)
      }
      return .success((String(mutable), matches.count))
    } catch {
      return .failure(
        VocabularyApplicationIssue(
          ruleID: rule.id,
          kind: .invalidRegex,
          message: error.localizedDescription
        )
      )
    }
  }
}
