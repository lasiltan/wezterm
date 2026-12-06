# WezTerm iOS Client Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An iPhone app that lists the panes of the Mac's `wezterm-mux-server`, opens one full screen, and lets the user work in it as on the Mac.

**Architecture:** A Rust static library (`ios/core`, crate `wezterm-ios-core`) wraps the existing `wezterm-client` (SSH multiplexing via `wezterm cli --prefer-mux --no-auto-start proxy`) behind a small C interface that returns JSON. A SwiftUI app (`ios/WezTermPhone`) calls that interface and draws cell runs with Core Text.

**Tech Stack:** Rust (workspace crates `wezterm-client`, `mux`, `config`, `promise`, `libssh-rs-sys`), Swift 6 / SwiftUI / Core Text, XcodeGen (`/opt/homebrew/bin/xcodegen`), Xcode 27.2.

**Spec:** `docs/superpowers/specs/2026-12-06-wezterm-ios-client-design.md`

## Global Constraints

- Do not commit. The user reviews and commits each task. Leave changes in the working tree.
- Keep the existing uncommitted iOS changes in `async_ossl/Cargo.toml`, `config/src/config.rs`, `Cargo.toml`, `Cargo.lock`.
- Rust targets: `aarch64-apple-ios`, `aarch64-apple-ios-sim`. Cargo is at `~/.cargo/bin/cargo` (not in the default `PATH`; prefix commands with `export PATH="$HOME/.cargo/bin:$PATH";`).
- Codec version must match the Mac: build the Mac app and the iOS core from the same commit (`codec::CODEC_VERSION` = 46).
- Proxy command on the Mac: `<remote_wezterm_path> cli --prefer-mux --no-auto-start proxy`. Default `remote_wezterm_path`: `/Applications/WezTerm.app/Contents/MacOS/wezterm`.
- Color scheme: `catppuccin-mocha`. Fonts: `assets/fonts/JetBrainsMono-{Regular,Bold,Italic,BoldItalic}.ttf` + `assets/fonts/SymbolsNerdFontMono-Regular.ttf` fallback. Default font size 13 pt.
- SSH key: Ed25519, file in the app container with `NSFileProtectionComplete`.
- Every `extern "C"` function wraps its body in `std::panic::catch_unwind`; a panic returns the error value, never unwinds into Swift.
- Swift identifies panes by **remote** pane id (`u64`) only.
- Non-goals (do not build): creating/splitting/closing panes, split layouts on phone, Mac-size mode, restoring Mac sizes, images, ligatures, selection/copy, OSC 52, mouse reporting other than wheel, Tailscale code, App Store work.

## Review Focus

1. Wide characters and Nerd Font prompt glyphs: a double-width cell must take 2 columns and its continuation cell must add nothing. Test in Task 3 (`snapshot_wide_cell_takes_two_columns`).
2. Scrolling above already-fetched scrollback: rows not yet fetched must render blank, not crash, and a later `pane_output` event must redraw. Test in Task 3 (`snapshot_clamps_range_to_scrollback`).
3. Pane closed on the Mac while open on the phone: snapshot of an unknown pane returns null; the app goes back to the list. Test in Task 4 (`snapshot_unknown_pane_is_null`), behavior in Task 8.
4. Mac not reachable or no server running: connect ends with an `error` event within the SSH timeout (set 10 s), never hangs. Test in Task 4 (`connect_without_server_reports_error`).
5. Rotation and keyboard show/hide: resize is sent only when cols/rows change; resize of an unknown pane returns an error code, not a panic. Test in Task 4 (`resize_unknown_pane_returns_error`), behavior in Task 8.

---

### Task 1: Move the patched `termios` into the repo

**Files:**
- Create: `deps/termios/` (copy of `../termios-ios`, without `target/`)
- Modify: `Cargo.toml` (`[patch.crates-io]`: `termios = { path = "deps/termios" }`)

