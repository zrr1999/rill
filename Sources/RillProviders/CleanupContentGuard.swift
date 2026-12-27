import Foundation

/// Only explicit values are checked locally. A rewrite can fix a name or
/// remove a repeated phrase anywhere, including inside a negative sentence.
enum CleanupContentGuard {
  static func accepts(transcript: String, proposed: String, longForm: Bool = false) -> Bool {
    let source = Snapshot(transcript, longForm: longForm)
    let result = Snapshot(proposed, longForm: longForm)
    guard source.quantities == result.quantities, source.urls == result.urls else { return false }

    // Spoken names may become identifiers. Existing code must survive as
    // complete tokens in order, never as a prefix of a different flag or call.
    var remaining = result.code[...]
    for literal in source.code {
      guard let index = remaining.firstIndex(of: literal) else { return false }
      remaining = remaining.suffix(from: index + 1)
    }
    return true
  }

  private struct Snapshot {
    let quantities: [String]
    let urls: [String]
    let code: [String]

    init(_ text: String, longForm: Bool) {
      let range = NSRange(text.startIndex..<text.endIndex, in: text)
      // NSDataDetector drops a final slash before some Chinese punctuation.
      // Replace each separator with one space, keeping the original UTF-16 ranges.
      let linkText = linkSeparators.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
      let links = linkDetector.matches(in: linkText, range: range).filter {
        ["http", "https"].contains($0.url?.scheme?.lowercased() ?? "")
      }
      urls = links.map { (text as NSString).substring(with: $0.range) }
      let quoted = quotedCode.matches(in: text, range: range)
      let identifierText = masking(text, ranges: (links + quoted).map(\.range))
      var amounts = numericMatches(in: identifierText, range: range)[...]
      let identifiers = codeIdentifiers.matches(in: identifierText, range: range).filter { match in
        // A price like $500 and a unit like MiB in 2 MiB also look like identifiers.
        // Keep the entire quantity together so additions and currency changes are checked.
        while let first = amounts.first, NSMaxRange(first.range) <= match.range.location {
          amounts.removeFirst()
        }
        guard let amount = amounts.first else { return true }
        return NSIntersectionRange(amount.range, match.range) != match.range
      }
      let codeRanges = (quoted + identifiers).map(\.range).sorted { $0.location < $1.location }
      code = codeRanges.map { (text as NSString).substring(with: $0) }

      let markers = listMarkers.matches(in: text, range: range).map(\.range).filter { marker in
        !quoted.contains { NSIntersectionRange(marker, $0.range).length > 0 }
      }
      let numberText = masking(text, ranges: links.map(\.range) + codeRanges + markers)
      quantities = numericMatches(in: numberText, range: range, longForm: longForm).map {
        quantity($0, in: numberText as NSString)
      }
    }
  }

  // Only canonical spellings that round-trip can be reformatted as digits.
  // Keep signs, currency, units, decimal precision and ambiguous readings intact.
  private static let spelledNumbers: NumberFormatter = {
    let formatter = NumberFormatter()
    formatter.locale = Locale(identifier: "zh_Hans_CN")
    formatter.numberStyle = .spellOut
    return formatter
  }()

  private static func quantity(_ match: NSTextCheckingResult, in text: NSString) -> String {
    let chinese = match.range(withName: "chinese")
    var literal = text.substring(with: match.range)
    if chinese.location != NSNotFound {
      let spelling = text.substring(with: chinese)
      if let value = spelledNumbers.number(from: spelling), spelledNumbers.string(from: value) == spelling {
        literal = literal.replacingOccurrences(of: spelling, with: value.stringValue)
      }
    }
    return literal.filter { !$0.isWhitespace }
  }

  private static func masking(_ text: String, ranges: [NSRange]) -> String {
    let result = NSMutableString(string: text)
    for range in ranges.sorted(by: { $0.location > $1.location }) {
      result.replaceCharacters(in: range, with: String(repeating: " ", count: range.length))
    }
    return String(result)
  }

