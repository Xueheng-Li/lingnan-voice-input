import Foundation
import Testing
@testable import Voice2Text

// MARK: - Corpus (shared by the rule tests, idempotence and prefix-stability sweeps)

private enum DisfluencyCorpus {
    static let userSampleRaw = "呃呃，这个信息可能跟你的一些设设计和思考有关，就是这一个，呃，我的当前这个开源项目的文档目录是我个人维护的，但是那个演示站点和这个代码仓库是我跟几位协作者共享，还有一位维护者也会，我们三个人共同来通过它维护我们在云服务器上的网站。"
    static let userSampleExpected = "这个信息可能跟你的一些设计和思考有关，就是这一个，我的当前这个开源项目的文档目录是我个人维护的，但是那个演示站点和这个代码仓库是我跟几位协作者共享，还有一位维护者也会，我们三个人共同来通过它维护我们在云服务器上的网站。"

    /// Fillers + seam punctuation.
    static let fillers: [(String, String)] = [
        ("呃呃，这个", "这个"),
        ("呃，这个", "这个"),
        ("嗯。好的", "好的"),
        ("我觉得，呃，可以", "我觉得，可以"),
        ("我觉得呃，可以", "我觉得，可以"),
        ("我觉得，呃可以", "我觉得，可以"),
        ("我呃觉得", "我觉得"),
        ("我觉得，呃。", "我觉得。"),
        ("好的。呃，下一个", "好的。下一个"),
        ("对吗？呃，还有", "对吗？还有"),
        ("我觉得，呃", "我觉得，"),
        ("他说：呃，我不去", "他说：我不去"),
        ("A，呃，嗯，B", "A，B"),
        ("有关，呃，我的", "有关，我的"),
        ("I think, uh 呃, yes", "I think, uh, yes"),
        ("AI 呃 agent", "AI agent"),
        ("we 呃 need", "we need"),
        ("用 AI 呃 来做", "用 AI 来做"),
        ("嗯，好的", "好的"),
        ("好的，嗯，行", "好的，行"),
        ("好的，呃。", "好的。"),
        ("嗯嗯", ""),
        ("嗯。", ""),
        ("呃", ""),
        ("呃呃呃", ""),
        ("，呃，", ""),
        ("呃，嗯，", ""),
        ("呃，嗯。", ""),
        ("嗯嗯。", ""),
        ("呃，。", ""),
        // After an opening quote / bracket the seam is dropped like at the start of the text.
        ("他说：“呃，我不去”", "他说：“我不去”"),
        ("（呃，这个）", "（这个）"),
        ("「呃，那个」", "「那个」"),
        // Original ellipses / compound terminal marks / line breaks survive; only filler-induced marks go.
        ("我想……呃……好吧", "我想……好吧"),
        ("好的……呃，然后", "好的……然后"),
        ("真的？！呃，那", "真的？！那"),
        ("……呃然后", "……然后"),
        ("第一段。\n呃，第二段", "第一段。\n第二段"),
        ("第一行呃\n第二行", "第一行\n第二行"),
        ("Hello呃\nWorld", "Hello\nWorld"),
        ("我觉得——呃——可以", "我觉得——可以"),
    ]

    /// 额: removed only when standalone.
    static let standaloneE: [(String, String)] = [
        ("额，这个方案", "这个方案"),
        ("那个，额，我觉得", "那个，我觉得"),
        ("额额，我觉得", "我觉得"),
        ("就这样吧。额。", "就这样吧。"),
        ("好的，额，", "好的，"),
        ("余额不足", "余额不足"),
        ("额度用完了", "额度用完了"),
        ("额外的工作", "额外的工作"),
        ("金额，名额，份额", "金额，名额，份额"),
        ("额头很痛", "额头很痛"),
        ("前额", "前额"),
        ("那个额，我觉得", "那个额，我觉得"),   // known miss: left neighbour is Han
    ]

    /// Meaningful modal particles / real words stay.
    static let keptParticles: [String] = [
        "啊，原来如此", "好啊", "是啊，对啊", "走吧", "是吧", "你呢？", "好嘛", "对嘛",
        "哦，知道了", "哦，我懂了", "他呃逆了",
    ]

