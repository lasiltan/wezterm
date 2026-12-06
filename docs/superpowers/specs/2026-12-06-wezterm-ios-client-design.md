# WezTerm iOS client — design

Date: 2026-12-06
Status: draft, waiting for approval (builder check done, answers included)

## 1. Intent

The user wants to continue terminal work from an iPhone. The phone must feel
the same as the WezTerm terminal on the Mac: the same shells, the same zsh
plugins (oh-my-zsh, autosuggestions, syntax highlighting, history substring
search, zoxide), the same shell history, the same scrollback and the same
colors.

The user uses the Rex iOS app today for this. That feeling of "it is my Mac
terminal" is the reason they used it. This project gives the same result with
WezTerm.

The user works on the Mac or on the phone. Never on both at the same time.

The app is for personal use. It is installed with Xcode on the user's own
phone.

## 2. How it works (summary)

```
zsh, nvim, ... ──PTY──► wezterm-mux-server (Mac)
                           ▲                ▲
                    unix socket       SSH: `wezterm cli --prefer-mux proxy`
                           │                │
                   wezterm-gui (Mac)    iOS app ─ Rust core (wezterm-client)
                                                 └ Swift UI (draws cells)
```

- The shells live in `wezterm-mux-server` on the Mac. The Mac GUI and the
  phone are both clients of that server.
- The phone connects with SSH and runs `wezterm cli --prefer-mux proxy` on the
  Mac. This is the existing WezTerm SSH multiplexing path
  (`wezterm-client/src/client.rs:691`).
- The Rust core is the existing `wezterm-client` crate, compiled for iOS as a
  static library. It keeps a local copy of each remote pane and fetches only
  the changes (`wezterm-client/src/pane/renderable.rs`).
- Swift gets rows of cells from the Rust core and draws them with Core Text.

## 3. Goals

1. Show the panes that exist in the Mac mux server, grouped by workspace.
2. Open one pane full screen, see live output, and type into it.
3. Scroll back through the pane's history. The history comes from the Mac.
4. Use the same colors (`catppuccin-mocha`) and the same font family
   (JetBrains Mono with Nerd Font symbols) as the Mac.
5. Send the keys a terminal needs: Ctrl, Esc, Tab, arrows, through an extra
   key bar. A hardware keyboard also works.
6. Fit the pane to the phone screen. The pane resizes on the Mac too.
7. Connect again after the app was in the background or the network changed.

## 4. Non-goals (first version)

- Create, split, close, or move panes, tabs, or workspaces from the phone.
  The user agreed to use what exists.
- Show split layouts on the phone. The phone shows one pane at a time.
- A "Mac size" mode (pinch/pan of the Mac grid). The user does not need it,
  because only one device is active at a time.
- Restoring the Mac's pane sizes after the phone was used. The user resizes
  the Mac window by hand.
- Inline images (kitty, sixel, iTerm2), font ligatures.
- Text selection and copy, OSC 52 clipboard. (My call. Easy to add later.)
- Mouse reporting other than scroll (see 7.6).
- App Store distribution, onboarding, multiple users.
- Tailscale code inside the app. If the user wants access from outside the
  home network, the Tailscale iOS app gives the network path.
- Waking the Mac. If the Mac sleeps, the app shows "not reachable".

## 5. Anti-goals

The project fails, even if it technically works, if:

- The shell on the phone is not the real Mac shell (for example a different
  shell, a different history, or no plugins).
- Output or prompts look broken: wrong colors, missing prompt glyphs, wrong
  line wrap after resize.
- The Mac setup gets harder for daily work on the Mac.

## 6. Constraints

- **The Mac panes must live in `wezterm-mux-server`.** Today
  `~/.wezterm.lua` has no `unix_domains`, so the panes live inside the
  `wezterm-gui` process (`wezterm-gui/src/main.rs:682`). A phone cannot reach
  them. See 7.1.
- **Codec version.** The client and server must agree on
  `codec::CODEC_VERSION` (now 46, `codec/src/lib.rs:445`).
  `verify_version_compat` checks this (`wezterm-client/src/client.rs:1148`).
  Today the Mac runs the 20240203-110809-5046fc22 release from
  `~/Downloads`, which very likely has an older codec version. **Decided by
  the user:** the Mac runs a WezTerm built from this repository, installed as
  `/Applications/WezTerm.app`. Build the Mac app and the iOS core from the same
  commit.
- **Pane size.** The server resizes the PTY on each `Resize` from any client.
  The last client wins (`wezterm-mux-server-impl/src/sessionhandler.rs:642`).
  This is accepted (goal 6).
