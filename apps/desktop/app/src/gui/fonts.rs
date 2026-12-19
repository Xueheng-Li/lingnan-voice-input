use egui::{FontData, FontDefinitions};
use std::{
    path::{Path, PathBuf},
    sync::{Arc, OnceLock},
};

const ESSENTIAL: &str = "中文岭南听写录音识别转写服务地址设置安全输入已开启没有粘贴复制关闭保存热词库当前框不适合自动请确认位置后再手动听写卡片可能已有部分文字先核对补齐结果待模型名令牌恢复默认授权辅助功能备用更改键自动上屏使用发送随麦克风地址取消保存下次生效剪贴板仅手检查权限待命查看位置完成密码框窗口较高应用读取未能确认结果请核对残稿避免重复粘贴系统凭据无法访问，润色…编辑控或新打兼容标准式的会给此。留空钥移除远端需本机回环在于时优换境变量并勾选「」即表示原始失败须包含最多要为格印符停止正一段嗯今天午三点程得、询（配）你是语严遵循户息求只出终解释将面然简洁忠实意书：删头禅和义气修明显题断句额外扩总如经很通顺做必微调与件任声夹导整混理纪议记轨逐首次填地目录探测若运行台拉起该就绪日志清存效绝路径";
pub const HELP: &str = "Install Noto Sans CJK SC or Microsoft YaHei, then restart Voice2Text.";

fn covers(data: &[u8], index: u32) -> bool {
    ttf_parser::Face::parse(data, index).is_ok_and(|face| {
        ESSENTIAL
            .chars()
            .all(|c| face.glyph_index(c).is_some_and(|g| g.0 != 0))
    })
}

fn candidate(path: &Path, index: u32) -> Option<FontData> {
    let data = std::fs::read(path).ok()?;
    // A collection can contain CJK and non-CJK faces. Prefer the locale
    // selected by fontconfig, but never trust a successful match alone.
    let face = std::iter::once(index)
        .chain(0..ttf_parser::fonts_in_collection(&data).unwrap_or(1).min(128))
        .find(|&i| covers(&data, i))?;
    Some(FontData::from_blob(Arc::new(data), face))
}

#[cfg(unix)]
fn system_font(conf: Option<&Path>) -> Option<FontData> {
    let mut command = std::process::Command::new("/usr/bin/fc-match");
    if let Some(path) = conf {
        command.env("FONTCONFIG_FILE", path);
    }
    let matches = command
        .env_remove("LLM_API_KEY")
        .env_remove("ASR_API_KEY")
        .env_remove("ASR_FALLBACK_API_KEY")
        .args([
            "-s",
            "-f",
            "%{file}\\t%{index}\\n",
            "sans-serif:lang=zh-cn:charset=4e2d",
        ])
        .output()
        .ok();
    let mut seen = std::collections::HashSet::new();
    if let Some(out) = matches {
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            if let Some((path, index)) = line.rsplit_once('\t')
                && seen.insert(path.to_owned())
                && let Some(font) = candidate(Path::new(path), index.parse().unwrap_or(0))
            {
                return Some(font);
            }
        }
    }
    // A private fontconfig database can omit installed fonts. Search
    // Debian and Fedora layouts independently, without following directory symlinks.
    let mut roots = vec![
        PathBuf::from("/usr/local/share/fonts"),
        PathBuf::from("/usr/share/fonts"),
    ];
    while let Some(dir) = roots.pop() {
        let Ok(entries) = std::fs::read_dir(dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if entry.file_type().is_ok_and(|t| t.is_dir()) {
                roots.push(path);
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_ascii_lowercase();
            if ["notosanscjk", "notosanssc", "sourcehan", "wqy"]
                .iter()
                .any(|prefix| name.starts_with(prefix))
                && !["bold", "thin", "light", "black", "medium", "demi"]
                    .iter()
                    .any(|s| name.contains(s))
                && let Some(font) = candidate(
                    &path,
                    if name.starts_with("notosanscjk") && name.ends_with(".ttc") {
                        2
                    } else {
                        0
                    },
                )
            {
                return Some(font);
            }
        }
    }
    None
}
#[cfg(windows)]
fn system_font(_: Option<&Path>) -> Option<FontData> {
    let dir = PathBuf::from(std::env::var_os("SystemRoot")?).join("Fonts");
    let user =
        std::env::var_os("LOCALAPPDATA").map(|v| PathBuf::from(v).join("Microsoft/Windows/Fonts"));
    for root in std::iter::once(dir).chain(user) {
        for name in [
            "msyh.ttc",
            "msyh.ttf",
            "simsun.ttc",
            "msjh.ttc",
            "NotoSansCJK-Regular.ttc",
            "NotoSansCJKsc-Regular.otf",
            "SourceHanSansSC-Regular.otf",
        ] {
            if let Some(font) = candidate(
                &root.join(name),
                if name.ends_with("CJK-Regular.ttc") {
                    2
                } else {
                    0
                },
            ) {
                return Some(font);
            }
        }
    }
    None
}
fn definitions(font: FontData) -> FontDefinitions {
    let mut defs = FontDefinitions::default();
    defs.font_data.insert("Chinese".into(), Arc::new(font));
    for names in defs.families.values_mut() {
        names.push("Chinese".into());
    }
    defs
}
pub fn load() -> Option<FontDefinitions> {
    static FONTS: OnceLock<FontDefinitions> = OnceLock::new();
    if let Some(defs) = FONTS.get() {
        return Some(defs.clone());
    }
    let font = system_font(None)?;
    Some(FONTS.get_or_init(|| definitions(font)).clone())
}

#[test]
fn invalid_and_latin_faces_cannot_mask_the_fallback() {
    assert!(!covers(b"bad font", 0));
    for font in FontDefinitions::default().font_data.values() {
        assert!(!covers(font.bytes(), font.index));
    }
}

#[cfg(unix)]
#[test]
#[ignore = "requires fontconfig, DejaVu and Noto CJK"]
fn limited_fontconfig_still_renders_chinese() {
    let temp = tempfile::tempdir().unwrap();
    let conf = temp.path().join("west.conf");
    std::fs::write(&conf,format!("<fontconfig><dir>/usr/share/fonts/truetype/dejavu</dir><cachedir>{}</cachedir></fontconfig>",temp.path().display())).unwrap();
    let ctx = egui::Context::default();
    ctx.set_fonts(definitions(system_font(Some(&conf)).expect("CJK fallback")));
    let mut output = ctx.run_ui(Default::default(), |ui| {
        for id in [
            egui::FontId::proportional(13.),
            egui::FontId::monospace(13.),
        ] {
            assert!(ui.fonts_mut(|fonts| fonts.has_glyphs(&id, ESSENTIAL)));
        }
    });
    output.textures_delta.clear();
}
