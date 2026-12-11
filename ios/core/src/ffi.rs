//! The C interface (see include/wezterm_ios.h). Every function catches panics
//! so that none unwinds into Swift; errors become -1 or NULL.
use crate::keys::{generate_key, map_key};
use crate::runtime;
use crate::snapshot::snapshot;
use anyhow::anyhow;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use wezterm_term::{KeyCode, KeyModifiers, MouseButton, MouseEvent, MouseEventKind, TerminalSize};

pub type WtEventCb = extern "C" fn(json: *const c_char, ctx: *mut c_void);

fn status(f: impl FnOnce() -> anyhow::Result<()>) -> i32 {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(())) => 0,
        _ => -1,
    }
}

fn string(f: impl FnOnce() -> anyhow::Result<String>) -> *mut c_char {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(s)) => CString::new(s).map_or(std::ptr::null_mut(), CString::into_raw),
        _ => std::ptr::null_mut(),
    }
}

fn str_arg<'a>(p: *const c_char) -> anyhow::Result<&'a str> {
    if p.is_null() {
        return Err(anyhow!("NULL string argument"));
    }
    Ok(unsafe { CStr::from_ptr(p) }.to_str()?)
}

/// Lets the Swift context pointer cross to the Rust threads that emit events.
struct Callback {
    cb: WtEventCb,
    ctx: *mut c_void,
}
unsafe impl Send for Callback {}
unsafe impl Sync for Callback {}

#[no_mangle]
pub extern "C" fn wt_start(
    config_dir: *const c_char,
    cb: Option<WtEventCb>,
    ctx: *mut c_void,
) -> i32 {
    status(|| {
        let callback = Callback {
            cb: cb.ok_or_else(|| anyhow!("NULL callback"))?,
            ctx,
        };
        runtime::start(
            Path::new(str_arg(config_dir)?),
            Box::new(move |json| {
                // serde_json escapes NUL, so this cannot fail.
                if let Ok(json) = CString::new(json) {
                    (callback.cb)(json.as_ptr(), callback.ctx);
                }
            }),
        )
    })
}

#[no_mangle]
pub extern "C" fn wt_generate_key(private_key_path: *const c_char) -> *mut c_char {
    string(|| generate_key(Path::new(str_arg(private_key_path)?)))
}

#[no_mangle]
pub extern "C" fn wt_connect(
    host: *const c_char,
    port: u16,
    user: *const c_char,
    key_path: *const c_char,
    known_hosts_path: *const c_char,
    remote_wezterm_path: *const c_char,
) -> i32 {
    status(|| {
        runtime::connect_ssh(
            str_arg(host)?,
            port,
            str_arg(user)?,
            str_arg(key_path)?,
            str_arg(known_hosts_path)?,
            str_arg(remote_wezterm_path)?,
        )
    })
}

#[no_mangle]
pub extern "C" fn wt_check_connection() -> i32 {
    status(runtime::check_connection)
}

#[no_mangle]
pub extern "C" fn wt_answer_prompt(prompt_id: u64, text: *const c_char) -> i32 {
    status(|| runtime::answer_prompt(prompt_id, Some(str_arg(text)?.to_string())))
}

#[no_mangle]
pub extern "C" fn wt_cancel_prompt(prompt_id: u64) -> i32 {
    status(|| runtime::answer_prompt(prompt_id, None))
}

#[no_mangle]
pub extern "C" fn wt_list_panes() -> *mut c_char {
    string(runtime::list_panes)
}

#[no_mangle]
pub extern "C" fn wt_split_pane(pane: u64) -> i32 {
    status(|| runtime::split_pane(pane as _))
}

#[no_mangle]
pub extern "C" fn wt_spawn_tab(workspace: *const c_char) -> i32 {
    status(|| runtime::spawn_tab(str_arg(workspace)?.to_string()))
}

#[no_mangle]
pub extern "C" fn wt_pane_snapshot(pane: u64, top: i64, rows: u32) -> *mut c_char {
    string(|| {
        let top = if top < 0 { None } else { Some(top) };
        runtime::with_pane(pane as _, move |p| {
            Ok(serde_json::to_string(&snapshot(p, top, rows as usize))?)
        })
    })
}

#[no_mangle]
pub extern "C" fn wt_pane_resize(pane: u64, cols: u32, rows: u32, px_w: u32, px_h: u32) -> i32 {
    status(|| {
        runtime::with_pane(pane as _, move |p| {
            p.resize(TerminalSize {
                rows: rows as usize,
                cols: cols as usize,
                pixel_width: px_w as usize,
                pixel_height: px_h as usize,
                ..Default::default()
            })
        })
    })
}

#[no_mangle]
pub extern "C" fn wt_pane_key(pane: u64, key: u32, codepoint: u32, mods: u32) -> i32 {
    status(|| {
        let (key, mods) = map_key(key, codepoint, mods)?;
        runtime::with_pane(pane as _, move |p| p.key_down(key, mods))
    })
}

#[no_mangle]
pub extern "C" fn wt_pane_text(pane: u64, utf8: *const c_char) -> i32 {
    status(|| {
        let text = str_arg(utf8)?.to_string();
        runtime::with_pane(pane as _, move |p| {
            for c in text.chars() {
                p.key_down(KeyCode::Char(c), KeyModifiers::NONE)?;
            }
            Ok(())
        })
    })
}

#[no_mangle]
pub extern "C" fn wt_pane_paste(pane: u64, utf8: *const c_char) -> i32 {
    status(|| {
        let text = str_arg(utf8)?.to_string();
        runtime::with_pane(pane as _, move |p| p.send_paste(&text))
    })
}

#[no_mangle]
pub extern "C" fn wt_pane_wheel(pane: u64, lines: i32, col: u32, row: u32) -> i32 {
    status(|| {
        let n = lines.unsigned_abs() as usize;
        let button = if lines > 0 {
            MouseButton::WheelUp(n)
        } else {
            MouseButton::WheelDown(n)
        };
        runtime::with_pane(pane as _, move |p| {
            if n == 0 {
                return Ok(());
            }
            p.mouse_event(MouseEvent {
                kind: MouseEventKind::Press,
                x: col as usize,
                y: row as i64,
                x_pixel_offset: 0,
                y_pixel_offset: 0,
                button,
                modifiers: KeyModifiers::NONE,
            })
        })
    })
}

#[no_mangle]
pub extern "C" fn wt_free_string(s: *mut c_char) {
    if !s.is_null() {
        let _ = catch_unwind(|| drop(unsafe { CString::from_raw(s) }));
    }
}