  private static func numericMatches(in text: String, range: NSRange, longForm: Bool = false) -> [NSTextCheckingResult] {
    numbers.matches(in: text, range: range).filter { match in
      let chinese = match.range(withName: "chinese")
      guard chinese.location != NSNotFound else { return true }
      guard let swiftRange = Range(chinese, in: text) else { return false }
      let value = (text as NSString).substring(with: chinese)
      let prefix = (text as NSString).substring(with: NSRange(location: match.range.location, length: chinese.location - match.range.location))
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let suffix = (text as NSString).substring(with: NSRange(location: NSMaxRange(chinese), length: NSMaxRange(match.range) - NSMaxRange(chinese)))
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let context = String(text[..<swiftRange.lowerBound].suffix(24))
      let contextRange = NSRange(context.startIndex..<context.endIndex, in: context)
      let valueRange = NSRange(value.startIndex..<value.endIndex, in: value)
      let isMultiPlaceNumber = multiDigitChinese.firstMatch(in: value, range: valueRange) != nil
      let leftIsBoundary = swiftRange.lowerBound == text.startIndex || isNumberBoundary(text[text.index(before: swiftRange.lowerBound)])
      let rightIsBoundary = swiftRange.upperBound == text.endIndex || isNumberBoundary(text[swiftRange.upperBound])
      let hasCue =
        ordinalOrWeekdayCue.firstMatch(in: context, range: contextRange) != nil
        || ((rightIsBoundary || isMultiPlaceNumber) && quantityCue.firstMatch(in: context, range: contextRange) != nil)
      // A degree modifier (晚一点到) need not be retained as a clock time (昨晚一点).
      if value == "一", suffix == "点", prefix.isEmpty, !hasCue,
        degreeCue.firstMatch(in: context, range: contextRange) != nil,
        !text[swiftRange.upperBound...].hasPrefix("点钟"),
        !text[swiftRange.upperBound...].hasPrefix("点整")
      {
        return false
      }
      // An indefinite article in a transition (还有一个问题, 关于这一块)
      // need not survive an edit. Keep explicit quantities, money and measures.
      if longForm, value == "一", prefix.isEmpty, !hasCue,
        ["个", "块", "件", "项", "条", "句"].contains(suffix),
        quantityCue.firstMatch(in: context, range: contextRange) == nil,
        !text[swiftRange.upperBound...].hasPrefix("块钱")
      {
        return false
      }
      // These common adverbs need explicit quantity evidence, even though they contain numeral characters.
      if value == "万一" || value == "千万" {
        return !prefix.isEmpty || !suffix.isEmpty || hasCue
      }
      if value == "十", suffix == "分" {
        return !prefix.isEmpty || durationCue.firstMatch(in: context, range: contextRange) != nil
      }
      if !prefix.isEmpty || !suffix.isEmpty || hasCue || value.contains("点")
        || value.contains("分之")
      {
        return true
      }
      return isMultiPlaceNumber || (value.count == 1 && leftIsBoundary && rightIsBoundary)
    }
  }

  private static func isNumberBoundary(_ character: Character) -> Bool {
    character.isWhitespace || character.unicodeScalars.allSatisfy { CharacterSet.punctuationCharacters.contains($0) }
  }