    /// Stutter merges (positive cases).
    static let merges: [(String, String)] = [
        ("一些设设计", "一些设计"),
        ("设设计", "设计"),
        ("设设设计", "设计"),
        ("我我我觉得", "我觉得"),
        ("我我觉得", "我觉得"),
        ("我我我们", "我们"),
        ("那个我我觉得", "那个我觉得"),
        ("就是这这个", "就是这个"),
        ("这个是是这样", "这个是这样"),
        ("我们的的方案", "我们的方案"),
        ("我呃我觉得", "我觉得"),
        ("AI 设设计", "AI 设计"),          // a space before the run is a boundary
        ("中国国国家", "中国国家"),
        // Ruling 1 (no right-hand look-ahead): a trailing run after a boundary folds immediately.
        ("我我，", "我，"),
        ("一些设设", "一些设"),
    ]

    /// Must NOT be merged (whitelist AA / AABB / ABAB / ABB / cross-word / non-Han).
    static let noMerge: [String] = [
        // whitelist AA
        "谢谢你", "看看书", "常常", "妈妈说", "爸爸", "哥哥", "姐姐", "弟弟", "妹妹", "爷爷", "奶奶",
        "宝宝", "试试看", "慢慢来", "刚刚好", "天天", "人人", "渐渐", "稍稍", "偏偏", "仅仅", "往往",
        "明明", "默默", "哈哈", "哈哈哈哈", "呵呵", "星星", "想想", "说说", "听听", "走走", "等等",
        "好好学习", "多多", "大大", "小小", "早早", "悄悄", "轻轻", "静静", "万万", "处处", "时时",
        "事事", "个个", "样样", "年年", "家家", "头头是道", "统统", "纷纷", "匆匆", "深深", "满满",
        "久久", "略略", "微微", "隐隐", "丝丝", "点点", "滴滴", "对对对", "一一对应", "谢谢谢",
        // AABB
        "清清楚楚", "的的确确", "高高兴兴", "明明白白", "实实在在", "干干净净", "三三两两", "是是非非",
        "家家户户",
        // ABAB
        "研究研究", "讨论讨论", "我们我们",
        // ABB
        "绿油油", "亮晶晶", "热乎乎", "慢吞吞", "冷冰冰", "静悄悄",
        // cross-word boundary
        "今天天气", "中国国家", "学生生活", "大学学生", "学习习惯", "时间间隔", "先生生日", "大家家里",
        "这个个人", "现在在家", "还有有些人", "其他他们", "但是是否可行", "就是是非问题",
        // letters / digits glued to Han form one word (3班 / B站 / A股): not a boundary
        "3班班主任", "2班班长", "第3组组长", "5楼楼梯", "3楼楼道", "B站站长", "A股股价大跌", "U盘盘符",
        "AI设设计",   // known miss (漏删) accepted for the rule above
        // left-boundary character + run character is a common word (了解 / 的确 / 是非 / 着重)
        "了解解决问题", "先了解解决问题的方法", "的确确实是这样", "是非非常重要", "着重重点关注",
        // non-Han
        "samplehub", "aa", "1100", "https://a.com/ss", "https://a.com/aa", "bookkeeper", "👍👍",
        "ㅋㅋ", "ささ", "`x == y`",
    ]

    /// Trigger-free text returns byte-for-byte.
    static let identity: [String] = [
        "", "   ", "，你好", "。", "……", "，", "Hello world. This is fine!", "😀🎉", ".env 文件",
        "# 标题", "- 列表", "“引语”", "……然后", "，然后", "3.14 和 1100",
    ]

    static var allInputs: [String] {
        [userSampleRaw]
            + fillers.map(\.0) + standaloneE.map(\.0) + keptParticles
            + merges.map(\.0) + noMerge + identity
    }
}

private func clean(_ text: String, _ terms: [String] = []) -> String {
    DisfluencyFilter.clean(text, protectedTerms: terms)
}

private func characterPrefixes(_ text: String) -> [String] {
    let chars = Array(text)
    return (0...chars.count).map { String(chars[..<$0]) }
}

/// Backspaces the hybrid provisional controller would issue for each step of a growing hypothesis.
private func backspaceSteps(_ hypotheses: [String], terms: [String] = []) -> [Int] {
    var steps: [Int] = []
    var previous = ""
    for hypothesis in hypotheses {
        let next = clean(hypothesis, terms)
        steps.append(ProvisionalTextController.computePrefixEdit(old: previous, new: next).backspaces)
        previous = next
    }
    return steps
}

// MARK: - User sample

@Suite("Disfluency: user sample")
struct DisfluencyUserSampleTests {