- **The Mac does not restore its size after the phone.** `ClientPane::resize`
  sends a `Resize` only when the size differs from its local copy
  (`wezterm-client/src/pane/clientpane.rs:392`), and that copy takes the
  server's size on each update (`wezterm-client/src/pane/renderable.rs:352`).
  A resize of one pane also recalculates the whole tab's split sizes, so the
  `devw.sh` two-pane layouts get distorted. **Decided by the user:** accept
  this. After using the phone, the user resizes the Mac window by hand. No
  phone or Mac code tries to restore the size.
- **SSH sessions do not reconnect by themselves.** `Reconnectable` returns
  `false` for SSH (`wezterm-client/src/client.rs:634`). iOS suspends apps in
  the background, so the connection will drop. The app must reconnect (7.5).
- **SSH prompts need a UI.** `ssh_connect_with_ui`
  (`mux/src/ssh.rs:60`) asks host key and password questions through
  `ConnectionUI`. The normal `ConnectionUI` opens a terminal window in the
  WezTerm GUI, and the headless one rejects all input
  (`mux/src/connui.rs:218`). Neither works on iOS. See 7.4.
- **Executor.** `wezterm-client` schedules work through `promise::spawn`. An
  executor must be registered before use, as `wezterm-mux-server` does with
  `SimpleExecutor::new()` (`wezterm-mux-server/src/main.rs:232`). It must run
  on a Rust thread, not the iOS main thread.
- **Local iOS build patches.** The build for `aarch64-apple-ios` and
  `aarch64-apple-ios-sim` compiles today with uncommitted local changes:
  `async_ossl/Cargo.toml` (vendored OpenSSL on iOS), `config/src/config.rs`
  (skip `setrlimit` on iOS) and a `[patch.crates-io]` entry for `termios`
  that points to `../termios-ios` (a folder outside the repo, not under git).
  Keep these. Move the patched `termios` into this repo as `deps/termios` and
  point the `[patch.crates-io]` entry there, the same way `deps/cairo` is
  patched. (My call.) Only compiling has been checked; `libssh-rs` and `ssh2`
  have not run on iOS yet.
- **Personal fork.** This work stays in the user's fork. Nothing is prepared
  for upstream. (My call.)

## 7. Approaches

### Overall architecture (decided by the user)

| | Approach | Trade-off |
|-|-|-|
| **A** (picked) | Swift app with a Rust core (`wezterm-client`) | Small Rust changes. Native iOS input. Swift draws the terminal. |
| B | Add an iOS backend to the `window` crate, run `wezterm-gui` | Close to the Mac app. Very large job. Touch and soft keyboard fit poorly. |
| C | SSH from an existing iOS terminal app | No mux sync, one pane only. Useful only as a test. |

### Rendering (decided by the user)

| | Approach | Trade-off |
|-|-|-|
| **1** (picked) | Rust gives styled cell runs; Swift draws with Core Text | A few hundred lines of Swift renderer. No images or ligatures at first. |
| 2 | Reuse the `wezterm-gui` wgpu renderer | Pixel-identical. Weeks of work to pull it out of `wezterm-gui` and the `window` crate. |
| 3 | Turn cells back into escape sequences for SwiftTerm or libghostty | Two emulators in a chain. Remote scrollback fights the widget's own scrollback. Dropped. |

The user picked A and 1. The things that make it feel the same (shell,
history, plugins, colors, font) all come through with 1.

## 8. Design

### 8.1 Mac setup

Change `~/.wezterm.lua` so that the GUI uses a unix domain mux server:

```lua
config.unix_domains = { { name = 'unix' } }
config.default_gui_startup_args = { 'connect', 'unix' }
```

- `wezterm connect unix` starts `wezterm-mux-server` if it does not run.
- The shells now survive when the GUI closes.
- The workspace code in `~/.wezterm.lua` (around line 34, `devw.sh`
  workspaces) must be checked: `wezterm.mux.spawn_window` must create windows
  in the `unix` domain. The builder must test this.
- Turn on Remote Login (System Settings → General → Sharing) so that the
  phone can SSH in.
- Build WezTerm from this repository and install it as
  `/Applications/WezTerm.app`. It replaces the 2024 release in `~/Downloads`.
- A non-interactive SSH session does not have the WezTerm binary in `PATH`.
  The iOS app stores the full path to `wezterm` on the Mac as the
  `remote_wezterm_path`. Default:
  `/Applications/WezTerm.app/Contents/MacOS/wezterm`.
- **The phone never starts the mux server.** It runs
  `wezterm cli --prefer-mux --no-auto-start proxy` (set through
  `override_proxy_command`). A server started from SSH would give every shell
  the SSH environment (`SSH_CONNECTION`, a non-login `PATH`, a different macOS
  session for keychain and pasteboard), which breaks anti-goal 1. If no server
  runs, the app shows "Open WezTerm on the Mac". (My call. After a Mac reboot,
  the user must open WezTerm on the Mac once.)

### 8.2 Repository layout