**Interfaces:** Produces: the same `termios` 0.3.3 API; nothing else changes.

- [ ] **Step 1:** Copy `../termios-ios` to `deps/termios` (keep `LICENSE`, `Cargo.toml`, `src/`; drop `Cargo.toml.orig`).
- [ ] **Step 2:** Point the `[patch.crates-io]` `termios` entry at `deps/termios`.
- [ ] **Step 3: Verify**

Run: `cargo build --target aarch64-apple-ios -p codec -p wezterm-client && cargo build --target aarch64-apple-ios-sim -p wezterm-client && cargo build -p wezterm-gui`
Expected: all three finish without errors (the two `termios` warnings about `mem::uninitialized` are upstream and allowed).

---

### Task 2: `ConnectionUI` with a prompt handler and a factory override

**Files:**
- Modify: `mux/src/connui.rs`

**Interfaces:**
- Produces:
  - `pub trait ConnectionUIHandler: Send + Sync + 'static { fn output(&self, text: String); fn input(&self, prompt: String, echo: bool) -> anyhow::Result<String>; }`
  - `impl ConnectionUI { pub fn new_with_handler(handler: Arc<dyn ConnectionUIHandler>) -> Self }` — like `new_headless`: a thread reads `UIRequest`s; `Output(changes)` → `handler.output(text)` where text is the concatenation of every `Change::Text` in `changes`; `Input{prompt, echo, respond}` → `respond.result(handler.input(prompt, echo))`; `Sleep` → sleep then `Ok(())`; `Close` → end.
  - `pub fn set_connection_ui_factory(f: Arc<dyn Fn(ConnectionUIParams) -> ConnectionUI + Send + Sync>)` — global (e.g. `OnceLock`/`Mutex<Option<…>>`). When set, `ConnectionUI::with_params` returns `f(params)` instead of opening a termwiz tab. This covers `ClientDomain::attach` (`wezterm-client/src/domain.rs:941`), `reattach`, and the reconnect at `wezterm-client/src/client.rs:1075` without touching them.

- [ ] **Step 1: Write the failing tests** (in `#[cfg(test)] mod test` at the end of `connui.rs`)

```rust
#[test]
fn handler_receives_output_and_answers_input() {
    // handler records output text, answers input with "yes" when prompt == "Enter [y/n]> " and echo == true
    let ui = ConnectionUI::new_with_handler(handler.clone());
    ui.output_str("host key SHA256:abc\n");
    assert_eq!(ui.input("Enter [y/n]> ").unwrap(), "yes");
    assert!(handler.outputs().join("").contains("host key SHA256:abc"));
}

#[test]
fn handler_error_is_returned_from_password() {
    // handler.input returns Err(anyhow!("cancelled"))
    assert!(ui.password("Password: ").is_err());
}

#[test]
fn factory_overrides_with_params() {
    set_connection_ui_factory(Arc::new(move |_| ConnectionUI::new_with_handler(h.clone())));
    let ui = ConnectionUI::with_params(Default::default());
    assert_eq!(ui.input("q").unwrap(), "yes");
}
```

- [ ] **Step 2:** Run `cargo test -p mux connui` → FAIL (`new_with_handler` not found).
- [ ] **Step 3:** Implement the interfaces above.
- [ ] **Step 4:** Run `cargo test -p mux connui` → PASS. Run `cargo build -p wezterm-gui` → builds (no behavior change when no factory is set).

---

### Task 3: Core crate and the snapshot builder

**Files:**
- Create: `ios/core/Cargo.toml` (`name = "wezterm-ios-core"`, `crate-type = ["staticlib", "rlib"]`; deps: `wezterm-client`, `mux`, `config`, `promise`, `codec`, `termwiz`, `wezterm-term`, `wezterm-surface`, `wezterm-cell`, `libssh-rs-sys`, `serde`, `serde_json`, `anyhow`, `log`, `smol`, `url` — all as `workspace = true` where the workspace defines them)
- Create: `ios/core/src/lib.rs` (module list only), `ios/core/src/snapshot.rs`
- Modify: root `Cargo.toml` `members` (add `"ios/core"`)