  // These fixed patterns are programmer-owned; invalid syntax is a programming error.
  private static let prosePunctuation = "，；。！？、：“”‘’（）【】"
  private static let linkSeparators = try! NSRegularExpression(pattern: "[\(prosePunctuation)]")
  private static let linkDetector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
  private static let quotedCode = try! NSRegularExpression(pattern: #"```[\s\S]*?```|~~~[\s\S]*?~~~|`[^`\r\n]+`"#)
  private static let listMarkers = try! NSRegularExpression(pattern: #"(?m)^ {0,3}[0-9]{1,9}[.)][\t ]+(?=\S)"#)
  // A comma or sentence terminator after a path or flag belongs to the prose.
  private static let commandValue = #"[^\s,;\#(prosePunctuation)]+(?<!\.)"#
  private static let codeIdentifiers = try! NSRegularExpression(
    pattern: #"""
      (?<![A-Za-z0-9_$])(?:
        --[A-Za-z][A-Za-z0-9_-]*(?:=\#(commandValue))?
        | (?<![./]) (?: \.{1,2}/ | ~/ | /(?=[A-Za-z_~.]|[0-9]+/[A-Za-z_]) ) \#(commandValue)
        | \$\{[A-Za-z_][A-Za-z0-9_]*\}
        | [A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*\([^()\r\n]*\)
        | [A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)+
        | \$[A-Za-z_][A-Za-z0-9_]*
        | [A-Za-z_$][A-Za-z0-9_$]*_[A-Za-z0-9_$]+
        | [a-z][A-Za-z0-9_$]*[A-Z][A-Za-z0-9_$]*
        | [A-Z][a-z0-9_$]+[A-Z][A-Za-z0-9_$]*
        | [A-Z]{2,}[a-z][A-Za-z0-9_$]*
        | [A-Za-z_$][A-Za-z0-9_$]*[0-9][A-Za-z0-9_$]*
        | [A-Za-z_$][A-Za-z0-9_$]*(?=\()
      )(?![A-Za-z0-9_$])
      """#,
    options: .allowCommentsAndWhitespace)
  private static let currencyNames = "人民币|美元|欧元|英镑|日元|港元|港币"
  private static let currencyCodes = "CNY|RMB|USD|EUR|GBP|JPY|HKD"
  private static let asciiUnitPattern = "ns|µs|μs|ms|kg|km|cm|mm|KiB|MiB|GiB|MB|GB|KB|Hz|s|g|m|L"
  private static let chineseDigits = "零〇一二两三四五六七八九十百千万亿壹贰叁肆伍陆柒捌玖拾佰仟萬億"
  // Only consume leading spaces after an explicit prefix. Masked URLs and
  // code become long runs of spaces that must not start a number match.
  // Keep the separators in fractions, times and dimensions. Splitting 1/2
  // into two independent values would also accept a list of 1 and 2.
  private static let numbers = try! NSRegularExpression(
    pattern: #"""
      (?:(?:<=|>=|[<>=≤≥≈~～])\s*)?
      (?:[+\-−±]\s*)?
      (?:(?:\#(currencyNames)|\#(currencyCodes)|(?:[A-Z]{1,2})?\$|[€£¥￥])\s*)?
      (?:(?:正负|[+\-−±负正])\s*)?
      (?:
        [0-9０-９]+(?:,[0-9０-９]{3})*
          (?:(?:[.．]|\h*[/／⁄:：×÷]\h*)[0-9０-９]+)*
          (?:[eE][+\-]?[0-9]+)?(?:\h*[十百千万亿])?
        | [¼½¾⅐-⅞↉]
        | (?<chinese>
            [\#(chineseDigits)]+点(?:半|[零〇一二两三四五六七八九十壹贰叁肆伍陆柒捌玖拾]+分?)
            | (?:[\#(chineseDigits)]+分之)?[\#(chineseDigits)半]+(?:点[零〇一二两三四五六七八九半]+)?
          )
      )
      (?:
        [A-Za-zµμ]+
        | \s+(?:\#(asciiUnitPattern)|\#(currencyCodes))(?![A-Za-z_])
        | \s*(?:[%％‰℃]|°[CFNSEW]|\#(currencyNames)|万元|亿元|元|毫秒|分钟|小时|秒|分|点|个月|月|年|日|天|公里|厘米|毫米|米|千克|公斤|克|毫升|升|个|次|人|件|号|楼|层|章|节|页|倍|折|位|名|岁|周|封|句|张|份|台|辆|条|本|只|套|支|块|款|项|组|包|杯|瓶|度|成)
      )?
      """#,
    options: .allowCommentsAndWhitespace)
  private static let quantityCue = try! NSRegularExpression(pattern: #"(?:预算|金额|数量|总计|单价|价格|延迟|耗时|时长|等待|等|共|约|第|数值|选)(?:为|是|约)?\s*$"#)
  private static let degreeCue = try! NSRegularExpression(
    pattern: #"(?:[有好快慢多少大小轻重高低长短远近]|(?<![今昨明前后当那每最])[早晚]|再说|补充|清楚|简单)\s*$"#)
  private static let durationCue = try! NSRegularExpression(pattern: #"(?:耗时|时长|等待|等)(?:为|是|约)?\s*$"#)
  private static let ordinalOrWeekdayCue = try! NSRegularExpression(pattern: #"(?:第|周|星期|礼拜)\s*$"#)
  private static let multiDigitChinese = try! NSRegularExpression(
    pattern: #"^(?:[一二两三四五六七八九壹贰叁肆伍陆柒捌玖][十百千万亿拾佰仟萬億][零〇一二两三四五六七八九十百千万亿壹贰叁肆伍陆柒捌玖拾佰仟萬億]*|[十拾][一二两三四五六七八九壹贰叁肆伍陆柒捌玖])$"#)
}