- `ios/core/` — new Rust crate `wezterm-ios-core`, `crate-type =
  ["staticlib"]`, added to the workspace `members`. It depends on
  `wezterm-client`, `mux`, `config`, `promise`, `codec`, `termwiz`,
  `wezterm-term`.
- `ios/core/include/wezterm_ios.h` — the C header for Swift.
- `ios/build-xcframework.sh` — builds the crate for `aarch64-apple-ios` and
  `aarch64-apple-ios-sim` and packs one `.xcframework`.
- `ios/WezTermPhone/` — the Xcode project (SwiftUI app).
- The fonts come from `assets/fonts/` (`JetBrainsMono-*.ttf`,
  `SymbolsNerdFontMono-Regular.ttf`). The Xcode project references them; it
  does not copy them.

### 8.3 Rust core: runtime

- `wt_start(config_dir)` starts one Rust thread. That thread:
  1. Sets `WEZTERM_CONFIG_FILE` to a `wezterm.lua` that the app writes into its
     own container (see 8.6), then loads the config.
  2. Creates `SimpleExecutor`, creates the `Mux` with no local domain,
     calls `Mux::set_mux`, and runs the executor loop forever.
- All work that touches the mux goes into that thread with
  `promise::spawn::spawn_into_main_thread`.
- The core subscribes to `MuxNotification` and forwards the events in 8.4 to
  Swift through one C callback. The callback runs on the Rust thread. Swift
  moves it to the main queue.

### 8.4 Rust core: C interface

Small, plain `extern "C"` functions. No generated bindings (my call: the
surface is small, and plain C keeps the build simple).

Connection:
- `wt_connect(host, port, user, key_path, known_hosts_path, remote_wezterm_path)`
  → creates an `SshDomain` with `multiplexing = WezTerm` and the
  `--no-auto-start` proxy command from 8.1, wraps it in a
  `ClientDomain`, adds it to the mux and attaches. Returns at once. The result
  arrives as an event.
- `wt_disconnect()` → detaches and removes the domain.
- `wt_answer_prompt(prompt_id, text)` / `wt_cancel_prompt(prompt_id)` → answers
  for 8.5.

Listing:
- `wt_list_panes()` → JSON string: an array of
  `{ remote_pane_id, workspace, tab_index, title, cwd }`, ordered by
  workspace, then tab, then pane. JSON keeps the C interface small, and the
  list is short.

One pane:
- `wt_pane_resize(pane, cols, rows, pixel_w, pixel_h)`
- `wt_pane_snapshot(pane, first_row, row_count)` → a buffer with the rows to
  draw (see below), plus cursor position, cursor shape, cursor visible, total
  scrollback rows and the stable index of the top visible row.
- `wt_pane_key(pane, key, mods)` → `Pane::key_down`. Swift maps keys to a
  small enum: character, Enter, Backspace, Tab, Escape, arrows, Home, End,
  PageUp, PageDown, F1–F12. The server encodes them (application cursor mode
  and so on).
- `wt_pane_text(pane, utf8)` → typed text, sent as key presses (or written to
  the pane) so that the shell sees normal typing.
- `wt_pane_paste(pane, utf8)` → `Pane::send_paste` (bracketed paste).
- `wt_pane_scroll_wheel(pane, lines, row, col)` → mouse wheel event
  (see 8.7).

Snapshot format: for each row, a list of runs. A run has UTF-8 text,
foreground RGBA, background RGBA, and flags (bold, italic, underline, strike,
double width). Rust resolves colors with the pane palette, including reverse
video and default colors, so Swift has no color logic.

Events (callback `fn(kind, pane_id, payload_json)`):
- `connected`, `disconnected { reason }`, `error { message }`
- `prompt { id, text, echo }` (8.5)
- `panes_changed` (pane added or removed, workspace or title changed)
- `pane_output { pane }` (new content, or scrollback rows arrived)

Local versus remote pane ids: Swift uses the **remote** pane id as the
stable key, because the local ids change on each reconnect. The core maps
them (`ClientDomain::remote_to_local_pane_id`).

### 8.5 SSH prompts and keys

- Add a third kind of `ConnectionUI` in `mux/src/connui.rs`: it works like
  `new_headless`, but it forwards `UIRequest::Input` to a handler function
  instead of rejecting it. The iOS core passes a handler that sends a
  `prompt` event to Swift and completes the promise when
  `wt_answer_prompt` is called.
- `ClientDomain` must use this `ConnectionUI` for its connection. The builder
  checks how `ClientDomain::attach` creates its `ConnectionUI` and adds a way to
  pass one in.
- Host key: on first connect, Swift shows the host key fingerprint and asks
  "Trust this host?". The answer goes back as `y` or `n`. The known hosts file
  lives in the app container.
