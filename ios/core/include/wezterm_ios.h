// C interface of wezterm-ios-core (ios/core/src/ffi.rs).
// Every returned string is freed with wt_free_string.
// Every int32_t is 0 on success, -1 on error.
// Panes are identified by their REMOTE pane id (stable across reconnects).
// Getters and pane calls block the caller until the Rust executor thread
// answers (at most 5 s). They may be called from inside the event callback
// (on the executor thread they run directly), except wt_check_connection.
#ifndef WEZTERM_IOS_H
#define WEZTERM_IOS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Key codes for wt_pane_key.
enum {
  WT_KEY_CHAR = 0, // uses codepoint
  WT_KEY_ENTER = 1,
  WT_KEY_BACKSPACE = 2,
  WT_KEY_TAB = 3,
  WT_KEY_ESCAPE = 4,
  WT_KEY_UP = 5,
  WT_KEY_DOWN = 6,
  WT_KEY_LEFT = 7,
  WT_KEY_RIGHT = 8,
  WT_KEY_HOME = 9,
  WT_KEY_END = 10,
  WT_KEY_PAGE_UP = 11,
  WT_KEY_PAGE_DOWN = 12,
  WT_KEY_F1 = 21, // F1..F12 = 21..32
  WT_KEY_F12 = 32,
};

// Modifier bits for wt_pane_key.
enum {
  WT_MOD_SHIFT = 1,
  WT_MOD_ALT = 2,
  WT_MOD_CTRL = 4,
  WT_MOD_SUPER = 8,
};

// Receives one JSON event; called on a Rust thread, not the main thread.
// It is called from the executor thread and also from the SSH prompt thread
// ("prompt" events), so two calls can run at the same time.
// Events:
// {"kind":"connected"}
// {"kind":"disconnected","reason":str}
// {"kind":"error","message":str}
// {"kind":"prompt","id":u64,"text":str,"echo":bool}
// {"kind":"panes_changed"}
// {"kind":"pane_output","pane":u64}
// {"kind":"pane_spawned","pane":u64,"tab":u64}
//   (the new pane after wt_split_pane or wt_spawn_tab)
typedef void (*wt_event_cb)(const char *json, void *ctx);

// Writes <config_dir>/wezterm.lua and starts the runtime. Once per process.
int32_t wt_start(const char *config_dir, wt_event_cb cb, void *ctx);

// Creates an Ed25519 key at the path if there is none; returns
// "ssh-ed25519 AAAA... wezterm-phone" or NULL.
char *wt_generate_key(const char *private_key_path);

// Starts the connection; the result arrives as "connected" or "error".
// Returns -1 while a connect or reconnect is still in progress.
int32_t wt_connect(const char *host, uint16_t port, const char *user,
                   const char *key_path, const char *known_hosts_path,
                   const char *remote_wezterm_path);

// Pings the server (waits up to 3 s). On failure returns -1 and reconnects
// in the background. Returns 0 and does nothing while a connect is in
// progress. Call it off the main thread.
int32_t wt_check_connection(void);

int32_t wt_answer_prompt(uint64_t prompt_id, const char *text);
int32_t wt_cancel_prompt(uint64_t prompt_id);

// JSON [{"pane":u64,"workspace":str,"tab":u64,"title":str,"cwd":str|null}]
// tab is the remote tab id. cwd is the URL path, still percent-encoded.
char *wt_list_panes(void);

// Splits the pane in two, the new pane on the right. On success a
// "pane_spawned" event follows; a failure gives no event.
int32_t wt_split_pane(uint64_t pane);

// Opens a new tab in the workspace's first window, in the cwd of that
// window's active pane. On success a "pane_spawned" event follows; a failure
// gives no event.
int32_t wt_spawn_tab(const char *workspace);

// Snapshot JSON; top < 0 means the live viewport. Unknown pane: NULL.
char *wt_pane_snapshot(uint64_t pane, int64_t top, uint32_t rows);

int32_t wt_pane_resize(uint64_t pane, uint32_t cols, uint32_t rows,
                       uint32_t px_w, uint32_t px_h);
int32_t wt_pane_key(uint64_t pane, uint32_t key, uint32_t codepoint,
                    uint32_t mods);
// Sends each character as a key press.
int32_t wt_pane_text(uint64_t pane, const char *utf8);
// Bracketed paste.
int32_t wt_pane_paste(uint64_t pane, const char *utf8);
// lines > 0 scrolls up, lines < 0 scrolls down.
int32_t wt_pane_wheel(uint64_t pane, int32_t lines, uint32_t col,
                      uint32_t row);

void wt_free_string(char *s);

#ifdef __cplusplus
}
#endif

#endif