**Interfaces:**
- Produces (in `snapshot.rs`, all `serde::Serialize`):
  - `pub struct Run { pub t: String, pub fg: u32, pub bg: u32, pub f: u8 }` — colors `0xRRGGBBAA`; flags `BOLD=1, ITALIC=2, UNDERLINE=4, STRIKE=8, WIDE=16, DIM=32`.
  - `pub struct Row { pub runs: Vec<Run> }`
  - `pub struct Cursor { pub x: usize, pub y: i64, pub shape: &'static str /* "block"|"bar"|"underline" */, pub visible: bool }`
  - `pub struct Snapshot { pub top: i64, pub rows: Vec<Row>, pub cursor: Cursor, pub cols: usize, pub viewport_rows: usize, pub scrollback_top: i64, pub physical_top: i64, pub alt_screen: bool }`
  - `pub fn build_rows(lines: &[Line], palette: &ColorPalette, reverse_video: bool) -> Vec<Row>` — adjacent cells with equal (fg, bg, flags) merge into one run; a wide cell sets `WIDE` and its continuation cell adds no text; per-cell `reverse` XOR `reverse_video` swaps fg/bg; colors via `palette.resolve_fg/resolve_bg` (`term/src/color.rs:72,80`); `Intensity::Half` → `DIM`, `Intensity::Bold` → `BOLD`.
  - `pub fn snapshot(pane: &dyn Pane, top: Option<i64>, rows: usize) -> Snapshot` — `top = None` means the live viewport (`physical_top`); the requested range is clamped to `[scrollback_top, physical_top + viewport_rows)`; uses `pane.get_lines`, `get_dimensions`, `get_cursor_position`, `palette`, `is_alt_screen_active`.

- [ ] **Step 1: Write the failing tests** (`ios/core/src/snapshot.rs`, build `Line`s from strings with styled `CellAttributes`)

```rust
#[test] fn snapshot_merges_equal_style_runs()      // "ab" same style → 1 run "ab"
#[test] fn snapshot_splits_on_color_change()       // "a"(red) "b"(blue) → 2 runs, fg 0xRR.. matches palette
#[test] fn snapshot_default_colors_resolve_from_palette() // default fg/bg == palette.foreground/background as u32
#[test] fn snapshot_reverse_swaps_colors()         // reverse attr → fg==palette bg, bg==palette fg; with reverse_video=true it swaps back
#[test] fn snapshot_wide_cell_takes_two_columns()  // "界x" → run text "界x", the 界 run has WIDE, total cols counted = 3
#[test] fn snapshot_clamps_range_to_scrollback()   // test Pane impl with scrollback_top=0: snapshot(top=Some(-50), rows=10).top == 0, rows.len()==10
```

Use a minimal test `Pane` (or call `build_rows` directly for the first five tests; only the last needs a `Pane`).

- [ ] **Step 2:** `cargo test -p wezterm-ios-core snapshot` → FAIL (types missing).
- [ ] **Step 3:** Implement `snapshot.rs`.
- [ ] **Step 4:** `cargo test -p wezterm-ios-core snapshot` → PASS; `cargo build --target aarch64-apple-ios -p wezterm-ios-core` → builds.

---

### Task 4: Runtime, connection and the C interface

**Files:**
- Create: `ios/core/src/runtime.rs` (executor thread, mux, events), `ios/core/src/ffi.rs` (all `extern "C"`), `ios/core/src/keys.rs` (key mapping, key generation), `ios/core/include/wezterm_ios.h`
- Test: `ios/core/tests/local_mux.rs`