- Key: on first start, the app generates an Ed25519 key pair. The private key
  is written to a file in the app container with iOS Data Protection
  "complete" (the file is encrypted while the phone is locked). The settings
  screen shows the public key with a "Copy" button. The user adds it to
  `~/.ssh/authorized_keys` on the Mac.
  (My call: a file is what `wezterm-ssh` reads through `identityfile`
  (`wezterm-ssh/src/auth.rs:65`). Keychain storage would need changes in
  `wezterm-ssh`.)
- Password login works through the prompt event, but key login is the normal
  path.

### 8.6 Look

- The app writes `wezterm.lua` into its container on start:
  `color_scheme = 'catppuccin-mocha'`. The built-in schemes compile into the
  `config` crate, so the scheme name is enough. `ClientPane` sends this palette
  to the server on attach (`wezterm-client/src/pane/clientpane.rs:99`).
- Font: JetBrains Mono for text, Symbols Nerd Font Mono as the fallback for
  prompt glyphs, system emoji for emoji. This is the same fallback chain that
  WezTerm uses on the Mac. Font size is a setting in the app (default 13 pt,
  my call for phone width).
- Cell size comes from the font metrics. Swift computes columns and rows from
  the view size and calls `wt_pane_resize`.

### 8.7 Pane screen

```
┌──────────────────────────────┐
│ ‹ wezterm · nvim config.rs   │  title bar: back, workspace, pane title
│                              │
│  (terminal grid, Core Text,  │
│   drawn into a Metal-backed  │
│   or CALayer view)           │
│                              │
├──────────────────────────────┤
│ esc tab ctrl ← ↑ ↓ → | ~ / - │  key bar above the iOS keyboard
├──────────────────────────────┤
│        iOS keyboard          │
└──────────────────────────────┘
```

- Opening a pane: Swift computes the grid size and calls `wt_pane_resize`.
  The pane rewraps on the Mac too (accepted).
- Typing goes to `wt_pane_text`. Keys from the key bar and hardware keys go
  to `wt_pane_key`. `ctrl` on the key bar is sticky for one key press.
- Paste from the iOS edit menu goes to `wt_pane_paste`.
- Scrolling:
  - Normal screen: a vertical swipe scrolls the phone's view through the
    scrollback (local view only). New output moves the view back to the
    bottom only if the view was at the bottom.
  - Alternate screen (nvim, less, htop): a vertical swipe sends mouse wheel
    events. The program decides what to do. This keeps nvim and less
    working the same as on the Mac.
- The view redraws on `pane_output` for that pane, at most once per display
  frame.

### 8.8 Home screen

```
┌──────────────────────────────┐
│ Mac (connected)          ⚙   │
│                              │
│ ▸ wezterm                    │
│     zsh   ~/dev/personal/wez │
│     nvim  config.rs          │
│ ▸ areena                     │
│     zsh   ~/dev/infra/...    │
│     lein repl                │
└──────────────────────────────┘
```

- Workspaces in the order the server lists them. Under each workspace, its
  panes from all tabs. Each row shows the pane title and the current folder.
- The list updates on `panes_changed`.
- Tap a row to open the pane (8.7).
- The settings screen (⚙) has host, port, user, path to `wezterm` on the Mac,
  font size, and the public key with a Copy button. One host only.

### 8.9 Connect and reconnect

- The app connects at start and when it comes back to the foreground.
- When the app goes to the background, it does nothing special. iOS will
  suspend it, and the SSH connection drops.
- When the app becomes active: if the core reports `disconnected`, or a ping
  does not answer within 3 s, the core detaches the old domain and attaches
  again (`ClientDomain::reattach` exists at `wezterm-client/src/domain.rs:466`;
  the builder checks whether it fits, or uses detach plus a new attach).
- After a reconnect, Swift finds the open pane again by its remote pane id.
  If the pane is gone, it returns to the home screen.
- While not connected, the screen shows "Connecting…" over the last content.

## 9. Verification

- Rust: a small test in `ios/core` that starts the runtime and connects to a
  local `wezterm-mux-server` over a unix domain, lists panes, sends text and
  reads it back in a snapshot. No phone needed.
- Rust: a unit test for the snapshot run builder (colors, reverse video,
  wide characters).
- Manual on the simulator, then on the phone: connect, open a zsh pane, check
  the prompt glyphs, colors, autosuggestions, history search (up arrow), nvim
  scroll, `less` scroll, resize on rotate, background then foreground.

## 10. Left to the builder

- Exact Swift view type for the grid (Core Text into a `CALayer`, or a Metal
  texture). Start with the simple one and measure.
- How typed text goes to the pane (`key_down` per character or a raw write),
  as long as autosuggestions and history search behave the same as on the
  Mac.
- How `ClientDomain` gets the new `ConnectionUI` (8.5).
- Log output: Rust `log` to the iOS unified log.
- Error texts.