    @Test("The user's real ASR sample cleans to the expected text, character for character")
    func userSampleExact() {
        #expect(clean(DisfluencyCorpus.userSampleRaw) == DisfluencyCorpus.userSampleExpected)
    }

    @Test("User sample is idempotent")
    func userSampleIdempotent() {
        let once = clean(DisfluencyCorpus.userSampleRaw)
        #expect(clean(once) == once)
    }

    @Test("User sample grown character by character never backspaces (hybrid Layer A)")
    func userSamplePrefixStable() {
        let steps = backspaceSteps(characterPrefixes(DisfluencyCorpus.userSampleRaw))
        #expect(steps.allSatisfy { $0 == 0 }, "max backspaces \(steps.max() ?? 0)")
    }
}

// MARK: - Fillers

@Suite("Disfluency: fillers")
struct DisfluencyFillerTests {

    @Test("呃 / 嗯 removal with seam punctuation repair")
    func fillers() {
        for (input, expected) in DisfluencyCorpus.fillers {
            #expect(clean(input) == expected, "input: \(input)")
        }
    }

    @Test("额 is removed only when standalone; 金额/额度/名额 stay")
    func standaloneE() {
        for (input, expected) in DisfluencyCorpus.standaloneE {
            #expect(clean(input) == expected, "input: \(input)")
        }
    }

    @Test("啊/吧/呢/嘛/哦 and 呃逆 stay unchanged")
    func keptParticles() {
        for input in DisfluencyCorpus.keptParticles {
            #expect(clean(input) == input, "input: \(input)")
        }
    }
}

// MARK: - Stutter merge

@Suite("Disfluency: stutter merge")
struct DisfluencyStutterTests {

    @Test("Stutter repeats after a word boundary merge")
    func merges() {
        for (input, expected) in DisfluencyCorpus.merges {
            #expect(clean(input) == expected, "input: \(input)")
        }
    }

    @Test("Reduplicated words, AABB, ABAB, ABB, cross-word repeats and non-Han text are never merged")
    func noMerge() {
        for input in DisfluencyCorpus.noMerge {
            #expect(clean(input) == input, "input: \(input)")
        }
    }
}

// MARK: - Invariants

@Suite("Disfluency: invariants")
struct DisfluencyInvariantTests {

    @Test("Trigger-free text is returned unchanged")
    func identity() {
        for input in DisfluencyCorpus.identity {
            #expect(DisfluencyFilter.containsTrigger(input) == false, "input: \(input)")
            #expect(clean(input) == input, "input: \(input)")
        }
    }

    @Test("Triggered text without a rewrite is returned unchanged")
    func triggerWithoutRewriteIsIdentity() {
        #expect(DisfluencyFilter.containsTrigger("余额不足"))
        #expect(clean("余额不足") == "余额不足")
        #expect(DisfluencyFilter.containsTrigger("谢谢你"))
        #expect(clean("谢谢你") == "谢谢你")
    }

    @Test("Idempotent over the whole corpus: clean(clean(x)) == clean(x)")
    func idempotent() {
        for input in DisfluencyCorpus.allInputs {
            let once = clean(input)
            #expect(clean(once) == once, "input: \(input)")
        }
    }

    @Test("Grapheme safety: emoji ZWJ sequences and combining marks survive intact")
    func graphemeSafety() {
        let family = "👨‍👩‍👧"
        #expect(clean("呃" + family + "你好") == family + "你好")
        #expect(clean("cafe\u{301}呃，好") == "cafe\u{301}，好")
        #expect(clean("好👍👍呃，行") == "好👍👍，行")
    }

