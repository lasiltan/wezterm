//! Runs the core against a real wezterm-mux-server over a unix socket.
//! Needs `cargo build -p wezterm-mux-server` first. Run with
//! `cargo test -p wezterm-ios-core --test local_mux -- --ignored --test-threads=1`.
use config::UnixDomain;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use wezterm_client::domain::ClientDomainConfig;
use wezterm_ios_core::ffi::*;
use wezterm_ios_core::runtime::connect_domain;

static EVENTS: Mutex<Vec<serde_json::Value>> = Mutex::new(Vec::new());

/// When not u64::MAX, the callback calls back into the core for this pane,
/// the way Swift might react to an event before it changes threads.
static REENTER_PANE: AtomicU64 = AtomicU64::new(u64::MAX);

extern "C" fn on_event(json: *const c_char, _ctx: *mut c_void) {
    let json = unsafe { CStr::from_ptr(json) }.to_str().unwrap();
    let event: serde_json::Value = serde_json::from_str(json).unwrap();
    let reenter = REENTER_PANE.load(Ordering::SeqCst);
    if reenter != u64::MAX && (event["kind"] == "panes_changed" || event["kind"] == "pane_output") {
        take_string(wt_list_panes());
        take_string(wt_pane_snapshot(reenter, -1, 10));
    }
    EVENTS.lock().unwrap().push(event);
}

/// wt_start is once per process, so all tests share one runtime and temp dir.
fn temp_dir() -> &'static Path {
    static DIR: OnceLock<tempfile::TempDir> = OnceLock::new();
    DIR.get_or_init(|| {
        let dir = tempfile::tempdir().unwrap();
        // The client and the server it spawns put pid files, logs and sockets
        // under $HOME; keep them away from the user's real WezTerm.
        std::env::set_var("HOME", dir.path());
        let config_dir = dir.path().join("app");
        std::fs::create_dir(&config_dir).unwrap();
        let config_dir = CString::new(config_dir.to_str().unwrap()).unwrap();
        assert_eq!(
            wt_start(config_dir.as_ptr(), Some(on_event), std::ptr::null_mut()),
            0
        );
        dir
    })
    .path()
}

fn wait_for_event(kind: &str, timeout: Duration) -> serde_json::Value {
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(e) = EVENTS.lock().unwrap().iter().find(|e| e["kind"] == kind) {
            return e.clone();
        }
        assert!(
            Instant::now() < deadline,
            "no {} event; got {:?}",
            kind,
            EVENTS.lock().unwrap()
        );
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn take_string(s: *mut c_char) -> Option<String> {
    if s.is_null() {
        return None;
    }
    let out = unsafe { CStr::from_ptr(s) }.to_str().unwrap().to_string();
    wt_free_string(s);
    Some(out)
}

/// Kills the daemonized server through its pid file, even if the test fails.
struct Server {
    pid_file: PathBuf,
}

impl Drop for Server {
    fn drop(&mut self) {
        if let Ok(pid) = std::fs::read_to_string(&self.pid_file) {
            std::process::Command::new("kill")
                .arg(pid.trim())
                .status()
                .ok();
        }
    }
}

/// A unix domain whose serve_command starts a mux server in the temp dir,
/// plus the guard that kills that server.
fn server_domain(name: &str) -> (UnixDomain, Server) {
    let dir = temp_dir();
    let server_bin = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/debug/wezterm-mux-server")
        .canonicalize()
        .expect("run `cargo build -p wezterm-mux-server` first");
    let socket = dir.join(format!("{}.sock", name));
    let pid_file = dir.join(format!("{}.pid", name));
    let log = dir.join(format!("{}.log", name));
    let server_config = dir.join(format!("{}.lua", name));
    std::fs::write(
        &server_config,
        format!(
            "return {{ default_prog = {{'/bin/sh'}}, \
             unix_domains = {{ {{ name = '{}', socket_path = '{}' }} }}, \
             daemon_options = {{ pid_file = '{}', stdout = '{}', stderr = '{}' }} }}",
            name,
            socket.display(),
            pid_file.display(),
            log.display(),
            log.display()
        ),
    )
    .unwrap();
    let domain = UnixDomain {
        name: name.to_string(),
        socket_path: Some(socket),
        serve_command: Some(vec![
            server_bin.to_str().unwrap().to_string(),
            "--config-file".to_string(),
            server_config.to_str().unwrap().to_string(),
            "--daemonize".to_string(),
        ]),
        ..Default::default()
    };
    (domain, Server { pid_file })
}

#[test]
#[ignore]
fn second_connect_while_attaching_is_rejected() {
    let (domain, _server) = server_domain("twice");
    EVENTS.lock().unwrap().clear();
    connect_domain(ClientDomainConfig::Unix(domain.clone())).unwrap();
    // The server is still starting, so the first attach is in progress.
    assert!(connect_domain(ClientDomainConfig::Unix(domain)).is_err());
    assert_eq!(wt_check_connection(), 0);
    wait_for_event("connected", Duration::from_secs(10));
    // A second attach would have finished by now and sent its own event.
    std::thread::sleep(Duration::from_secs(1));
    let connected = EVENTS
        .lock()
        .unwrap()
        .iter()
        .filter(|e| e["kind"] == "connected")
        .count();
    assert_eq!(connected, 1);
    let domains = mux::Mux::get()
        .iter_domains()
        .into_iter()
        .filter(|d| d.domain_name() == "twice")
        .count();
    assert_eq!(domains, 1);
}

#[test]
#[ignore]
fn lists_panes_and_echoes_text() {
    let (domain, _server) = server_domain("test");
    EVENTS.lock().unwrap().clear();
    connect_domain(ClientDomainConfig::Unix(domain)).unwrap();
    wait_for_event("connected", Duration::from_secs(10));

    let panes: serde_json::Value =
        serde_json::from_str(&take_string(wt_list_panes()).unwrap()).unwrap();
    let pane = panes[0]["pane"]
        .as_u64()
        .unwrap_or_else(|| panic!("no panes: {}", panes));

    let text = CString::new("echo hello-wt\r").unwrap();
    assert_eq!(wt_pane_text(pane, text.as_ptr()), 0);

    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let snap: serde_json::Value =
            serde_json::from_str(&take_string(wt_pane_snapshot(pane, -1, 50)).unwrap()).unwrap();
        let found = snap["rows"].as_array().unwrap().iter().any(|row| {
            let line: String = row["runs"]
                .as_array()
                .unwrap()
                .iter()
                .map(|run| run["t"].as_str().unwrap())
                .collect();
            // The typed command line also contains it; require the output line.
            line.trim_end() == "hello-wt"
        });
        if found {
            break;
        }
        assert!(Instant::now() < deadline, "no hello-wt in {}", snap);
        std::thread::sleep(Duration::from_millis(100));
    }
}

