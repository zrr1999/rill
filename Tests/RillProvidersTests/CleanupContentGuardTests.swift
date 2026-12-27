import Foundation
import Testing
@testable import RillProviders

struct CleanupContentGuardTests {
  @Test func longFormDistinguishesSpokenTransitionsFromCountsAndUnits() {
    let source = "关于导入这一块的话，先导入一个文件，保留一份副本。还有一个问题就是，延迟不能超过一秒。"
    let edited = "先导入一个文件，保留一份副本。延迟不能超过一秒。"
    #expect(CleanupContentGuard.accepts(transcript: source, proposed: edited, longForm: true))
    #expect(!CleanupContentGuard.accepts(transcript: source, proposed: edited))
    for unit in ["个", "份", "秒"] {
      let changed = edited.replacingOccurrences(of: "一" + unit, with: "两" + unit)
      #expect(!CleanupContentGuard.accepts(transcript: source, proposed: changed, longForm: true))
    }
    for amount in ["预算一块", "一块钱", "总计一个", "第一个"] {
      #expect(!CleanupContentGuard.accepts(transcript: "先核对" + amount, proposed: "先核对。", longForm: true))
    }
  }

  @Test(arguments: [false, true])
  func amountsAreQuantitiesEvenWhenTheyLookLikeIdentifiers(longForm: Bool) {
    for amount in ["$1", "$500", "$1,200.50", "−$30", "€42", "￥12", "¥800", "US$500", "HK$200", "USD500"] {
      let quote = "报价 " + amount
      #expect(!CleanupContentGuard.accepts(transcript: "报价待定", proposed: quote, longForm: longForm))
      #expect(!CleanupContentGuard.accepts(transcript: quote, proposed: "报价待定", longForm: longForm))
    }
    #expect(CleanupContentGuard.accepts(transcript: "报价 $500", proposed: "报价 $ 500。", longForm: longForm))
    #expect(!CleanupContentGuard.accepts(transcript: "报价 $500", proposed: "报价 $501。", longForm: longForm))
    for (before, after) in [("US$500", "HK$500"), ("USD 500", "EUR 500"), ("500 USD", "500 CNY"), ("500 港元", "500 美元")] {
      #expect(!CleanupContentGuard.accepts(transcript: before, proposed: after, longForm: longForm))
    }
    #expect(!CleanupContentGuard.accepts(transcript: "保留 `$0`", proposed: "保留 `$1`", longForm: longForm))
  }

  @Test(arguments: [false, true])
  func degreeModifiersDoNotTurnIntoTimes(longForm: Bool) {
    for (text, edit) in [("今天晚一点到", "今天晚些到。"), ("再说一点这个问题", "再说说这个问题。"), ("声音小一点", "声音小些。"), ("做得好一点", "做得更好。")] {
      #expect(CleanupContentGuard.accepts(transcript: text, proposed: edit, longForm: longForm))
    }
    for time in ["一点", "下午一点", "昨晚一点", "最晚一点", "明早一点", "一点钟", "再说一点钟", "最晚一点整", "一点半", "一点十五分", "一点五秒"] {
      let changed = time.replacingOccurrences(of: "一", with: "两")
      #expect(!CleanupContentGuard.accepts(transcript: time, proposed: changed, longForm: longForm))
      #expect(!CleanupContentGuard.accepts(transcript: time, proposed: "", longForm: longForm))
    }
  }

  @Test func longFormRejectsChangedLiterals() {
    let source = "先不要发布。预算500元，调用getUser，参考 https://example.org/a"
    for (literal, change) in [("500", "5000"), ("getUser", "getUsers"), ("/a", "/b")] {
      let changed = source.replacingOccurrences(of: literal, with: change)
      #expect(!CleanupContentGuard.accepts(transcript: source, proposed: changed, longForm: true))
    }
  }

  @Test(arguments: ["ms", "MiB", "%", "元"])
  func formattingPreservesEachQuantityAndChangingEitherValueIsRejected(unit: String) {
    for value in 0..<32 {
      let first = "\(value)\(unit)"
      let second = "\(value + 1)\(unit)"
      let transcript = "记录 \(first)，然后记录 \(second)"
      #expect(CleanupContentGuard.accepts(transcript: transcript, proposed: transcript + "。"))
      for changed in ["记录 \(second)，然后记录 \(first)", "记录 \(first)，然后记录 \(first)"] {
        #expect(!CleanupContentGuard.accepts(transcript: transcript, proposed: changed))
      }
    }
  }