    @Test("Protected terms are left untouched")
    func protectedTerms() {
        #expect(clean("璐璐说") == "璐说")                                 // known merge without protection
        #expect(clean("璐璐说", ["璐璐"]) == "璐璐说")
        #expect(clean("婷婷说") == "婷婷说")                               // whitelisted nickname char
        #expect(clean("额尔古纳，呃，很美", ["额尔古纳"]) == "额尔古纳，很美")
        #expect(clean("嗯哼乐队", ["嗯哼乐队"]) == "嗯哼乐队")
        #expect(clean("嗯哼乐队") == "哼乐队")
        #expect(clean("呃呃，这个", []) == clean("呃呃，这个"))
        #expect(clean("呃，这个", ["Claude Code"]) == "这个")               // trigger-free terms ignored
        // Protected span right next to a filler cluster / protected 额 at the left edge.
        #expect(clean("额尔古纳呃，很美") == "额尔古纳，很美")
        #expect(clean("，额尔古纳", ["额尔古纳"]) == "，额尔古纳")
        // A lone filler entry in the hotword library must not disable filtering.
        #expect(clean("嗯，好的", ["嗯"]) == "好的")
        #expect(DisfluencyFilter.ProtectedTerms(["嗯", "Claude Code"]).isEmpty)
        #expect(!DisfluencyFilter.ProtectedTerms(["璐璐"]).isEmpty)
        // Prepared terms and the [String] convenience agree.
        let prepared = DisfluencyFilter.ProtectedTerms(["璐璐", "额尔古纳"])
        #expect(DisfluencyFilter.clean("璐璐说，额尔古纳呃", protectedTerms: prepared) == clean("璐璐说，额尔古纳呃", ["璐璐", "额尔古纳"]))
    }

    /// Best-of-5 wall time for 5 calls (the minimum filters out scheduler noise).
    private func bestTime(_ text: String) -> Duration {
        let clock = ContinuousClock()
        var best = Duration.seconds(1_000)
        for _ in 0..<5 {
            let elapsed = clock.measure {
                for _ in 0..<5 { _ = clean(text) }
            }
            best = min(best, elapsed)
        }
        return best
    }

    private func repeated(_ fragment: String, toLength length: Int) -> String {
        var text = ""
        while text.count < length { text += fragment }
        return String(text.prefix(length))
    }

    /// Relative, not absolute: 8× the input should cost ≈8× (linear), never ≈64× (quadratic). Robust to
    /// slow CI / sanitizer / coverage builds, which scale both sizes alike.
    @Test("Performance: cost scales linearly (16k vs 2k characters), incl. a long 额 run")
    func performanceScalesLinearly() {
        let fragment = "呃，我们的的方案设设计很好谢谢，samplehub 1100。今天天气不错，"
        let mixedRatio = bestTime(repeated(fragment, toLength: 16_000)) / bestTime(repeated(fragment, toLength: 2_000))
        #expect(mixedRatio < 24, "mixed ratio \(mixedRatio)")
        let eRatio = bestTime(repeated("额", toLength: 16_000)) / bestTime(repeated("额", toLength: 2_000))
        #expect(eRatio < 24, "额 run ratio \(eRatio)")
    }
}

// MARK: - Hybrid prefix stability

@Suite("Disfluency: hybrid prefix stability")
struct DisfluencyPrefixStabilityTests {

    @Test("Tail stutter folds immediately so the next character is a pure append")
    func stutterTail() {
        #expect(backspaceSteps(["我们设", "我们设设", "我们设设计"]) == [0, 0, 0])
        #expect(backspaceSteps(["一些设", "一些设设", "一些设设计"]) == [0, 0, 0])
    }

    @Test("Filler seams only append")
    func fillerSeams() {
        #expect(backspaceSteps(["好的，呃", "好的，呃，", "好的，呃，我们"]) == [0, 0, 0])
        #expect(backspaceSteps(["呃", "呃呃，这个", "呃呃，这个信息"]) == [0, 0, 0])
        #expect(backspaceSteps(["我觉得，呃", "我觉得，呃，然后"]) == [0, 0])
    }

    @Test("A tail 额 is dropped first and restored as an append once it becomes 额度")
    func standaloneETail() {
        #expect(backspaceSteps(["，额", "，额度"]) == [0, 0])
        #expect(backspaceSteps(["额", "额头"]) == [0, 0])
    }

    @Test("Whitelisted runs grow append-only")
    func whitelistRun() {
        #expect(backspaceSteps(["谢", "谢谢", "谢谢谢"]) == [0, 0, 0])
        #expect(backspaceSteps(["清", "清清", "清清楚", "清清楚楚"]) == [0, 0, 0, 0])
    }

    @Test("Residual jitter is bounded: non-whitelisted AABB ≤ 2, 「好的，呃。」 ≤ 1")
    func residualJitter() {
        let aabb = backspaceSteps(characterPrefixes("的的确确"))
        #expect(aabb.max() ?? 0 <= 2, "steps \(aabb)")
        let aabb2 = backspaceSteps(characterPrefixes("是是非非"))
        #expect(aabb2.max() ?? 0 <= 2, "steps \(aabb2)")
        let seam = backspaceSteps(["好的，呃", "好的，呃。"])
        #expect(seam == [0, 1])
    }