**Interfaces:**
- Consumes: Task 2 `ConnectionUIHandler`, `set_connection_ui_factory`; Task 3 `snapshot`.
- Produces (C header `wezterm_ios.h`; every string returned is freed with `wt_free_string`; every `int32_t` is `0` on success, `-1` on error):

```c
typedef void (*wt_event_cb)(const char *json, void *ctx);
int32_t wt_start(const char *config_dir, wt_event_cb cb, void *ctx);
char   *wt_generate_key(const char *private_key_path);   // returns "ssh-ed25519 AAAA… wezterm-phone" or NULL
int32_t wt_connect(const char *host, uint16_t port, const char *user,
                   const char *key_path, const char *known_hosts_path,
                   const char *remote_wezterm_path);
int32_t wt_check_connection(void);                       // ping (3 s); on failure detach + attach again
int32_t wt_answer_prompt(uint64_t prompt_id, const char *text);
int32_t wt_cancel_prompt(uint64_t prompt_id);
char   *wt_list_panes(void);   // JSON [{"pane":u64,"workspace":str,"tab":usize,"title":str,"cwd":str|null}]
char   *wt_pane_snapshot(uint64_t pane, int64_t top, uint32_t rows); // top < 0 → live viewport; unknown pane → NULL
int32_t wt_pane_resize(uint64_t pane, uint32_t cols, uint32_t rows, uint32_t px_w, uint32_t px_h);
int32_t wt_pane_key(uint64_t pane, uint32_t key, uint32_t codepoint, uint32_t mods);
int32_t wt_pane_text(uint64_t pane, const char *utf8);   // each char → key_down(KeyCode::Char(c), NONE)
int32_t wt_pane_paste(uint64_t pane, const char *utf8);  // Pane::send_paste
int32_t wt_pane_wheel(uint64_t pane, int32_t lines, uint32_t col, uint32_t row); // >0 up, <0 down → MouseEvent wheel
void    wt_free_string(char *s);
```

  - Key codes: `CHAR=0` (uses `codepoint`), `ENTER=1, BACKSPACE=2, TAB=3, ESCAPE=4, UP=5, DOWN=6, LEFT=7, RIGHT=8, HOME=9, END=10, PAGE_UP=11, PAGE_DOWN=12`, `F1..F12 = 21..32`. Mods: `SHIFT=1, ALT=2, CTRL=4, SUPER=8`. Mapped in `keys.rs` to `termwiz::input::KeyCode` / `KeyModifiers`.
  - Events (JSON passed to `cb`, called on the Rust thread): `{"kind":"connected"}`, `{"kind":"disconnected","reason":str}`, `{"kind":"error","message":str}`, `{"kind":"prompt","id":u64,"text":str,"echo":bool}` (`text` = output collected since the last prompt + the prompt line, so the host key fingerprint is included), `{"kind":"panes_changed"}` (on `PaneAdded`, `PaneRemoved`, `WindowCreated`, `WindowRemoved`, `WindowWorkspaceChanged`, `TabTitleChanged`, `TabAddedToWindow`), `{"kind":"pane_output","pane":u64}` (remote id, from `PaneOutput`).
  - `wt_start`: writes `<config_dir>/wezterm.lua` = `return { color_scheme = 'catppuccin-mocha' }`, sets `WEZTERM_CONFIG_FILE`, starts one thread that creates `SimpleExecutor`, `Mux::new(None)`, `Mux::set_mux`, installs the Task 2 factory (handler sends `prompt` events and blocks on a channel until `wt_answer_prompt`/`wt_cancel_prompt`), subscribes to mux notifications, then runs the executor loop. A second call returns `-1`.
  - `wt_connect`: builds `SshDomain { name: "mac", remote_address: "host:port", username, multiplexing: WezTerm, remote_wezterm_path, override_proxy_command: Some("<path> cli --prefer-mux --no-auto-start proxy"), timeout: 10 s, no_agent_auth: true, ssh_option: {"identityfile": key_path, "userknownhostsfile": known_hosts_path}, .. }`, wraps it in `ClientDomain::new(ClientDomainConfig::Ssh(..))`, `add_domain`, then `attach(None)` on the executor. Success → `connected`; error → `error` with the `{:#}` message. Internal helper `connect_domain(ClientDomainConfig)` is `pub` so the test can use a unix domain.
  - Disconnect detection: on `PaneRemoved`, if the domain state is `Detached`, send `disconnected`.
  - `wt_generate_key`: `libssh_rs_sys::ssh_pki_generate(SSH_KEYTYPE_ED25519, 0, ..)`, `ssh_pki_export_privkey_file(key, NULL, NULL, NULL, path)`, `ssh_pki_export_pubkey_base64`; returns `"ssh-ed25519 <base64> wezterm-phone"`; does not overwrite an existing file (returns the existing public key instead, read with `ssh_pki_import_privkey_file`).
  - If a getter must run on the executor thread (for example `Mux::get()` asserts), run it with `spawn_into_main_thread` + a blocking wait; otherwise call directly.

