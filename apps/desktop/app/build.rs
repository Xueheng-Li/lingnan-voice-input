use std::{env, path::PathBuf, process::Command};
fn main() {
    println!("cargo:rerun-if-changed=../platform/icons/mic.ico");
    println!("cargo:rerun-if-changed=app.rc");
    if env::var("CARGO_CFG_TARGET_OS").unwrap() != "windows" {
        return;
    }
    let target = env::var("TARGET").unwrap();
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let (mut cmd, file) = if target.ends_with("-msvc") {
        // Cross-checks on Linux have no Windows SDK or native linker.
        if !cfg!(windows) {
            return;
        }
        let rc = find_msvc_tools::find_windows_sdk(&target)
            .and_then(|sdk| sdk.path().map(|p| p.join("rc.exe")).find(|p| p.is_file()))
            .unwrap_or_else(|| "rc.exe".into());
        let mut cmd = Command::new(rc);
        let file = out.join("app.res");
        cmd.args(["/nologo", "/fo"]).arg(&file).arg("app.rc");
        (cmd, file)
    } else {
        let file = out.join("app.o");
        let mut cmd = Command::new(if cfg!(windows) {
            "windres"
        } else {
            "x86_64-w64-mingw32-windres"
        });
        cmd.arg("app.rc").arg(&file);
        (cmd, file)
    };
    if cmd.status().is_ok_and(|s| s.success()) {
        println!(
            "cargo:rustc-link-arg-bin=lingnan-voice-desktop={}",
            file.display()
        );
    } else {
        println!(
            "cargo:warning=Windows SDK resource compiler unavailable, using embedded tray icons only"
        );
    }
}
