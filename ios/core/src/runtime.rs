//! Threading model: one Rust thread ("executor") owns the `Mux` and runs
//! `SimpleExecutor`. `ClientPane` methods spawn thread-local futures, so every
//! mux or pane call goes through `on_executor`, which runs the closure there
//! and blocks the calling thread (usually the iOS main thread) for the result.
//! Events are emitted on the executor thread (or the prompt thread).
use anyhow::{anyhow, bail, Context};
use config::keyassignment::SpawnTabDomain;
use config::{SshDomain, SshMultiplexing};
use mux::connui::{set_connection_ui_factory, ConnectionUI, ConnectionUIHandler};
use mux::domain::{Domain, DomainId, DomainState, SplitSource};
use mux::pane::{CachePolicy, Pane, PaneId};
use mux::tab::{SplitDirection, SplitRequest, TabId};
use mux::{Mux, MuxNotification};
use parking_lot::Mutex;
use promise::spawn::{spawn, spawn_into_main_thread, SimpleExecutor};
use serde_json::json;
use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{sync_channel, SyncSender};
use std::sync::{Arc, OnceLock};
use std::time::Duration;
use wezterm_client::domain::{ClientDomain, ClientDomainConfig};
use wezterm_client::pane::ClientPane;
use wezterm_term::TerminalSize;

pub type Emitter = Box<dyn Fn(&str) + Send + Sync>;

static EMITTER: OnceLock<Emitter> = OnceLock::new();
static STARTED: AtomicBool = AtomicBool::new(false);
/// The domain of the last `connect_domain`; Swift only knows remote pane ids.
static DOMAIN: Mutex<Option<DomainId>> = Mutex::new(None);
/// Makes sure one lost connection gives one `disconnected`, not one per pane.
static CONNECTED: AtomicBool = AtomicBool::new(false);
/// SSH output since the last prompt; it holds the host key fingerprint.
static COLLECTED: Mutex<String> = Mutex::new(String::new());
static PROMPTS: Mutex<Option<HashMap<u64, SyncSender<Option<String>>>>> = Mutex::new(None);
static NEXT_PROMPT: AtomicU64 = AtomicU64::new(1);
/// Set while an attach runs. iOS calls wt_check_connection on every
/// foreground, which can come during a slow first SSH attach.
static ATTACHING: AtomicBool = AtomicBool::new(false);

/// Owns ATTACHING. Dropping it clears the flag on success, error, panic, or
/// when the closure that holds it never runs.
struct AttachGuard;

impl AttachGuard {
    fn acquire() -> Option<Self> {
        ATTACHING
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .ok()
            .map(|_| AttachGuard)
    }
}

impl Drop for AttachGuard {
    fn drop(&mut self) {
        ATTACHING.store(false, Ordering::SeqCst);
    }
}

const GETTER_TIMEOUT: Duration = Duration::from_secs(5);
const PING_TIMEOUT: Duration = Duration::from_secs(3);

fn emit(event: serde_json::Value) {
    if let Some(emit) = EMITTER.get() {
        emit(&event.to_string());
    }
}

pub fn start(config_dir: &Path, emitter: Emitter) -> anyhow::Result<()> {
    if STARTED.swap(true, Ordering::SeqCst) {
        bail!("wt_start was already called");
    }
    let file = config_dir.join("wezterm.lua");
    std::fs::write(&file, "return { color_scheme = 'catppuccin-mocha' }\n")?;
    std::env::set_var("WEZTERM_CONFIG_FILE", &file);
    EMITTER
        .set(emitter)
        .map_err(|_| anyhow!("emitter already set"))?;

    let (ready_tx, ready_rx) = sync_channel(1);
    std::thread::Builder::new()
        .name("wezterm-ios-executor".into())
        .spawn(move || {
            config::common_init(None, &[], false).ok();
            let executor = SimpleExecutor::new();
            // Created here so that this thread is the mux "main thread".
            let mux = Arc::new(Mux::new(None));
            Mux::set_mux(&mux);
            set_connection_ui_factory(Arc::new(|_| {
                ConnectionUI::new_with_handler(Arc::new(PromptHandler))
            }));
            mux.subscribe(on_notification);
            ready_tx.send(()).ok();
            loop {
                // A panicking task must not take the whole runtime down.
                match catch_unwind(AssertUnwindSafe(|| executor.tick())) {
                    Ok(Err(_)) => break, // the queue is gone; nothing can run anymore
                    _ => {}
                }
            }
        })?;
    ready_rx.recv().context("executor thread did not start")
}

