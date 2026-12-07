use anyhow::{anyhow, bail};
use libssh_rs_sys as sys;
use std::ffi::{CStr, CString};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use wezterm_term::{KeyCode, KeyModifiers};

// Key codes and modifier bits shared with Swift (see wezterm_ios.h).
pub const CHAR: u32 = 0;
pub const MOD_SHIFT: u32 = 1;
pub const MOD_ALT: u32 = 2;
pub const MOD_CTRL: u32 = 4;
pub const MOD_SUPER: u32 = 8;

pub fn map_key(key: u32, codepoint: u32, mods: u32) -> anyhow::Result<(KeyCode, KeyModifiers)> {
    let code = match key {
        CHAR => KeyCode::Char(
            char::from_u32(codepoint).ok_or_else(|| anyhow!("invalid codepoint {codepoint}"))?,
        ),
        1 => KeyCode::Enter,
        2 => KeyCode::Backspace,
        3 => KeyCode::Tab,
        4 => KeyCode::Escape,
        5 => KeyCode::UpArrow,
        6 => KeyCode::DownArrow,
        7 => KeyCode::LeftArrow,
        8 => KeyCode::RightArrow,
        9 => KeyCode::Home,
        10 => KeyCode::End,
        11 => KeyCode::PageUp,
        12 => KeyCode::PageDown,
        21..=32 => KeyCode::Function((key - 20) as u8),
        _ => bail!("unknown key code {key}"),
    };
    let mut modifiers = KeyModifiers::NONE;
    for (bit, m) in [
        (MOD_SHIFT, KeyModifiers::SHIFT),
        (MOD_ALT, KeyModifiers::ALT),
        (MOD_CTRL, KeyModifiers::CTRL),
        (MOD_SUPER, KeyModifiers::SUPER),
    ] {
        if mods & bit != 0 {
            modifiers |= m;
        }
    }
    Ok((code, modifiers))
}

struct Key(sys::ssh_key);
impl Drop for Key {
    fn drop(&mut self) {
        unsafe { sys::ssh_key_free(self.0) }
    }
}

/// Creates an Ed25519 private key at `path` (OpenSSH format) unless one is
/// there already, and returns its public key in authorized_keys format.
pub fn generate_key(path: &Path) -> anyhow::Result<String> {
    let cpath = CString::new(path.as_os_str().as_bytes())?;
    // Links libssh's init (crypto setup); its constructor may not be in a static link.
    unsafe { sys::ssh_init() };
    let key = if path.exists() {
        let mut key = std::ptr::null_mut();
        let rc = unsafe {
            sys::ssh_pki_import_privkey_file(
                cpath.as_ptr(),
                std::ptr::null(),
                None,
                std::ptr::null_mut(),
                &mut key,
            )
        };
        if rc != sys::SSH_OK as i32 {
            bail!("cannot read private key {}", path.display());
        }
        Key(key)
    } else {
        // Create the file 0600 first: libssh opens it with fopen, which keeps the mode.
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)?;
        new_key(&cpath).map_err(|e| {
            // An empty file would make every later call fail on import.
            std::fs::remove_file(path).ok();
            e
        })?
    };
    let mut b64 = std::ptr::null_mut();
    if unsafe { sys::ssh_pki_export_pubkey_base64(key.0, &mut b64) } != sys::SSH_OK as i32 {
        bail!("cannot export public key");
    }
    let public = unsafe { CStr::from_ptr(b64) }
        .to_string_lossy()
        .into_owned();
    unsafe { sys::ssh_string_free_char(b64) };
    Ok(format!("ssh-ed25519 {public} wezterm-phone"))
}

fn new_key(cpath: &CStr) -> anyhow::Result<Key> {
    let mut key = std::ptr::null_mut();
    if unsafe { sys::ssh_pki_generate(sys::ssh_keytypes_e_SSH_KEYTYPE_ED25519, 0, &mut key) }
        != sys::SSH_OK as i32
    {
        bail!("cannot generate key");
    }
    let key = Key(key);
    let rc = unsafe {
        sys::ssh_pki_export_privkey_file(
            key.0,
            std::ptr::null(),
            None,
            std::ptr::null_mut(),
            cpath.as_ptr(),
        )
    };
    if rc != sys::SSH_OK as i32 {
        bail!("cannot write private key");
    }
    Ok(key)
}

#[cfg(test)]
mod test {
    use super::*;
    use wezterm_term::{KeyCode, KeyModifiers};

    #[test]
    fn key_ctrl_c_maps() {
        assert_eq!(
            map_key(CHAR, 'c' as u32, MOD_CTRL).unwrap(),
            (KeyCode::Char('c'), KeyModifiers::CTRL)
        );
    }

    #[test]
    fn key_f5_maps() {
        assert_eq!(map_key(25, 0, 0).unwrap().0, KeyCode::Function(5));
    }

    #[test]
    fn key_unknown_code_is_error() {
        assert!(map_key(99, 0, 0).is_err());
    }

    #[test]
    fn generate_key_writes_openssh_file() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("id_ed25519");
        let public = generate_key(&path).unwrap();
        assert!(public.starts_with("ssh-ed25519 "), "{}", public);
        assert!(public.ends_with(" wezterm-phone"), "{}", public);
        let file = std::fs::read_to_string(&path).unwrap();
        assert!(
            file.starts_with("-----BEGIN OPENSSH PRIVATE KEY-----"),
            "{}",
            file
        );
        assert_eq!(generate_key(&path).unwrap(), public);
    }
}
