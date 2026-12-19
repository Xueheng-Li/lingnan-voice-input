#![cfg(windows)]
use std::{ffi::c_void, ptr::null_mut};
use windows_sys::Win32::{
    Foundation::*, Storage::FileSystem::*, System::LibraryLoader::*, UI::WindowsAndMessaging::*,
};
const EXE: &str = env!("CARGO_BIN_EXE_lingnan-voice-desktop");

#[test]
fn linked_executable_has_icons_and_product_version() {
    let path: Vec<u16> = EXE.encode_utf16().chain([0]).collect();
    // SAFETY: load only the data resources of the binary built by Cargo.
    // All pointers are consumed before releasing their backing storage.
    unsafe {
        let module = LoadLibraryExW(path.as_ptr(), null_mut(), LOAD_LIBRARY_AS_DATAFILE);
        assert!(!module.is_null());
        for kind in [RT_GROUP_ICON, RT_VERSION] {
            assert!(!FindResourceW(module, std::ptr::without_provenance(1), kind).is_null());
        }
        let mut count = 0u32;
        unsafe extern "system" fn count_icons(
            _: HMODULE,
            _: *const u16,
            _: *const u16,
            param: isize,
        ) -> i32 {
            // SAFETY: synchronous enumeration with a pointer to count.
            unsafe {
                *(param as *mut u32) += 1;
            }
            1
        }
        assert_ne!(
            EnumResourceNamesW(
                module,
                RT_ICON,
                Some(count_icons),
                (&mut count as *mut u32) as isize
            ),
            0
        );
        assert_eq!(count, 7);
        FreeLibrary(module);
        let size = GetFileVersionInfoSizeW(path.as_ptr(), null_mut());
        assert!(size > 0);
        let mut buf = vec![0u32; size.div_ceil(4) as usize];
        assert_ne!(
            GetFileVersionInfoW(path.as_ptr(), 0, size, buf.as_mut_ptr().cast()),
            0
        );
        for key in ["FileDescription", "ProductName"] {
            let query: Vec<_> = format!(r"\StringFileInfo\040904b0\{key}")
                .encode_utf16()
                .chain([0])
                .collect();
            let mut value: *mut c_void = null_mut();
            let mut len = 0;
            assert_ne!(
                VerQueryValueW(buf.as_ptr().cast(), query.as_ptr(), &mut value, &mut len),
                0
            );
            assert!(!value.is_null() && len > 0);
            let text = std::slice::from_raw_parts(value.cast::<u16>(), len as usize);
            assert_eq!(
                String::from_utf16(text).unwrap().trim_end_matches('\0'),
                "Voice2Text"
            );
        }
    }
}

#[test]
fn cli_redirection_with_and_without_parent_console() {
    use std::{
        fs::{self, File},
        os::windows::process::CommandExt,
        process::{Command, Stdio},
    };
    if std::env::var_os("VOICE2TEXT_DETACHED_TEST").is_none() {
        let out = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "cli_redirection_with_and_without_parent_console"])
            .env("VOICE2TEXT_DETACHED_TEST", "1")
            .creation_flags(windows_sys::Win32::System::Threading::DETACHED_PROCESS)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stdout)
        );
    } else {
        // SAFETY: querying the current process only.
        assert_eq!(
            unsafe { windows_sys::Win32::System::Console::GetConsoleCP() },
            0
        );
    }
    let tmp = tempfile::tempdir().unwrap();
    // No arguments must use the tray path without attaching. A malformed
    // default configuration must reach inherited stderr even when detached.
    let settings = tmp.path().join("Voice2Text");
    fs::create_dir(&settings).unwrap();
    fs::write(settings.join("config.json"), b"{").unwrap();
    let out = Command::new(EXE)
        .env("APPDATA", tmp.path())
        .output()
        .unwrap();
    assert!(!out.status.success() && out.stdout.is_empty() && !out.stderr.is_empty());
    let log = tmp.path().join("log");
    let bad = tmp.path().join("bad.json");
    fs::write(&bad, b"{").unwrap();
    let out = Command::new(EXE)
        .arg("--self-check")
        .env_remove("SILERO_MODEL")
        .env_remove("ORT_DYLIB_PATH")
        .stdin(Stdio::null())
        .stdout(File::create(&log).unwrap())
        .output()
        .unwrap();
    assert!(out.status.success() && out.stderr.is_empty());
    assert!(
        fs::read_to_string(&log)
            .unwrap()
            .contains("16000 Hz mono PCM16")
    );
    let out = Command::new(EXE)
        .args(["--self-check", "--config"])
        .arg(bad)
        .stderr(File::create(&log).unwrap())
        .output()
        .unwrap();
    assert!(!out.status.success() && out.stdout.is_empty());
    assert!(!fs::read(&log).unwrap().is_empty());
    let out = Command::new(EXE)
        .arg("--terminal")
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert!(!out.status.success() && !out.stderr.is_empty());
}