/// Runs `f` on the executor thread and waits for the result. Calls from the
/// executor thread itself run directly, because waiting there would deadlock.
pub fn on_executor<R, F>(f: F) -> anyhow::Result<R>
where
    F: FnOnce() -> R + Send + 'static,
    R: Send + 'static,
{
    let mux = Mux::try_get().ok_or_else(|| anyhow!("wt_start was not called"))?;
    if mux.is_main_thread() {
        return catch_unwind(AssertUnwindSafe(f)).map_err(|_| anyhow!("panic in core"));
    }
    let (tx, rx) = sync_channel(1);
    spawn_into_main_thread(async move {
        tx.send(catch_unwind(AssertUnwindSafe(f))).ok();
    })
    .detach();
    rx.recv_timeout(GETTER_TIMEOUT)
        .context("executor did not answer")?
        .map_err(|_| anyhow!("panic in core"))
}

struct PromptHandler;

impl ConnectionUIHandler for PromptHandler {
    fn output(&self, text: String) {
        COLLECTED.lock().push_str(&text);
    }

    fn input(&self, prompt: String, echo: bool) -> anyhow::Result<String> {
        // A panic here would kill the UI thread silently and hang the connect.
        catch_unwind(AssertUnwindSafe(|| {
            let id = NEXT_PROMPT.fetch_add(1, Ordering::SeqCst);
            let (tx, rx) = sync_channel(1);
            PROMPTS
                .lock()
                .get_or_insert_with(HashMap::new)
                .insert(id, tx);
            let text = std::mem::take(&mut *COLLECTED.lock()) + &prompt;
            emit(json!({
                "kind": "prompt",
                "id": id,
                "text": text.replace("\r\n", "\n"),
                "echo": echo,
            }));
            match rx.recv() {
                Ok(Some(answer)) => Ok(answer),
                _ => Err(anyhow!("prompt cancelled")),
            }
        }))
        .unwrap_or_else(|_| Err(anyhow!("prompt handler panicked")))
    }
}

/// `None` cancels the prompt.
pub fn answer_prompt(id: u64, answer: Option<String>) -> anyhow::Result<()> {
    let tx = PROMPTS
        .lock()
        .as_mut()
        .and_then(|p| p.remove(&id))
        .ok_or_else(|| anyhow!("no prompt {}", id))?;
    tx.send(answer)
        .map_err(|_| anyhow!("prompt {} is gone", id))
}

fn on_notification(n: MuxNotification) -> bool {
    // Mux::notify calls subscribers while it holds mux locks (and the pane
    // table write lock for PaneRemoved). The Swift callback may call back into
    // wt_* functions, so emit later from a fresh executor task. Not `spawn`:
    // notify can also run on other threads.
    spawn_into_main_thread(async move { emit_notification(n) }).detach();
    true
}

fn emit_notification(n: MuxNotification) {
    match n {
        MuxNotification::PaneOutput(id) => {
            if let Some(remote) = Mux::get().get_pane(id).and_then(|p| remote_id(&p)) {
                emit(json!({"kind": "pane_output", "pane": remote}));
            }
        }
        MuxNotification::PaneRemoved(_) => {
            let detached = (*DOMAIN.lock())
                .and_then(|id| Mux::get().get_domain(id))
                .map_or(false, |d| d.state() == DomainState::Detached);
            if detached && CONNECTED.swap(false, Ordering::SeqCst) {
                emit(json!({"kind": "disconnected", "reason": "connection lost"}));
            }
            // After `disconnected`: the client must know the link is down before
            // it reads the (now empty) pane list, or it would leave the pane.
            emit(json!({"kind": "panes_changed"}));
        }
        MuxNotification::PaneAdded(_)
        | MuxNotification::WindowCreated(_)
        | MuxNotification::WindowRemoved(_)
        | MuxNotification::WindowWorkspaceChanged(_)
        | MuxNotification::TabTitleChanged { .. }
        | MuxNotification::TabAddedToWindow { .. } => emit(json!({"kind": "panes_changed"})),
        _ => {}
    }
}

fn remote_id(pane: &Arc<dyn Pane>) -> Option<PaneId> {
    pane.downcast_ref::<ClientPane>()
        .map(|p| p.remote_pane_id())
}

fn remote_tab_id(pane: &Arc<dyn Pane>) -> Option<TabId> {
    pane.downcast_ref::<ClientPane>().map(|p| p.remote_tab_id)
}