  @Test(arguments: [
    ("预算五百", "预算两千。"),
    ("等半小时", "等半天。"),
    ("下午三点半开会", "下午三点开会。"),
    ("下午三点十分开会", "下午三点十五分开会。"),
    ("下午三点十分开会", "下午三点开会。"),
    ("预算五", "预算九。"),
    ("预算千万", "预算两千万。"),
    ("耗时十分", "耗时五分。"),
    ("人民币十分", "人民币。"),
    ("排第十", "排第九。"),
    ("十", "九"),
    ("选一", "选二。"),
    ("下周三开会", "下周五开会。"),
    ("星期三开会", "星期五开会。"),
    ("礼拜三开会", "礼拜五开会。"),
    ("第三章", "第五章。"),
    ("五月三号", "五月五号。"),
    ("三楼", "五楼。"),
    ("两倍", "三倍。"),
    ("买三本书", "买五本书。"),
    ("共三页", "共五页。"),
    ("预算500元", "预算500美元。"),
    ("预算$500", "预算€500。"),
    ("预算人民币500", "预算美元500。"),
    ("延迟-5ms", "延迟5ms。"),
    ("比例5%", "比例5。"),
    ("预算五百", "预算501。"),
    ("版本v1.2.3", "版本v1.2.4。"),
    ("版本v2", "版本v3。"),
    ("买5,卖6", "买6,卖5。"),
    ("访问 https://example.org/a?x=1", "访问 https://example.org/a?y=1。"),
    ("访问 https://example.org/a", "访问 https://example.com/a。"),
    ("访问网页", "访问 https://example.org/a。"),
    ("保留user_id", "保留userID。"),
    ("调用getUser", "调用getUserBackup。"),
    ("调用getUser", "调用my_getUser。"),
    ("调用getUser(id:)", "调用getUser(name:)。"),
    ("调用getUser()", "调用getUser。"),
    ("调用api.getUser(id:)", "调用api.getUser(name:)。"),
    ("保留HTTPClient", "保留HttpClient。"),
    ("保留`user_id`", "保留`userID`。"),
    ("使用sha256", "使用sha512。"),
    ("运行--dry-run", "运行--force。"),
    ("运行--dry-run", "运行--dry-run-now。"),
    ("访问 https://example.com/v1", "访问 https://example.com/v1/"),
    ("访问 https://example.com/v1/；继续", "访问 https://example.com/v1；继续"),
    ("请求 /v1", "请求 /v1/"),
    ("请求 /v1/users", "请求 /v1/admins"),
    ("运行 ./client", "运行 ./server"),
    ("运行 ~/client", "运行 /client"),
    ("打开 ../README", "打开 ../LICENSE"),
    ("打开 /3/files", "打开 /3/archive"),
    ("读取 $HOME", "读取 $USER"),
    ("读取 ${HOME}", "读取 ${USER}"),
    ("运行 --mode=debug，请确认", "运行 --mode=release，确认。"),
    ("占三分之二", "占三分之一。"),
    ("占三分之二", "占四分之二。"),
    ("用 1/2 升", "用 1、2 升"),
    ("用 ½ 升", "用 ⅓ 升"),
    ("时间 15:30", "时间 15，30"),
    ("尺寸 4×6", "尺寸 4÷6"),
    ("差额 >= -$5", "差额 >= $5"),
    ("预算 5 万元", "预算 5 亿元。"),
    ("位置 50°N", "位置 50°S"),
    ("检查 requestID", "检查 requestId"),
    ("检查 requestID", "检查 requestID.value"),
    ("调用 fooBar 后调用 fooBar", "调用 fooBar"),
    ("最多五百元", "最多 500 美元"),
    ("预算五百元", "预算 5000 元"),
    ("预算为1. 版本待定", "预算为2. 版本待定"),
    ("1.2.3版本", "1.2.4版本"),
    ("1. 预算500。\n2. 延迟5ms。", "3. 预算2000。\n4. 延迟5ms。"),
    ("```\n1. 500\n```", "```\n1. 2000\n```"),
  ])
  func rejectsLiteralChanges(_ pair: (String, String)) {
    #expect(!CleanupContentGuard.accepts(transcript: pair.0, proposed: pair.1))
  }

