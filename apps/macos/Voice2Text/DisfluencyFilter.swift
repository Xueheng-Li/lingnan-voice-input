import Foundation

/// Local deterministic disfluency filter for dictation (macOS voice input only).
///
/// - Pass 1 deletes filler words (呃 always, except in 呃逆; 嗯 always; 额 only when it stands alone
///   between boundaries) and repairs the punctuation seam they leave behind, keeping the punctuation,
///   ellipses and line breaks that were there before the filler.
/// - Pass 2 merges CJK stutter repeats (设设计 → 设计) using a conservative rule set: a per-character
///   reduplication whitelist (谢谢/看看/常常 …), an AABB guard (清清楚楚), and a left-word-boundary test
///   so cross-word repeats (今天天气 / 中国国家 / 了解解决 / 3班班主任) are never merged.
///
/// Pure, stateless, synchronous, no regex, no network. Every rewrite depends only on a few nearby
/// characters, so hybrid Layer A's growing hypotheses stay prefix-stable: tail growth appends, apart
/// from bounded jitter (AABB 的的确确 and 「，呃。」 seams — commonly ≤2 backspaces; a seam cluster can
/// at most retract its own length). `clean(clean(x)) == clean(x)`.
/// Text without any trigger is returned unchanged (byte for byte).
enum DisfluencyFilter {

    // MARK: Public API

    /// Protected terms prepared once (e.g. per dictation session) so `clean` does not re-filter them
    /// on every call. Only terms of ≥2 characters that contain a trigger matter: a trigger-free term
    /// can never overlap a rewrite, and a lone 「嗯」/「呃」/「额」 entry would protect every filler.
    struct ProtectedTerms: Sendable, Equatable, ExpressibleByArrayLiteral {
        fileprivate let needles: [[Character]]

        init(_ terms: [String]) {
            var seen = Set<String>()
            var needles: [[Character]] = []
            for term in terms where term.count >= 2 && DisfluencyFilter.containsTrigger(term) {
                if seen.insert(term).inserted { needles.append(Array(term)) }
            }
            self.needles = needles
        }

        init(arrayLiteral elements: String...) {
            self.init(elements)
        }

        static let none = ProtectedTerms([])

        var isEmpty: Bool { needles.isEmpty }
    }

    /// - Parameters:
    ///   - text: raw ASR output.
    ///   - protectedTerms: terms (e.g. hotword library entries like 璐璐 / 额尔古纳) whose occurrences are
    ///     never touched.
    /// - Returns: cleaned text. `""` when a rewrite happened and no content character is left.
    static func clean(_ text: String, protectedTerms: ProtectedTerms) -> String {
        guard containsTrigger(text) else { return text }
        let chars = Array(text)
        let protected = markProtected(chars, needles: protectedTerms.needles)
        let pass1 = removeFillers(chars, protected: protected)
        let pass2 = mergeStutters(pass1.chars, protected: pass1.protected)
        guard pass1.changed || pass2.changed else { return text }
        guard pass2.chars.contains(where: isContent) else { return "" }
        return String(pass2.chars)
    }

    /// Convenience for one-off calls; prepares the terms on every call.
    static func clean(_ text: String, protectedTerms: [String] = []) -> String {
        clean(text, protectedTerms: ProtectedTerms(protectedTerms))
    }

    /// Fast-path test: does the text contain 呃/嗯/额 or two identical adjacent Han characters?
    static func containsTrigger(_ text: String) -> Bool {
        var previous: Character?
        for c in text {
            if c == er || c == en || c == e { return true }
            if let previous, previous == c, isHan(c) { return true }
            previous = c
        }
        return false
    }

    // MARK: Character classes

    private static let er: Character = "呃"
    private static let en: Character = "嗯"
    private static let e: Character = "额"
    private static let erNiSuffix: Character = "逆"

    /// Pause punctuation. The em dash counts, so 「——呃——」 collapses to one 「——」.
    private static let softPunct: Set<Character> = ["，", ",", "、", "；", ";", "：", ":", "—"]
    private static let terminalPunct: Set<Character> = ["。", ".", "！", "!", "？", "?", "…"]

    /// Opening quotes / brackets: a filler cluster right after one is treated like the start of the
    /// text (「“呃，我不去”」→「“我不去”」, not 「“，我不去”」). ASCII `"` / `'` are excluded because
    /// they may be closing marks.
    private static let openingMarks: Set<Character> = ["“", "‘", "「", "『", "《", "〈", "（", "(", "[", "【", "〔", "{"]