/// Adds the domain and attaches in the background; the result is an event.
/// Fails if a connect is already in progress.
pub fn connect_domain(config: ClientDomainConfig) -> anyhow::Result<()> {
    let guard = AttachGuard::acquire().ok_or_else(|| anyhow!("a connect is in progress"))?;
    on_executor(move || {
        let mux = Mux::get();
        // Reconnecting with new settings: drop the panes of the old domain.
        // Copy the id out first: detach notifies PaneRemoved, whose handler
        // locks DOMAIN again (an `if let` would keep the guard alive).
        let old = *DOMAIN.lock();
        if let Some(old) = old.and_then(|id| mux.get_domain(id)) {
            old.detach().ok();
        }
        let domain: Arc<dyn Domain> = Arc::new(ClientDomain::new(config));
        mux.add_domain(&domain);
        *DOMAIN.lock() = Some(domain.domain_id());
        attach(domain, guard);
    })
}

fn attach(domain: Arc<dyn Domain>, guard: AttachGuard) {
    COLLECTED.lock().clear();
    spawn(async move {
        let result = domain.attach(None).await;
        // Cleared before the event, so Swift may react with a new call.
        drop(guard);
        match result {
            Ok(()) => {
                CONNECTED.store(true, Ordering::SeqCst);
                emit(json!({"kind": "connected"}));
            }
            Err(e) => emit(json!({"kind": "error", "message": format!("{:#}", e)})),
        }
    })
    .detach();
}

pub fn connect_ssh(
    host: &str,
    port: u16,
    user: &str,
    key_path: &str,
    known_hosts_path: &str,
    remote_wezterm_path: &str,
) -> anyhow::Result<()> {
    let ssh = SshDomain {
        name: "mac".to_string(),
        remote_address: format!("{}:{}", host, port),
        username: Some(user.to_string()),
        multiplexing: SshMultiplexing::WezTerm,
        remote_wezterm_path: Some(remote_wezterm_path.to_string()),
        override_proxy_command: Some(format!(
            "{} cli --prefer-mux --no-auto-start proxy",
            remote_wezterm_path
        )),
        timeout: Duration::from_secs(10),
        no_agent_auth: true,
        ssh_option: HashMap::from([
            ("identityfile".to_string(), key_path.to_string()),
            (
                "userknownhostsfile".to_string(),
                known_hosts_path.to_string(),
            ),
        ]),
        ..Default::default()
    };
    connect_domain(ClientDomainConfig::Ssh(ssh))
}

/// Pings the server; if it does not answer in time, detaches and attaches
/// again. Blocks up to 3 s, so it must not run on the executor thread.
/// Does nothing while an attach is in progress.
pub fn check_connection() -> anyhow::Result<()> {
    if ATTACHING.load(Ordering::SeqCst) {
        return Ok(());
    }
    let id = (*DOMAIN.lock()).ok_or_else(|| anyhow!("not connected"))?;
    let (tx, rx) = sync_channel(1);
    on_executor(move || {
        spawn(async move {
            let result = async {
                let inner = ClientDomain::get_client_inner_for_domain(id)?;
                inner.client.ping().await
            }
            .await;
            tx.send(result.is_ok()).ok();
        })
        .detach();
    })?;
    if rx.recv_timeout(PING_TIMEOUT).unwrap_or(false) {
        return Ok(());
    }
    // An attach may have started while we pinged.
    let guard = match AttachGuard::acquire() {
        Some(guard) => guard,
        None => return Ok(()),
    };
    on_executor(move || {
        if let Some(domain) = Mux::get().get_domain(id) {
            domain.detach().ok();
            attach(domain, guard);
        }
    })?;
    bail!("connection lost; reconnecting")
}

fn local_pane(remote: PaneId) -> Option<Arc<dyn Pane>> {
    let mux = Mux::get();
    let domain = mux.get_domain((*DOMAIN.lock())?)?;
    let local = domain
        .downcast_ref::<ClientDomain>()?
        .remote_to_local_pane_id(remote)?;
    mux.get_pane(local)
}

/// Runs `f` with the local pane for a remote pane id, on the executor.
pub fn with_pane<R, F>(remote: PaneId, f: F) -> anyhow::Result<R>
where
    F: FnOnce(&dyn Pane) -> anyhow::Result<R> + Send + 'static,
    R: Send + 'static,
{
    on_executor(move || {
        let pane = local_pane(remote).ok_or_else(|| anyhow!("no pane {}", remote))?;
        f(&*pane)
    })?
}