  @Test(arguments: [
    ("预算五百元", "预算 500 元。"),
    ("预算500元", "预算五百元。"),
    ("预算十分有限，先不要发", "预算很有限，先不要发。"),
    ("暂时不改接囗", "暂时不改接口。"),
    ("Do not delete it", "Never delete it."),
    ("不要删原件。先接借口。", "不要删原件，先接接口。"),
    ("温度−5℃", "温度−5 ℃。"),
    ("延迟5 ms", "延迟5ms。"),
    ("内存2 MiB", "内存2MiB。"),
    ("预算500元", "预算500 元。"),
    ("预算1,000元", "预算1,000元。"),
    ("买5,卖6", "买5，卖6。"),
    ("访问 https://example.org/a?x=1", "访问 https://example.org/a?x=1。"),
    ("https://example.org/a", "1. https://example.org/a"),
    ("`user_id`", "1. `user_id`"),
    ("打开 https://example.org/not-ready 接借口", "打开 https://example.org/not-ready 接接口。"),
    ("运行--no-cache 接借口", "运行--no-cache 接接口。"),
    ("运行 --mode=debug，请确认", "运行 --mode=debug，确认。"),
    ("run --mode=debug", "Run --mode=debug."),
    ("调用 /v1/users，先别删", "调用 /v1/users，暂时保留。"),
    ("运行 ./client，那个先别改", "运行 ./client，暂时保留。"),
    ("用 1/2 升", "用 1 / 2 升。"),
    ("比例 4:3", "比例 4 : 3。"),
    ("差额>=-$5", "差额 >= - $ 5。"),
    ("预算5万元", "预算 5 万元。"),
    ("数量5万", "数量 5 万。"),
    ("核对 https://example.com/v1/！请确认", "核对 https://example.com/v1/，请确认。"),
    ("有一点问题", "有些问题。"),
    ("有一点点难", "有点难。"),
    ("调用getUser", "调用 getUser。"),
    ("调用getUser(id:)", "调用 getUser(id:)。"),
    ("保留`user_id`", "保留`user_id`。"),
    ("这里调用 get user by eye dee", "这里调用 getUserByID。"),
    ("调用 freeze transcript 这个方法", "调用 freeze(transcript:) 这个方法。"),
    ("使用 sha two five six", "使用sha256。"),
    ("把记录交给 Record Store", "把记录交给RecordStore。"),
    ("这个变量叫 user ID，不是 user name", "这个变量叫userID，不是userName。"),
    ("do not delete it", "Do not delete it."),
    ("先接接口 文档暂时不改", "先接接口。文档暂时不改。"),
    ("先接接口 文档暂时不改", "1. 先接接口。\n2. 文档暂时不改。"),
    ("1. 预算500。\n2. 延迟5ms。", "3. 预算500。\n4. 延迟5ms。"),
    ("1) 不改文档\n2) 预算500", "1. 不改文档。\n2. 预算500。"),
    ("不要删原件。先接借口。", "不要删原件。先接接口。"),
    ("总结一下这些内容", "总结一下这些内容。"),
    ("河水是真实的", "河水是真实的。"),
    ("这个特别好我们我们先测试", "这个特别好，我们先测试。"),
    ("非常好我们我们先测试", "非常好，我们先测试。"),
    ("类别区别我们我们先测试", "类别区别，我们先测试。"),
    ("我们一起一起去", "我们一起去。"),
    ("查看一下查看一下", "查看一下。"),
    ("等一下等一下", "等一下。"),
    ("选一下选一下", "选一下。"),
    ("统一统一格式", "统一格式。"),
    ("一经确认就开始", "已经确认就开始。"),
    ("千万千万记得保存", "千万记得保存。"),
    ("万一万一失败就停", "万一失败就停。"),
    ("这个十分十分好", "这个十分好。"),
    ("大家三三两两三三两两地来", "大家三三两两地来。"),
    ("三三两两三三两两", "三三两两。"),
  ])
  func permitsFormattingAndSpokenIdentifierCorrections(_ pair: (String, String)) {
    #expect(CleanupContentGuard.accepts(transcript: pair.0, proposed: pair.1))
  }
}