    /// Pass 2: characters that end words almost never; a run right after one starts a new word
    /// (unless the pair is a common word, see `leftBoundaryWordStarts`).
    private static let leftBoundaryChars: Set<Character> = Set("些们的了着是吗呢吧啊呀嘛哦")

    /// Pass 2: for a left-boundary character L, the characters X such that 「LX」 is a common word
    /// (了解 / 着重 / 的确 / 是非 …). 「了解解决」 is 了解 + 解决, not a stutter, so L is NOT a boundary there.
    /// Depends only on the left neighbour and the run character (never on the right side).
    private static let leftBoundaryWordStarts: [Character: Set<Character>] = [
        "了": Set("解结却然断"),
        "着": Set("重手急想实迷落眼陆凉"),
        "的": Set("确士"),
        "是": Set("非否"),
        "些": Set("许"),
        "吧": Set("台"),
        "呢": Set("子绒"),
        "吗": Set("啡"),
    ]

    /// Pass 2: high-frequency stutter characters that rarely end a word; treated as a boundary on
    /// their own (exception: 是 followed by 否/非, as in 但是|是否 / 就是|是非).
    private static let selfBoundaryChars: Set<Character> = Set("我你您咱这那是")

    /// Pass 2: characters whose AA reduplication is a normal word (看看 / 谢谢 / 常常 / 哈哈 …).
    /// Runs of these are kept as-is at any length. Keyed by the single character.
    private static let reduplicationChars: Set<Character> = Set(
        // 称谓 / 亲属
        "妈爸哥姐弟妹爷奶姥叔婶舅姑公婆宝娃仔"
        // 常用动词重叠（含 谢谢 / 拜拜）
        + "谢拜看想说听走试等聊问找查改算写读学练玩歇摸抱亲拍敲转逛洗擦理谈讲帮跑跳坐躺尝闻瞧瞅弄搞整数比量翻动揉捏捶按抖晃摇碰吹扫拖修补缝"
        // 副词 / 形容词重叠
        + "常慢刚渐稍偏仅往明默好多大小早悄轻静万久深满略微隐淡浅快高远冷呆傻乖白活红绿黄蓝黑长短圆胖瘦甜香软暖热凉细粗厚薄平安稳实干净清足纷匆统频屡连每恰生"
        // 量词 / 名词重叠
        + "个天人家年月日夜时事处样头次件条片种层步句字声户村代世辈岁分秒点滴丝星一两三双心口手"
        // 拟声 / 语气（含 哦哦 / 啊啊 应答与感叹）
        + "哦啊哈呵嘻嘿啦呜哇喵汪咚嗡叮当哗咕嘟呼砰哒嘀咯吱沙叽喳呱噜隆轰咳哎喂嘘啧哼啪答乒乓嗖嚓"
        // 成语 / 书面叠字
        + "茫悠飘洋冉袅依恋念津源滔彬堂济芸莘孜兢碌区岌赫历栩井欣蒸奄惶耿忡惴喋侃娓谆循草了寥脉落泱巍浩荡熙攘扬沸烈滚熊皑苍郁葱翩款姗楚亭潺淅沥蒙毛泡棒球丁对"
        // 常见昵称字
        + "乐笑欢贝晶豆果朵萌丽芳婷娟莉琳佳冰亮强军伟涛磊楠媛妮菲萍燕玲霞兰梅静猫狗车饭觉"
    )

    private static func isHan(_ c: Character) -> Bool {
        let scalars = c.unicodeScalars
        guard scalars.count == 1, let value = scalars.first?.value else { return false }
        return (0x4E00...0x9FFF).contains(value)
            || (0x3400...0x4DBF).contains(value)
            || (0xF900...0xFAFF).contains(value)
            || (0x20000...0x2FA1F).contains(value)
    }

    private static func isSoftPunct(_ c: Character) -> Bool { softPunct.contains(c) }
    private static func isTerminalPunct(_ c: Character) -> Bool { terminalPunct.contains(c) }
    private static func isPunct(_ c: Character) -> Bool { softPunct.contains(c) || terminalPunct.contains(c) }
    private static func isSpace(_ c: Character) -> Bool { c.isWhitespace }

    /// Letters, digits, Han, emoji, brackets, quotes, symbols — anything that is not seam
    /// punctuation or whitespace.
    private static func isContent(_ c: Character) -> Bool { !isPunct(c) && !isSpace(c) }

    // MARK: Protected terms