- [ ] **Step 1: Write the failing tests**

`ios/core/src/keys.rs`:
```rust
#[test] fn key_ctrl_c_maps()            // (CHAR,'c',CTRL) → (KeyCode::Char('c'), KeyModifiers::CTRL)
#[test] fn key_f5_maps()                // 25 → KeyCode::Function(5)
#[test] fn key_unknown_code_is_error()  // 99 → Err
#[test] fn generate_key_writes_openssh_file() // tempdir: returns string starting "ssh-ed25519 ", file starts "-----BEGIN OPENSSH PRIVATE KEY-----"; second call returns the same public key
```

`ios/core/tests/local_mux.rs` (marked `#[ignore]`; needs `cargo build -p wezterm-mux-server` first; uses `target/debug/wezterm-mux-server`, a temp socket path, and a temp server config with `default_prog = {'/bin/sh'}` and the same `unix_domains` socket path, passed via `serve_command = [server, "--config-file", cfg, "--daemonize"]`):
```rust
#[test] #[ignore] fn lists_panes_and_echoes_text()
    // wt_start; connect_domain(Unix{socket_path, serve_command,..}); wait for "connected" (10 s)
    // wt_list_panes → ≥1 pane; wt_pane_text(pane, "echo hello-wt\r")
    // poll wt_pane_snapshot(pane,-1,50) every 100 ms up to 5 s until a row's runs joined contain "hello-wt"
#[test] #[ignore] fn snapshot_unknown_pane_is_null()      // wt_pane_snapshot(999_999,-1,10) is NULL
#[test] #[ignore] fn resize_unknown_pane_returns_error()  // wt_pane_resize(999_999,40,20,0,0) == -1
#[test] #[ignore] fn connect_without_server_reports_error() // Unix domain, no_serve_automatically=true, missing socket → "error" event within 15 s
```
Run each ignored test in its own process (`--test-threads=1`), because `wt_start` is once per process; or start the runtime once in a shared `OnceLock` and run all four in one test binary.

- [ ] **Step 2:** `cargo test -p wezterm-ios-core keys` → FAIL.
- [ ] **Step 3:** Implement `keys.rs`, `runtime.rs`, `ffi.rs`, write `wezterm_ios.h` to match the signatures above.
- [ ] **Step 4:** `cargo test -p wezterm-ios-core` → PASS. `cargo build -p wezterm-mux-server && cargo test -p wezterm-ios-core --test local_mux -- --ignored --test-threads=1` → PASS.
- [ ] **Step 5:** `cargo build --target aarch64-apple-ios -p wezterm-ios-core && cargo build --target aarch64-apple-ios-sim -p wezterm-ios-core` → both build.

---

### Task 5: XCFramework build script

**Files:**
- Create: `ios/build-xcframework.sh`

