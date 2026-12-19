//! Desktop integrations.

pub mod capture;
pub mod desktop;
#[cfg(target_os = "linux")]
pub mod linux;
pub mod loopback;
pub mod tray;
#[cfg(target_os = "linux")]
pub use linux::{Native, controls};
#[cfg(target_os = "windows")]
pub mod windows;
#[cfg(target_os = "windows")]
pub use windows::{Native, controls};
