//! Windows resident instance and console ownership.
use super::Args;
use anyhow::{Result, ensure};
use std::{
    io,
    ptr::{null, null_mut},
};
use windows_sys::Win32::{
    Foundation::*,
    Storage::FileSystem::{FILE_TYPE_CHAR, FILE_TYPE_DISK, FILE_TYPE_PIPE, GetFileType},
    System::{Console::*, Threading::CreateMutexW},
    UI::WindowsAndMessaging::{MB_ICONINFORMATION, MB_OK, MessageBoxW},
};

pub struct Instance(HANDLE);
impl Instance {
    pub fn acquire(name: &str) -> Result<Self> {
        let name: Vec<u16> = name.encode_utf16().chain([0]).collect();
        // SAFETY: Local namespace is scoped to the interactive session.
        // Hold a reference, not ownership, until the whole resident run ends.
        unsafe {
            SetLastError(0);
            let mutex = CreateMutexW(null(), 0, name.as_ptr());
            let error = GetLastError();
            if mutex.is_null() {
                return Err(io::Error::from_raw_os_error(error as i32).into());
            }
            let instance = Self(mutex);
            ensure!(
                error != ERROR_ALREADY_EXISTS,
                "Voice2Text 已在运行，请在任务栏通知区域或隐藏的图标中打开。"
            );
            Ok(instance)
        }
    }
}
impl Drop for Instance {
    fn drop(&mut self) {
        // SAFETY: exactly one successful CreateMutexW reference.
        unsafe {
            CloseHandle(self.0);
        }
    }
}

pub fn needs_console(parsed: &Result<Args, clap::Error>, has_args: bool) -> bool {
    has_args && !parsed.as_ref().is_ok_and(Args::graphical)
}

pub fn attach_console() -> io::Result<()> {
    // SAFETY: before printing or starting any worker thread. AttachConsole
    // never allocates a console. Preserve independent redirections and NUL.
    unsafe {
        let saved = [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE].map(|id| {
            let handle = GetStdHandle(id);
            let redirected = match GetFileType(handle) {
                FILE_TYPE_PIPE | FILE_TYPE_DISK => true,
                FILE_TYPE_CHAR => GetConsoleMode(handle, &mut 0) == 0,
                _ => false,
            };
            (id, handle, redirected)
        });
        if AttachConsole(ATTACH_PARENT_PROCESS) != 0 {
            for (id, handle, redirected) in saved {
                if redirected && SetStdHandle(id, handle) == 0 {
                    return Err(io::Error::last_os_error());
                }
            }
        }
        Ok(())
    }
}
pub fn has_error_output() -> bool {
    // SAFETY: read-only queries, no ownership transfer.
    unsafe {
        let err = GetStdHandle(STD_ERROR_HANDLE);
        matches!(GetFileType(err), FILE_TYPE_DISK | FILE_TYPE_PIPE)
            || GetConsoleMode(err, &mut 0) != 0
    }
}
pub fn alert(message: &str) {
    let wide: Vec<_> = message.encode_utf16().chain([0]).collect();
    // SAFETY: owned UTF-16 strings live through this synchronous call.
    unsafe {
        MessageBoxW(
            null_mut(),
            wide.as_ptr(),
            windows_sys::w!("Voice2Text"),
            MB_OK | MB_ICONINFORMATION,
        );
    }
}
#[test]
fn mutex_excludes_duplicates_only_while_held() {
    let name = format!("Local\\Voice2Text.Test.{}", std::process::id());
    let first = Instance::acquire(&name).unwrap();
    assert!(Instance::acquire(&name).is_err());
    drop(first);
    assert!(Instance::acquire(&name).is_ok());
}
#[test]
fn console_routing() {
    use clap::Parser;
    for line in [
        "app",
        "app --hotwords --config p",
        "app --settings",
        "app --gui-demo",
        "app --help",
        "app --terminal",
        "app --self-check",
        "app --invalid",
        "app --wav test",
        "app --list-devices",
        "app --stdout",
    ] {
        let parsed = Args::try_parse_from(line.split_whitespace());
        if line == "app --terminal" {
            assert!(parsed.is_ok())
        }
        assert_eq!(
            needs_console(&parsed, line != "app"),
            !matches!(
                line,
                "app" | "app --hotwords --config p" | "app --settings" | "app --gui-demo"
            )
        );
    }
}