**Interfaces:** Produces: `ios/build/WeztermCore.xcframework` (static lib `libwezterm_ios_core.a` per slice + `include/wezterm_ios.h` + `module.modulemap` with `module WeztermCore { header "wezterm_ios.h" export * }`).

- [ ] **Step 1:** Script: `set -euo pipefail`; `cargo build --release --target aarch64-apple-ios -p wezterm-ios-core`; same for `aarch64-apple-ios-sim`; `xcodebuild -create-xcframework -library <ios .a> -headers <dir> -library <sim .a> -headers <dir> -output ios/build/WeztermCore.xcframework` (remove the old output first).
- [ ] **Step 2: Verify:** `ios/build-xcframework.sh && ls ios/build/WeztermCore.xcframework` → shows `ios-arm64` and `ios-arm64-simulator` folders. Add `ios/build/` to `.gitignore`.

---

### Task 6: Xcode app shell, settings, connection and home list

**Files:**
- Create: `ios/WezTermPhone/project.yml` (XcodeGen: iOS 18 app target `WezTermPhone`, bundle id `local.wezterm.phone` (the user may change it to match their Apple developer team), links `../build/WeztermCore.xcframework`, `OTHER_LDFLAGS = -lc++ -framework Security -framework SystemConfiguration` as needed for the static lib, fonts from `../../assets/fonts/` listed as resources and in `UIAppFonts`; unit test target `WezTermPhoneTests`)
- Create: `ios/WezTermPhone/Sources/Core.swift` (Swift wrapper over the C API: `@MainActor final class Core: ObservableObject`), `Settings.swift` (`UserDefaults` for host, port 22, user, `remoteWeztermPath`, fontSize 13), `HomeView.swift`, `SettingsView.swift`, `PromptView.swift`, `App.swift`
- Create: `ios/WezTermPhone/Tests/CoreDecodingTests.swift`
- Add `ios/WezTermPhone/*.xcodeproj` to `.gitignore` (generated).

**Interfaces:**
- Consumes: Task 4 C API via `import WeztermCore`.
- Produces (`Core.swift`):
  - `struct PaneInfo: Decodable, Identifiable { let pane: UInt64; let workspace: String; let tab: Int; let title: String; let cwd: String?; var id: UInt64 { pane } }`
  - `struct Snapshot: Decodable` mirroring Task 3 (`Run { t, fg, bg, f }`, `Row`, `Cursor`, fields `top, rows, cursor, cols, viewport_rows, scrollback_top, physical_top, alt_screen`)
  - `enum CoreEvent: Decodable { case connected, disconnected(String), error(String), prompt(id: UInt64, text: String, echo: Bool), panesChanged, paneOutput(UInt64) }`
  - `Core` publishes `state: .idle | .connecting | .connected | .failed(String)`, `panes: [PaneInfo]`, `prompt: (id, text, echo)?`, and `paneOutput: PassthroughSubject<UInt64, Never>`; methods `start()`, `connect()`, `checkConnection()`, `answer(_:)`, `cancelPrompt()`, `snapshot(pane:top:rows:) -> Snapshot?`, `resize`, `key`, `text`, `paste`, `wheel`. The C callback decodes JSON and hops to the main actor.
  - Key file: `<Application Support>/ssh/id_ed25519` with `.completeFileProtection`; known hosts: `<Application Support>/ssh/known_hosts`; config dir: `<Application Support>/wezterm`.

- [ ] **Step 1: Write the failing tests** (`CoreDecodingTests.swift`)

```swift
func testDecodesPromptEvent()        // {"kind":"prompt","id":7,"text":"SHA256:x\nEnter [y/n]> ","echo":true} → .prompt(7, …, true)
func testDecodesPaneList()           // JSON array → PaneInfo, cwd null allowed
func testDecodesSnapshot()           // one row, one run, fg 0xff0000ff → Run.fg == 0xff0000ff
func testHomeGroupsPanesByWorkspaceInServerOrder() // [ws "b", ws "a", ws "b"] → groups ["b","a"], first group has 2 panes
```