    private static func markProtected(_ chars: [Character], needles: [[Character]]) -> [Bool] {
        var protected = [Bool](repeating: false, count: chars.count)
        for needle in needles {
            guard !needle.isEmpty, needle.count <= chars.count else { continue }
            for start in 0...(chars.count - needle.count) {
                var matches = true
                for offset in 0..<needle.count where chars[start + offset] != needle[offset] {
                    matches = false
                    break
                }
                if matches {
                    for offset in 0..<needle.count { protected[start + offset] = true }
                }
            }
        }
        return protected
    }

    // MARK: Pass 1 — fillers + seam punctuation

    private struct PassResult {
        let chars: [Character]
        let protected: [Bool]
        let changed: Bool
    }

    private static func removeFillers(_ chars: [Character], protected: [Bool]) -> PassResult {
        let n = chars.count

        // 呃 (not 呃逆) and 嗯 — fillers regardless of neighbours.
        func isPrimaryFiller(_ i: Int) -> Bool {
            guard !protected[i] else { return false }
            if chars[i] == en { return true }
            if chars[i] == er { return !(i + 1 < n && chars[i + 1] == erNiSuffix) }
            return false
        }
        // Boundary for a standalone 额: text edge, seam punctuation, whitespace, or another filler.
        func isStandaloneNeighbor(_ k: Int) -> Bool {
            guard k >= 0, k < n else { return true }
            guard !protected[k] else { return false }
            return isPunct(chars[k]) || isSpace(chars[k]) || isPrimaryFiller(k)
        }

        var filler = [Bool](repeating: false, count: n)
        var anyFiller = false
        var i = 0
        while i < n {
            if protected[i] {
                i += 1
                continue
            }
            if isPrimaryFiller(i) {
                filler[i] = true
                anyFiller = true
                i += 1
                continue
            }
            if chars[i] == e {
                // A maximal run of unprotected 额 is decided once (额额额… stays linear).
                var end = i + 1
                while end < n, chars[end] == e, !protected[end] { end += 1 }
                if isStandaloneNeighbor(i - 1) && isStandaloneNeighbor(end) {
                    for k in i..<end { filler[k] = true }
                    anyFiller = true
                }
                i = end
                continue
            }
            i += 1
        }
        guard anyFiller else { return PassResult(chars: chars, protected: protected, changed: false) }

        func isClusterMember(_ i: Int) -> Bool {
            !protected[i] && (filler[i] || isPunct(chars[i]) || isSpace(chars[i]))
        }

        var out: [Character] = []
        var outProtected: [Bool] = []
        out.reserveCapacity(n)
        outProtected.reserveCapacity(n)
        i = 0
        while i < n {
            guard isClusterMember(i) else {
                out.append(chars[i])
                outProtected.append(protected[i])
                i += 1
                continue
            }
            var j = i
            var hasFiller = false
            while j < n, isClusterMember(j) {
                if filler[j] { hasFiller = true }
                j += 1
            }
            if hasFiller {
                let replacement = seamReplacement(
                    chars[i..<j],
                    left: i > 0 ? chars[i - 1] : nil,
                    right: j < n ? chars[j] : nil
                )
                out.append(contentsOf: replacement)
                outProtected.append(contentsOf: repeatElement(false, count: replacement.count))
            } else {
                out.append(contentsOf: chars[i..<j])
                outProtected.append(contentsOf: protected[i..<j])
            }
            i = j
        }
        return PassResult(chars: out, protected: outProtected, changed: true)
    }

    /// Replacement for one filler cluster (a maximal run of fillers / seam punctuation / whitespace
    /// containing at least one filler). `left` / `right` are the neighbouring content characters.
    /// Inside a cluster every character that is neither punctuation nor whitespace is a filler.
    private static func seamReplacement(
        _ cluster: ArraySlice<Character>,
        left: Character?,
        right: Character?
    ) -> [Character] {
        // Start of the text, or right after an opening quote / bracket: nothing on the left needs a
        // closing mark, so drop the filler and what follows it (「呃呃，这个」→「这个」,
        // 「“呃，我不去”」→「“我不去”」). Punctuation already there before the first filler is original
        // and stays (「……呃然后」→「……然后」).
        guard let left, !openingMarks.contains(left) else {
            guard let firstFiller = cluster.firstIndex(where: isContent) else { return [] }
            return cluster[cluster.startIndex..<firstFiller].filter(isPunct)
        }
        // A line break in the cluster survives when content follows (「第一行呃\n第二行」). At the tail
        // it is dropped for now; a later hypothesis with content re-adds it as a pure append.
        let lineBreak = right == nil ? nil : cluster.first(where: \.isNewline)
        // Keep the first terminal punctuation run (it closes the left sentence; 「……」「？！」 stay whole),
        // else the first soft punctuation run (「，」「——」).
        if let run = keptPunctuationRun(cluster) {
            var replacement = Array(cluster[run])
            if let lineBreak {
                replacement.append(lineBreak)
            } else if let right, !isHan(right), cluster[run.upperBound...].contains(where: isSpace) {
                replacement.append(" ")   // "I think, uh 呃, yes" → "I think, uh, yes"
            }
            return replacement
        }
        guard let right else { return [] }
        if let lineBreak { return [lineBreak] }
        // Whitespace only: keep one space between two content characters when either side is non-Han
        // (「AI 呃 agent」→「AI agent」, 「用 AI 呃 来做」→「用 AI 来做」); drop it between Han.
        if cluster.contains(where: isSpace) {
            return (!isHan(left) || !isHan(right)) ? [" "] : []
        }
        // Embedded filler 「我呃觉得」→「我觉得」.
        return []
    }

