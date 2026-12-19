//! Two passes from DisfluencyFilter.swift. Index extended graphemes like Swift Character.
use unicode_segmentation::UnicodeSegmentation;

const KEEP: &str = "妈爸哥姐弟妹爷奶姥叔婶舅姑公婆宝娃仔谢拜看想说听走试等聊问找查改算写读学练玩歇摸抱亲拍敲转逛洗擦理谈讲帮跑跳坐躺尝闻瞧瞅弄搞整数比量翻动揉捏捶按抖晃摇碰吹扫拖修补缝常慢刚渐稍偏仅往明默好多大小早悄轻静万久深满略微隐淡浅快高远冷呆傻乖白活红绿黄蓝黑长短圆胖瘦甜香软暖热凉细粗厚薄平安稳实干净清足纷匆统频屡连每恰生个天人家年月日夜时事处样头次件条片种层步句字声户村代世辈岁分秒点滴丝星一两三双心口手哦啊哈呵嘻嘿啦呜哇喵汪咚嗡叮当哗咕嘟呼砰哒嘀咯吱沙叽喳呱噜隆轰咳哎喂嘘啧哼啪答乒乓嗖嚓茫悠飘洋冉袅依恋念津源滔彬堂济芸莘孜兢碌区岌赫历栩井欣蒸奄惶耿忡惴喋侃娓谆循草了寥脉落泱巍浩荡熙攘扬沸烈滚熊皑苍郁葱翩款姗楚亭潺淅沥蒙毛泡棒球丁对乐笑欢贝晶豆果朵萌丽芳婷娟莉琳佳冰亮强军伟涛磊楠媛妮菲萍燕玲霞兰梅静猫狗车饭觉";
const END: &str = "。.!！?？…";
const SOFT: &str = "，,、；;：:—";
/// Voice2TextApp.looksLikeHallucination runs on raw ASR text even when
/// filler removal is disabled.
pub fn hallucination(text: &str) -> bool {
    use unicode_categories::UnicodeCategories;
    let lower = text.to_lowercase();
    let mut counts = std::collections::HashMap::new();
    let mut n = 0;
    for word in lower.split_whitespace() {
        let word = word.trim_matches(|c: char| c.is_punctuation());
        if !word.is_empty() {
            n += 1;
            *counts.entry(word).or_insert(0usize) += 1
        }
    }
    n >= 10 && counts.values().any(|&count| 4 * count > 3 * n)
}
#[test]
fn repetition_threshold() {
    assert!(hallucination(&"AI， ai! ".repeat(5)));
    assert!(!hallucination(&"AI， ".repeat(9)));
    assert!(!hallucination(&"ai ai ai 嗯 ".repeat(3)))
}

/// Guard remote and older ASR servers that report long Chinese loops as EOS.
/// Return a reviewable draft instead of deleting the text during cleanup.
pub fn chinese_loop(text: &str) -> bool {
    use unicode_categories::UnicodeCategories;
    // Keep group numbers and letters, as in the CPU backend.
    let chars: Vec<_> = text
        .chars()
        .filter(|c| !c.is_whitespace() && !c.is_punctuation())
        .collect();
    let n = chars.len();
    if chars
        .iter()
        .filter(|&c| ('\u{3400}'..='\u{9fff}').contains(c))
        .count()
        < 32
    {
        return false;
    }
    for period in 1..=12.min(n / 6) {
        // One substitution breaks two lag comparisons. Track the longest
        // suffix allowing zero, one and two mismatches respectively.
        let (mut exact, mut one, mut two) = (period, period, period);
        for i in period..n {
            (exact, one, two) = if chars[i] == chars[i - period] {
                (exact + 1, one + 1, two + 1)
            } else {
                (period, exact + 1, one + 1)
            };
            if two >= period * 6 && two * 5 >= n * 4 {
                return true;
            }
        }
    }
    false
}

fn han(c: &str) -> bool {
    c.chars().count() == 1
        && matches!(c.chars().next().unwrap() as u32,0x4e00..=0x9fff|0x3400..=0x4dbf|0xf900..=0xfaff|0x20000..=0x2fa1f)
}
fn punct(c: &str) -> bool {
    END.contains(c) || SOFT.contains(c)
}
fn space(c: &str) -> bool {
    c.trim().is_empty()
}
fn boundary(last: &str, x: &str) -> bool {
    if !han(last) {
        return !last.starts_with(char::is_alphanumeric);
    }
    "些们的了着是吗呢吧啊呀嘛哦".contains(last)
        && !match last {
            "了" => "解结却然断",
            "着" => "重手急想实迷落眼陆凉",
            "的" => "确士",
            "是" => "非否",
            "些" => "许",
            "吧" => "台",
            "呢" => "子绒",
            "吗" => "啡",
            _ => "",
        }
        .contains(x)
}