- [ ] **Step 2:** `cd ios/WezTermPhone && xcodegen && xcodebuild test -scheme WezTermPhone -destination 'platform=iOS Simulator,name=iPhone 17'` → FAIL (types missing). (Use any installed simulator name from `xcrun simctl list devices available`.)
- [ ] **Step 3:** Implement. Screens:
  - `SettingsView`: host, port, user, Mac WezTerm path, font size; "Public key" text with a Copy button (from `wt_generate_key` on first launch); "Connect" button.
  - `PromptView`: sheet for a `prompt` event: shows `text`; if `echo` is false, a `SecureField`; host key prompts show "Trust" / "Cancel" buttons that answer `y` / cancel.
  - `HomeView`: header "Mac" + connection state + gear; sections per workspace (server order), rows "title — cwd"; tap → `PaneView` (Task 7; until then a placeholder). On `.failed(msg)` show `msg` and the line "Is WezTerm open on the Mac?".
- [ ] **Step 4:** Tests → PASS. Build and run on the simulator against the Mac (needs Task 9 setup, or the local mux from Task 4 test exposed over `ssh localhost`): the home list shows the Mac's workspaces and panes.

---

### Task 7: Pane screen: grid renderer, input, key bar, scrolling

**Files:**
- Create: `ios/WezTermPhone/Sources/TerminalView.swift` (UIKit `UIView` subclass conforming to `UIKeyInput`, wrapped by `UIViewRepresentable`), `GridRenderer.swift` (pure: snapshot + font → draw), `KeyBar.swift`, `PaneView.swift`
- Create: `ios/WezTermPhone/Tests/TerminalLogicTests.swift`

**Interfaces:**
- Consumes: Task 6 `Core`, `Snapshot`.
- Produces:
  - `struct CellMetrics { let width: CGFloat; let height: CGFloat; let ascent: CGFloat }` and `func cellMetrics(font: UIFont) -> CellMetrics` (width = advance of "M").
  - `func gridSize(view: CGSize, metrics: CellMetrics) -> (cols: Int, rows: Int)` (floor; minimum 10×4).
  - `enum KeyBarKey { case esc, tab, ctrl, left, up, down, right, char(Character) }`; bar: `esc tab ctrl ← ↑ ↓ → | ~ / -`.
  - `struct InputState { var ctrlArmed: Bool; mutating func translate(_ text: String) -> [(key: UInt32, codepoint: UInt32, mods: UInt32)]? }` — when `ctrlArmed`, the next single character becomes `(CHAR, c, CTRL)` and disarms; otherwise returns nil (caller sends text).

- [ ] **Step 1: Write the failing tests**

```swift
func testGridSizeFloorsAndHasMinimum()   // view 390×600, cell 8×16 → (48, 37); view 20×20 → (10, 4)
func testCtrlIsStickyForOneKey()         // arm; translate("c") → [(0, 99, 4)]; translate("d") → nil
func testCursorShapeDecodes()            // "bar" → .bar
```