/// Tells Swift which pane to show after a split or a new tab.
fn emit_pane_spawned(pane: &Arc<dyn Pane>) {
    if let (Some(pane), Some(tab)) = (remote_id(pane), remote_tab_id(pane)) {
        emit(json!({"kind": "pane_spawned", "pane": pane, "tab": tab}));
    }
}

/// Splits the pane; the new pane goes to the right. The result is a
/// `pane_spawned` event.
pub fn split_pane(remote: PaneId) -> anyhow::Result<()> {
    on_executor(move || {
        let local = local_pane(remote)
            .ok_or_else(|| anyhow!("no pane {}", remote))?
            .pane_id();
        spawn(async move {
            let request = SplitRequest {
                direction: SplitDirection::Horizontal,
                ..Default::default()
            };
            let source = SplitSource::Spawn {
                command: None,
                command_dir: None,
            };
            let result = Mux::get()
                .split_pane(local, request, source, SpawnTabDomain::CurrentPaneDomain)
                .await;
            // shortcut: a failed split is silent on the phone; add an event if users miss it.
            if let Ok((pane, _)) = result {
                emit_pane_spawned(&pane);
            }
        })
        .detach();
        Ok(())
    })?
}

/// Opens a tab in the workspace's first window (the list order), in the cwd
/// of that window's active pane. The result is a `pane_spawned` event.
pub fn spawn_tab(workspace: String) -> anyhow::Result<()> {
    on_executor(move || {
        let mux = Mux::get();
        let mut window_ids = mux.iter_windows();
        window_ids.sort();
        let window_id = window_ids
            .into_iter()
            .find(|id| {
                mux.get_window(*id)
                    .map_or(false, |w| w.get_workspace() == workspace)
            })
            .ok_or_else(|| anyhow!("no window in workspace {}", workspace))?;
        let current = mux
            .get_active_tab_for_window(window_id)
            .and_then(|tab| tab.get_active_pane())
            .map(|pane| pane.pane_id());
        spawn(async move {
            // The size is unused: an existing window gives the tab its size.
            let result = Mux::get()
                .spawn_tab_or_window(
                    Some(window_id),
                    SpawnTabDomain::CurrentPaneDomain,
                    None,
                    None,
                    TerminalSize::default(),
                    current,
                    workspace,
                    None,
                )
                .await;
            // shortcut: a failed spawn is silent on the phone, as for splits.
            if let Ok((_, pane, _)) = result {
                emit_pane_spawned(&pane);
            }
        })
        .detach();
        Ok(())
    })?
}

/// JSON list of panes, in window id order so that the list is stable.
pub fn list_panes() -> anyhow::Result<String> {
    on_executor(|| {
        let mux = Mux::get();
        let mut window_ids = mux.iter_windows();
        window_ids.sort();
        let mut out = vec![];
        for window_id in window_ids {
            let window = match mux.get_window(window_id) {
                Some(w) => w,
                None => continue,
            };
            for tab in window.iter_tabs() {
                for pos in tab.iter_panes() {
                    if let (Some(remote), Some(tab)) =
                        (remote_id(&pos.pane), remote_tab_id(&pos.pane))
                    {
                        out.push(json!({
                            "pane": remote,
                            "workspace": window.get_workspace(),
                            "tab": tab,
                            "title": pos.pane.get_title(),
                            // shortcut: URL path stays percent-encoded; decode if Swift shows %20.
                            "cwd": pos.pane
                                .get_current_working_dir(CachePolicy::AllowStale)
                                .map(|u| u.path().to_string()),
                        }));
                    }
                }
            }
        }
        serde_json::Value::Array(out).to_string()
    })
}

#[cfg(test)]
mod test {
    use super::*;

    #[test]
    fn attach_guard_allows_one_attach_and_clears_on_drop_and_panic() {
        let guard = AttachGuard::acquire().expect("first attach");
        assert!(
            AttachGuard::acquire().is_none(),
            "second attach while one runs"
        );
        drop(guard);
        let guard = AttachGuard::acquire().expect("attach after success/failure");
        let result = catch_unwind(AssertUnwindSafe(move || {
            let _guard = guard;
            panic!("attach panicked");
        }));
        assert!(result.is_err());
        assert!(AttachGuard::acquire().is_some(), "attach after a panic");
    }
}
