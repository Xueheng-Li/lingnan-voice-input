use std::{env, fs, io, path::PathBuf, process::Command};

fn run(cmd: &mut Command) {
    let status = cmd
        .status()
        .unwrap_or_else(|e| panic!("cannot run {cmd:?}: {e}"));
    assert!(status.success(), "{cmd:?} failed: {status}");
}

fn main() {
    println!("cargo:rerun-if-changed=../platform/icons/mic.ico");
    println!("cargo:rerun-if-changed=app.rc");
    if env::var("CARGO_CFG_TARGET_OS").unwrap() != "windows" {
        return;
    }
    let arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap();
    let target = env::var("TARGET").unwrap();
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let res = out.join("app.res");
    let obj = out.join("app.o");
    let msvc = target.ends_with("-msvc");
    let (machine, code) = match arch.as_str() {
        "x86_64" => ("x64", 0x8664),
        "aarch64" => ("arm64", 0xaa64),
        _ => panic!("unsupported Windows architecture {arch}"),
    };
    if msvc && cfg!(windows) {
        // find_windows_sdk expects an architecture, not a target triple.
        let rc = find_msvc_tools::find_windows_sdk(&arch)
            .and_then(|sdk| sdk.path().map(|p| p.join("rc.exe")).find(|p| p.is_file()))
            .unwrap_or_else(|| {
                println!("cargo:warning=SDK rc.exe not found for {arch}, trying rc.exe from PATH");
                "rc.exe".into()
            });
        run(Command::new(rc)
            .args(["/nologo", "/fo"])
            .arg(&res)
            .arg("app.rc"));
    } else if target.ends_with("-gnu") {
        let tool = if env::var("HOST").unwrap() == target {
            "windres".to_string()
        } else {
            format!("{arch}-w64-mingw32-windres")
        };
        run(Command::new(tool).args(["-O", "coff", "app.rc"]).arg(&obj));
    } else {
        // Cross MSVC and GNU LLVM. A check-only host without LLVM can
        // still type-check MSVC. Keep the required .res as linker input,
        // so an actual link cannot silently omit the resources.
        println!("cargo:rerun-if-env-changed=PATH");
        if res.exists() {
            fs::remove_file(&res).unwrap();
        }
        let mut cmd = Command::new("llvm-rc");
        cmd.args(["/no-preprocess", "/fo"]).arg(&res).arg("app.rc");
        match cmd.status() {
            Err(e) if msvc && e.kind() == io::ErrorKind::NotFound => println!(
                "cargo:warning={cmd:?}: {e}. Only check/clippy available, linking requires llvm-rc"
            ),
            Err(e) => panic!("cannot run {cmd:?}: {e}"),
            Ok(status) => assert!(status.success(), "{cmd:?} failed: {status}"),
        }
        if !msvc {
            run(Command::new("llvm-cvtres")
                .arg(format!("/machine:{machine}"))
                .arg(format!("/out:{}", obj.display()))
                .arg(&res));
        }
    }
    let file = if msvc {
        res
    } else {
        let bytes = fs::read(&obj).expect("missing resource object");
        assert!(
            bytes.len() >= 20 && u16::from_le_bytes([bytes[0], bytes[1]]) == code,
            "wrong COFF machine for {target}: {}",
            obj.display()
        );
        obj
    };
    println!(
        "cargo:rustc-link-arg-bin=lingnan-voice-desktop={}",
        file.display()
    );
}