#[test]
#[ignore]
fn snapshot_unknown_pane_is_null() {
    temp_dir();
    assert!(wt_pane_snapshot(999_999, -1, 10).is_null());
}

#[test]
#[ignore]
fn resize_unknown_pane_returns_error() {
    temp_dir();
    assert_eq!(wt_pane_resize(999_999, 40, 20, 0, 0), -1);
}

#[test]
#[ignore]
fn connect_without_server_reports_error() {
    let dir = temp_dir();
    EVENTS.lock().unwrap().clear();
    connect_domain(ClientDomainConfig::Unix(UnixDomain {
        name: "missing".to_string(),
        socket_path: Some(dir.join("no-such-socket")),
        no_serve_automatically: true,
        ..Default::default()
    }))
    .unwrap();
    wait_for_event("error", Duration::from_secs(15));
}

#[test]
#[ignore]
fn callback_may_call_back_into_core() {
    let (domain, _server) = server_domain("reenter");
    EVENTS.lock().unwrap().clear();
    connect_domain(ClientDomainConfig::Unix(domain.clone())).unwrap();
    wait_for_event("connected", Duration::from_secs(10));
    let panes: serde_json::Value =
        serde_json::from_str(&take_string(wt_list_panes()).unwrap()).unwrap();
    let pane = panes[0]["pane"]
        .as_u64()
        .unwrap_or_else(|| panic!("no panes: {}", panes));

    REENTER_PANE.store(pane, Ordering::SeqCst);
    EVENTS.lock().unwrap().clear();
    // The shell prints (pane_output), then exits. The client prunes the dead
    // pane: the mux notifies PaneRemoved while it holds its pane table write
    // lock, and the callback then looks that pane up again.
    let text = CString::new("echo bye; exit\r").unwrap();
    assert_eq!(wt_pane_text(pane, text.as_ptr()), 0);
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        // A deadlocked executor never answers: on_executor times out -> NULL.
        let list = take_string(wt_list_panes()).expect("executor deadlocked");
        if !list.contains(&format!("\"pane\":{},", pane)) {
            break;
        }
        assert!(Instant::now() < deadline, "pane was not removed: {}", list);
        std::thread::sleep(Duration::from_millis(100));
    }
    REENTER_PANE.store(u64::MAX, Ordering::SeqCst);
}