    @Test("Opening-mark, ellipsis, compound-mark, dash and line-break seams grow append-only")
    func preservedSeamsAppendOnly() {
        for input in ["他说：“呃，我不去”", "（呃，这个）", "我想……呃……好吧", "好的……呃，然后", "真的？！呃，那",
                      "第一行呃\n第二行", "Hello呃\nWorld", "我觉得——呃——可以"] {
            let steps = backspaceSteps(characterPrefixes(input))
            #expect(steps.allSatisfy { $0 == 0 }, "input: \(input) steps \(steps)")
        }
        // A tail line break is held back until content follows; the terminal mark before it stays.
        #expect(backspaceSteps(characterPrefixes("第一段。\n呃，第二段")).max() ?? 0 <= 1)
    }

    @Test("Known trade-off: a double stutter 「设设计计划」 hits the AABB guard and stays, ≤1 backspace")
    func doubleStutterTradeOff() {
        #expect(clean("设设计计划") == "设设计计划")
        #expect(backspaceSteps(characterPrefixes("设设计计划")).max() ?? 0 <= 1)
    }

    @Test("Whitelist / non-Han corpus grows append-only character by character")
    func noMergeCorpusAppendOnly() {
        let appendOnly = DisfluencyCorpus.noMerge.filter { input in
            // AABB words with a non-whitelisted first character fold briefly (bounded above).
            !["的的确确", "是是非非", "但是是否可行", "就是是非问题"].contains(input)
        }
        for input in appendOnly {
            let steps = backspaceSteps(characterPrefixes(input))
            #expect(steps.allSatisfy { $0 == 0 }, "input: \(input) steps \(steps)")
        }
    }

    /// Not a universal bound (a seam can retract at most its own cluster length, e.g. 「是，，。。…」 + 「 额」),
    /// but it holds for every realistic corpus input, including the preserved-seam cases above.
    @Test("Property: every corpus input grown character by character backspaces at most 2 per step")
    func corpusBound() {
        for input in DisfluencyCorpus.allInputs {
            let steps = backspaceSteps(characterPrefixes(input))
            #expect((steps.max() ?? 0) <= 2, "input: \(input) steps \(steps)")
        }
    }
}

// MARK: - AppState pure seams

@Suite("Disfluency: AppState pure helpers")
struct DisfluencyAppStateHelperTests {

    @Test("OFF returns the input unchanged; ON cleans")
    func applyFilter() {
        let raw = "呃呃，一些设设计"
        #expect(AppState.applyDisfluencyFilter(raw, enabled: false, protectedTerms: []) == raw)
        #expect(AppState.applyDisfluencyFilter(raw, enabled: true, protectedTerms: []) == "一些设计")
    }

    @Test("Protected terms come from hotword entries that contain a trigger")
    func protectedTermsFromHotwords() {
        #expect(AppState.disfluencyProtectedTerms(from: "璐璐\nClaude Code\n额尔古纳") == ["璐璐", "额尔古纳"])
        #expect(AppState.disfluencyProtectedTerms(from: nil) == [])
        #expect(AppState.disfluencyProtectedTerms(from: "") == [])
        #expect(AppState.disfluencyProtectedTerms(from: "嗯\n璐璐\n额") == ["璐璐"])   // lone fillers skipped
    }

    @Test("Layer A decision separates ASR-empty (baseline ignore) from filtered-empty (heard speech)")
    func layerADecision() {
        #expect(AppState.hybridProvisionalDecision(raw: "", filterEnabled: true, protectedTerms: []) == .skipASREmpty)
        let hallucination = Array(repeating: "thank", count: 12).joined(separator: " ")
        #expect(AppState.hybridProvisionalDecision(raw: hallucination, filterEnabled: true, protectedTerms: []) == .skipASREmpty)
        #expect(AppState.hybridProvisionalDecision(raw: "呃，", filterEnabled: true, protectedTerms: []) == .skipFiltered)
        #expect(AppState.hybridProvisionalDecision(raw: "呃，这个", filterEnabled: true, protectedTerms: []) == .update("这个"))
        #expect(AppState.hybridProvisionalDecision(raw: "呃，", filterEnabled: false, protectedTerms: []) == .update("呃，"))
    }

    @Test("Layer B filler-only final: non-empty provisional gets commit feedback, empty stays silent")
    func layerBFilteredFeedback() {
        #expect(AppState.hybridFilteredAcceptFeedback(acceptedProvisional: "这个") == .committed)
        #expect(AppState.hybridFilteredAcceptFeedback(acceptedProvisional: "") == .silent)
    }