    /// The punctuation run a seam keeps: the contiguous terminal-punctuation run starting at the first
    /// terminal mark, else the run of the first soft mark's own character. nil when the cluster has none.
    private static func keptPunctuationRun(_ cluster: ArraySlice<Character>) -> Range<Int>? {
        if let start = cluster.firstIndex(where: isTerminalPunct) {
            var end = start + 1
            while end < cluster.endIndex, isTerminalPunct(cluster[end]) { end += 1 }
            return start..<end
        }
        if let start = cluster.firstIndex(where: isSoftPunct) {
            var end = start + 1
            while end < cluster.endIndex, cluster[end] == cluster[start] { end += 1 }
            return start..<end
        }
        return nil
    }

    // MARK: Pass 2 — CJK stutter merge

    /// Is the run of `x` right after `last` the start of a new word?
    /// - Letters / digits glued to Han form one word (3班 / B站 / A股 / U盘), so they are not a boundary.
    /// - Other non-Han characters (punctuation, spaces, emoji, brackets) are.
    /// - A Han `last` is a boundary when it rarely ends a word (L table), unless 「last x」 is a common word.
    private static func startsNewWord(after last: Character, run x: Character) -> Bool {
        guard isHan(last) else { return !(last.isLetter || last.isNumber) }
        guard leftBoundaryChars.contains(last) else { return false }
        return !(leftBoundaryWordStarts[last]?.contains(x) ?? false)
    }

    private static func mergeStutters(_ chars: [Character], protected: [Bool]) -> PassResult {
        let n = chars.count
        var out: [Character] = []
        out.reserveCapacity(n)
        var changed = false
        var i = 0
        while i < n {
            let x = chars[i]
            guard i + 1 < n, chars[i + 1] == x, isHan(x) else {
                out.append(x)
                i += 1
                continue
            }
            var j = i + 1
            while j < n, chars[j] == x { j += 1 }
            let runLength = j - i

            // Protected term overlaps the run → keep verbatim.
            if protected[i..<j].contains(true) {
                out.append(contentsOf: chars[i..<j])
                i = j
                continue
            }
            // AABB (清清楚楚 / 的的确确 / 是是非非): keep all four characters.
            if runLength == 2, j + 1 < n, chars[j] != x, chars[j + 1] == chars[j], isHan(chars[j]) {
                out.append(contentsOf: chars[i..<(j + 2)])
                i = j + 2
                continue
            }
            // Whitelisted AA reduplication → keep the whole run (哈哈哈 stays).
            if reduplicationChars.contains(x) {
                out.append(contentsOf: chars[i..<j])
                i = j
                continue
            }
            // Left-boundary test only — never looks at the right-hand character (except the 是否/是非
            // guard), so a trailing 「设设」 folds to 「设」 immediately and 「计」 later is a pure append.
            let right: Character? = j < n ? chars[j] : nil
            let selfBoundary = selfBoundaryChars.contains(x)
                && !(x == "是" && (right == "否" || right == "非"))
            let leftBoundary: Bool
            if let last = out.last {
                leftBoundary = selfBoundary || startsNewWord(after: last, run: x)
            } else {
                leftBoundary = true
            }
            if leftBoundary {
                out.append(x)
                changed = true
            } else if runLength >= 3 {
                // 「中国国国家」: the first X ends the previous word, the second starts the next one.
                out.append(x)
                out.append(x)
                changed = true
            } else {
                out.append(contentsOf: chars[i..<j])
            }
            i = j
        }
        return PassResult(chars: out, protected: [], changed: changed)
    }
}
