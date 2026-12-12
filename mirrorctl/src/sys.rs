//! The two things std doesn't offer: Ctrl-C handling and the socket receive buffer size.
//! Plain FFI to the C library / Win32 (no crates).

use std::net::UdpSocket;
use std::sync::atomic::{AtomicU32, Ordering};

static INTERRUPTS: AtomicU32 = AtomicU32::new(0);

/// How many times Ctrl-C (SIGINT/SIGTERM, or the console's Ctrl-C/Break) was received.
pub fn interrupts() -> u32 {
    INTERRUPTS.load(Ordering::SeqCst)
}

#[cfg(unix)]
mod imp {
    use super::INTERRUPTS;
    use std::os::raw::{c_int, c_void};
    use std::os::unix::io::AsRawFd;
    use std::sync::atomic::Ordering;

    extern "C" {
        fn signal(sig: c_int, handler: usize) -> usize;
        fn setsockopt(fd: c_int, level: c_int, name: c_int, val: *const c_void, len: u32) -> c_int;
        fn getsockopt(fd: c_int, level: c_int, name: c_int, val: *mut c_void, len: *mut u32) -> c_int;
    }
    const SIGINT: c_int = 2;
    const SIGTERM: c_int = 15;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    const SOL_SOCKET: c_int = 1;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    const SO_RCVBUF: c_int = 8;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    const SOL_SOCKET: c_int = 0xFFFF;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    const SO_RCVBUF: c_int = 0x1002;

    extern "C" fn on_signal(_sig: c_int) {
        INTERRUPTS.fetch_add(1, Ordering::SeqCst); // async-signal-safe
    }

    pub fn install() {
        let h = on_signal as extern "C" fn(c_int) as usize;
        unsafe {
            signal(SIGINT, h);
            signal(SIGTERM, h);
        }
    }

    pub fn set_rcvbuf(s: &std::net::UdpSocket, bytes: usize) -> Option<usize> {
        let fd = s.as_raw_fd();
        let v: c_int = bytes.min(c_int::MAX as usize) as c_int;
        unsafe {
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &v as *const c_int as *const c_void, 4);
            let mut got: c_int = 0;
            let mut len: u32 = 4;
            if getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &mut got as *mut c_int as *mut c_void, &mut len) == 0 {
                Some(got as usize)
            } else {
                None
            }
        }
    }
}

#[cfg(windows)]
mod imp {
    use super::INTERRUPTS;
    use std::os::windows::io::AsRawSocket;
    use std::sync::atomic::Ordering;

    type Handler = unsafe extern "system" fn(u32) -> i32;
    #[link(name = "kernel32")]
    extern "system" {
        fn SetConsoleCtrlHandler(h: Option<Handler>, add: i32) -> i32;
    }
    #[link(name = "ws2_32")]
    extern "system" {
        fn setsockopt(s: usize, level: i32, name: i32, val: *const u8, len: i32) -> i32;
        fn getsockopt(s: usize, level: i32, name: i32, val: *mut u8, len: *mut i32) -> i32;
    }
    const SOL_SOCKET: i32 = 0xFFFF;
    const SO_RCVBUF: i32 = 0x1002;

    unsafe extern "system" fn on_ctrl(ev: u32) -> i32 {
        if ev <= 2 {
            // CTRL_C_EVENT, CTRL_BREAK_EVENT, CTRL_CLOSE_EVENT
            INTERRUPTS.fetch_add(1, Ordering::SeqCst);
            1
        } else {
            0
        }
    }

    pub fn install() {
        unsafe {
            SetConsoleCtrlHandler(Some(on_ctrl), 1);
        }
    }

    pub fn set_rcvbuf(s: &std::net::UdpSocket, bytes: usize) -> Option<usize> {
        let h = s.as_raw_socket() as usize;
        let v: i32 = bytes.min(i32::MAX as usize) as i32;
        unsafe {
            setsockopt(h, SOL_SOCKET, SO_RCVBUF, &v as *const i32 as *const u8, 4);
            let mut got: i32 = 0;
            let mut len: i32 = 4;
            if getsockopt(h, SOL_SOCKET, SO_RCVBUF, &mut got as *mut i32 as *mut u8, &mut len) == 0 {
                Some(got as usize)
            } else {
                None
            }
        }
    }
}

#[cfg(not(any(unix, windows)))]
mod imp {
    pub fn install() {}
    pub fn set_rcvbuf(_s: &std::net::UdpSocket, _bytes: usize) -> Option<usize> {
        None
    }
}

/// Count Ctrl-C instead of dying (the caller polls `interrupts()`).
pub fn install_interrupt_handler() {
    imp::install();
}

/// Ask for a receive buffer of `bytes`; returns what the OS granted (Linux caps the request
/// at net.core.rmem_max and reports double the usable size).
pub fn set_rcvbuf(s: &UdpSocket, bytes: usize) -> Option<usize> {
    imp::set_rcvbuf(s, bytes)
}

/// Put a child in its own process group so the terminal's Ctrl-C reaches only us; we then
/// close its input and it finishes the file.
pub fn own_process_group(cmd: &mut std::process::Command) {
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
        cmd.creation_flags(CREATE_NEW_PROCESS_GROUP);
    }
    #[cfg(not(any(unix, windows)))]
    let _ = cmd;
}

/// An executable called `name` (or `name.exe` on Windows) in a PATH directory.
pub fn find_on_path(name: &str) -> Option<std::path::PathBuf> {
    let path = std::env::var_os("PATH")?;
    let names: Vec<String> = if cfg!(windows) { vec![format!("{}.exe", name)] } else { vec![name.to_string()] };
    for dir in std::env::split_paths(&path) {
        for n in &names {
            let p = dir.join(n);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}