fn seam<'a>(cluster: &[&'a str], left: Option<&str>, right: Option<&str>) -> Vec<&'a str> {
    let Some(l) = left.filter(|c| !"“‘「『《〈（([【〔{".contains(*c)) else {
        return cluster
            .iter()
            .copied()
            .take_while(|c| punct(c) || space(c))
            .filter(|c| punct(c))
            .collect();
    };
    let newline = right.and_then(|_| {
        cluster.iter().copied().find(|c| {
            c.contains([
                '\r', '\n', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}',
            ])
        })
    });
    if let Some(i) = cluster
        .iter()
        .position(|c| END.contains(*c))
        .or_else(|| cluster.iter().position(|c| SOFT.contains(*c)))
    {
        let mut j = i + 1;
        while j < cluster.len()
            && (cluster[j] == cluster[i] || END.contains(cluster[i]) && END.contains(cluster[j]))
        {
            j += 1
        }
        let mut out = cluster[i..j].to_vec();
        if let Some(n) = newline {
            out.push(n)
        } else if right.is_some_and(|r| !han(r)) && cluster[j..].iter().any(|c| space(c)) {
            out.push(" ")
        }
        out
    } else if let Some(n) = newline {
        vec![n]
    } else if right.is_some_and(|r| !han(r) || !han(l)) && cluster.iter().any(|c| space(c)) {
        vec![" "]
    } else {
        vec![]
    }
}

fn trigger(g: &[&str]) -> bool {
    g.iter().any(|c| matches!(*c, "呃" | "嗯" | "额"))
        || g.windows(2).any(|w| w[0] == w[1] && han(w[0]))
}
pub fn clean(text: &str, terms: &str) -> String {
    let g: Vec<_> = text.graphemes(true).collect();
    if !trigger(&g) {
        return text.into();
    }
    use unicode_normalization::UnicodeNormalization;
    let mut protected = vec![false; g.len()];
    for term in terms.lines() {
        let t: Vec<_> = term.graphemes(true).collect();
        if t.len() >= 2 && trigger(&t) {
            for (i, w) in g.windows(t.len()).enumerate() {
                if w.iter().zip(&t).all(|(a, b)| a.nfc().eq(b.nfc())) {
                    protected[i..i + t.len()].fill(true)
                }
            }
        }
    }
    let primary =
        |i: usize| !protected[i] && (g[i] == "嗯" || g[i] == "呃" && g.get(i + 1) != Some(&"逆"));
    let neighbor =
        |i: usize| i >= g.len() || !protected[i] && (punct(g[i]) || space(g[i]) || primary(i));
    let mut filler: Vec<_> = (0..g.len()).map(primary).collect();
    let mut i = 0;
    while i < g.len() {
        if g[i] != "额" || protected[i] {
            i += 1;
            continue;
        }
        let start = i;
        while i < g.len() && g[i] == "额" && !protected[i] {
            i += 1
        }
        if neighbor(start.wrapping_sub(1)) && neighbor(i) {
            filler[start..i].fill(true)
        }
    }
    let member = |i: usize| !protected[i] && (filler[i] || punct(g[i]) || space(g[i]));
    let mut chars = Vec::new();
    let mut mask = Vec::new();
    i = 0;
    while i < g.len() {
        let start = i;
        if member(i) {
            while i < g.len() && member(i) {
                i += 1
            }
        } else {
            i += 1
        }
        if filler[start..i].contains(&true) {
            chars.extend(seam(
                &g[start..i],
                g.get(start.wrapping_sub(1)).copied(),
                g.get(i).copied(),
            ));
            mask.resize(chars.len(), false);
        } else {
            chars.extend_from_slice(&g[start..i]);
            mask.extend_from_slice(&protected[start..i])
        }
    }
    let mut out: Vec<&str> = Vec::new();
    i = 0;
    while i < chars.len() {
        let x = chars[i];
        let mut j = i + 1;
        while j < chars.len() && chars[j] == x {
            j += 1
        }
        if j - i > 1 && han(x) && !mask[i..j].contains(&true) {
            if j - i == 2 && j + 1 < chars.len() && chars[j] == chars[j + 1] && han(chars[j]) {
                j += 2
            } else if !KEEP.contains(x) {
                let own = "我你您咱这那是".contains(x)
                    && !(x == "是" && matches!(chars.get(j), Some(&"否" | &"非")));
                let count = if own || out.last().is_none_or(|l| boundary(l, x)) {
                    1
                } else {
                    2
                };
                out.extend_from_slice(&chars[i..i + count]);
                i = j;
                continue;
            }
        }
        out.extend_from_slice(&chars[i..j]);
        i = j;
    }
    if out != g && !out.iter().any(|c| !punct(c) && !space(c)) {
        String::new()
    } else {
        out.concat()
    }
}

#[test]
fn swift_examples() {
    for (raw, want) in [
        ("嗯，呃。", ""),
        ("呃逆", "呃逆"),
        ("额，余额", "余额"),
        ("设设计", "设计"),
        (
            "谢谢清清楚楚今天天气3班班主任",
            "谢谢清清楚楚今天天气3班班主任",
        ),
        ("璐璐，嗯，走", "璐璐，走"),
        ("“呃，我不去”", "“我不去”"),
        ("第一行呃\n第二行", "第一行\n第二行"),
        ("……呃然后", "……然后"),
        ("AI 呃 agent", "AI agent"),
        ("中国国国家", "中国国家"),
        ("了解解决", "了解解决"),
        ("的的确确", "的的确确"),
        ("但是是否", "但是是否"),
        ("甲，呃。乙", "甲。乙"),
        ("？！", "？！"),
    ] {
        assert_eq!(clean(raw, "璐璐\n嗯"), want);
        assert_eq!(clean(want, "璐璐\n嗯"), want);
    }
}

#[test]
fn canonical_protection_preserves_input() {
    for word in ["嗯e\u{301}", "嗯𠀀", "嗯漢\u{fe00}"] {
        assert_eq!(clean(word, "嗯é\n嗯𠀀\n嗯漢\u{fe00}"), word)
    }
}