    @Test("Layer A preview: nil when empty / hallucination / everything filtered")
    func layerAPreview() {
        #expect(AppState.hybridProvisionalText(raw: "呃，", filterEnabled: true, protectedTerms: []) == nil)
        #expect(AppState.hybridProvisionalText(raw: "", filterEnabled: true, protectedTerms: []) == nil)
        #expect(AppState.hybridProvisionalText(raw: "呃，这个", filterEnabled: true, protectedTerms: []) == "这个")
        #expect(AppState.hybridProvisionalText(raw: "呃，这个", filterEnabled: false, protectedTerms: []) == "呃，这个")
        let hallucination = Array(repeating: "thank", count: 12).joined(separator: " ")
        #expect(AppState.hybridProvisionalText(raw: hallucination, filterEnabled: true, protectedTerms: []) == nil)
    }

    @Test("Layer B decision distinguishes ASR-empty, filtered-empty and commit")
    func layerBDecision() {
        #expect(AppState.hybridCommitDecision(raw: "", filterEnabled: true, protectedTerms: []) == .acceptProvisionalASREmpty)
        #expect(AppState.hybridCommitDecision(raw: "呃。", filterEnabled: true, protectedTerms: []) == .acceptProvisionalFiltered)
        #expect(AppState.hybridCommitDecision(raw: "呃。", filterEnabled: false, protectedTerms: []) == .commit("呃。"))
        #expect(
            AppState.hybridCommitDecision(raw: DisfluencyCorpus.userSampleRaw, filterEnabled: true, protectedTerms: [])
                == .commit(DisfluencyCorpus.userSampleExpected)
        )
    }

    @Test("Layer A and Layer B produce the same text for the same raw hypothesis")
    func layerAAndBAgree() {
        for raw in DisfluencyCorpus.allInputs where !raw.isEmpty {
            let preview = AppState.hybridProvisionalText(raw: raw, filterEnabled: true, protectedTerms: [])
            let decision = AppState.hybridCommitDecision(raw: raw, filterEnabled: true, protectedTerms: [])
            switch decision {
            case .commit(let text):
                #expect(preview == text, "raw: \(raw)")
            case .acceptProvisionalFiltered, .acceptProvisionalASREmpty:
                #expect(preview == nil, "raw: \(raw)")
            }
        }
    }

    @Test("Provisional f(r1) then commit f(r2) (r1 ⊂ r2) diffs with the expected backspaces")
    func provisionalThenCommitDiff() {
        let r1 = "呃，一些设设"
        let r2 = "呃，一些设设计。"
        let provisional = AppState.hybridProvisionalText(raw: r1, filterEnabled: true, protectedTerms: [])
        guard case .commit(let committed) = AppState.hybridCommitDecision(raw: r2, filterEnabled: true, protectedTerms: []) else {
            Issue.record("expected commit")
            return
        }
        #expect(provisional == "一些设")
        #expect(committed == "一些设计。")
        let edit = ProvisionalTextController.computePrefixEdit(old: provisional ?? "", new: committed)
        #expect(edit.backspaces == 0)
        #expect(edit.inserted == "计。")
    }
}

// MARK: - Ledger link-health refresh

@Suite("Disfluency: ledger link health")
@MainActor
struct DisfluencyLedgerTests {

    @Test("markEmpty(refreshesLinkHealth: true) counts empty and refreshes recentSuccessAt")
    func refreshesLinkHealth() {
        let ledger = TranscriptionLedger()
        let id = ledger.openSegment(route: .standard, now: 1)
        ledger.markSent(id, now: 1)
        ledger.markEmpty(id, refreshesLinkHealth: true, now: 42)
        #expect(ledger.snapshot.empty == 1)
        #expect(ledger.snapshot.success == 0)
        #expect(ledger.snapshot.recentSuccessAt == 42)
    }

    @Test("markEmpty default keeps recentSuccessAt untouched (baseline)")
    func defaultKeepsBaseline() {
        let ledger = TranscriptionLedger()
        let id = ledger.openSegment(route: .standard, now: 1)
        ledger.markSent(id, now: 1)
        ledger.markEmpty(id)
        #expect(ledger.snapshot.empty == 1)
        #expect(ledger.snapshot.recentSuccessAt == 0)
    }
}