- [ ] **Step 2:** `xcodebuild test …` → FAIL.
- [ ] **Step 3:** Implement:
  - Font: `JetBrainsMono-*` with a `UIFontDescriptor` cascade list containing `Symbols Nerd Font Mono`; size from settings.
  - Draw in `draw(_:)` with Core Text: per run, fill bg rect (cols × cell width; `WIDE` cells count 2), draw text at `x = startCol * width`, apply bold/italic font variants, underline/strike lines, `DIM` = 50 % alpha; draw cursor (block filled with inverted colors, bar 2 pt, underline 2 pt) when `visible`.
  - Size: on `layoutSubviews`, compute `gridSize`; call `core.resize` only when (cols, rows) changed.
  - Input: `UIKeyInput.insertText` → `InputState.translate` or `core.text`; "\n" → `ENTER`; `deleteBackward` → `BACKSPACE`. Hardware keys via `pressesBegan` (`UIKey`: arrows, Esc, Tab, F-keys, modifiers). Paste via `UIResponderStandardEditActions.paste` → `core.paste`. `autocorrectionType = .no`, `autocapitalizationType = .none`, `smartQuotesType = .no`, `smartDashesType = .no`.
  - Key bar as `inputAccessoryView`.
  - Redraw: subscribe to `core.paneOutput` for this pane; coalesce with `CADisplayLink` (max one snapshot + redraw per frame).
  - Scroll: pan gesture. If `snapshot.alt_screen` → `core.wheel` (1 line per cell height dragged). Else move local `top` within `[scrollback_top, physical_top]`; at the bottom use `top = -1` (live). Keep the view at the bottom on new output only if it was at the bottom.
  - Pane gone: if `snapshot` returns nil, or `panes` no longer contains the pane, pop back to `HomeView`.
  - Title bar: "‹ <workspace> · <title>".
- [ ] **Step 4:** Tests → PASS. On the simulator: open a zsh pane; prompt glyphs and catppuccin colors show; typing, up-arrow history, Ctrl-C, Tab completion work; `nvim` and `less` scroll with a swipe; rotating rewraps.

---

### Task 8: Reconnect on foreground

**Files:**
- Modify: `ios/WezTermPhone/Sources/App.swift`, `Core.swift`, `PaneView.swift`

**Interfaces:** Consumes: `wt_check_connection`, `disconnected` event.

- [ ] **Step 1: Write the failing test** (`CoreDecodingTests.swift`)

```swift
func testDisconnectedEventSetsConnectingAndKeepsOpenPane() // feed .disconnected("x") → state == .connecting, selected pane id unchanged
```

- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement: on `scenePhase == .active` call `core.checkConnection()`; on `disconnected` set `.connecting` and call it once; `PaneView` shows a "Connecting…" overlay over the last drawn content while not `.connected`; after reconnect it keeps the same remote pane id, or pops to home if that pane is gone.
- [ ] **Step 4:** Test → PASS. On the phone: open a pane, lock the phone for 2 minutes, unlock → the pane comes back without user action.

---

### Task 9: Mac setup and end-to-end check (manual, done with the user)

These steps change the user's Mac outside the repo. The implementer lists them and the user runs them; do not edit `~/.wezterm.lua` or system settings without the user's go-ahead.

- [ ] **Step 1:** Build and install the Mac app from the same commit: `cargo build --release -p wezterm -p wezterm-gui -p wezterm-mux-server` then copy the bundle template `assets/macos/WezTerm.app` to `/Applications/WezTerm.app` and put `wezterm`, `wezterm-gui`, `wezterm-mux-server` from `target/release/` into its `Contents/MacOS/` (the same layout `ci/deploy.sh:31` builds; skip its signing and zip steps). Quit and remove the 2024 release from `~/Downloads` use.
- [ ] **Step 2:** In `~/.wezterm.lua` add `config.unix_domains = { { name = 'unix' } }` and `config.default_gui_startup_args = { 'connect', 'unix' }`. Check the `devw.sh` workspace code (around line 34) still creates workspaces, now in the `unix` domain.
- [ ] **Step 3:** System Settings → General → Sharing → Remote Login on. Add the phone's public key (Settings screen → Copy) to `~/.ssh/authorized_keys`.
- [ ] **Step 4:** Verify from the Mac: `ssh localhost /Applications/WezTerm.app/Contents/MacOS/wezterm cli --prefer-mux --no-auto-start list` lists the GUI's panes.
- [ ] **Step 5:** On the phone: connect, trust the host key, open a workspace pane; run the Task 7 Step 4 checks plus: history substring search, zsh autosuggestion accept (→), and after quitting WezTerm on the Mac, the phone shows "Is WezTerm open on the Mac?".
