//! i18n.rs
//!
//! Category and action texts in the user's language, from Baloo's runner's own message
//! catalog (Debian ships it in plasma-workspace-data), so results read exactly as they
//! did with Baloo. English where there is no catalog, and on systems without glibc.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

/// The catalog of Baloo's runner.
pub const DOMAIN: &str = "plasma_runner_baloosearch";

/// Takes the language for messages from the environment and asks for UTF-8 output.
/// Call once, before any other thread starts (setlocale isn't thread-safe).
pub fn init() {
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    // SAFETY: C strings with static lifetime; called before other threads exist.
    unsafe {
        libc::setlocale(libc::LC_MESSAGES, c"".as_ptr());
        bind_textdomain_codeset(c"plasma_runner_baloosearch".as_ptr(), c"UTF-8".as_ptr());
    }
}

#[cfg(all(target_os = "linux", target_env = "gnu"))]
unsafe extern "C" {
    fn dgettext(domain: *const libc::c_char, msgid: *const libc::c_char) -> *mut libc::c_char;
    fn bind_textdomain_codeset(
        domain: *const libc::c_char,
        codeset: *const libc::c_char,
    ) -> *mut libc::c_char;
}

/// `msgid` translated, with gettext's context `ctx` if given (stored as
/// `ctx\x04msgid`, as `i18nc` looks it up).
pub fn tr(ctx: Option<&str>, msgid: &str) -> String {
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    {
        let key = match ctx {
            Some(c) => format!("{c}\u{4}{msgid}"),
            None => msgid.to_string(),
        };
        let (Ok(key), Ok(domain)) = (std::ffi::CString::new(key), std::ffi::CString::new(DOMAIN)) else {
            return msgid.to_string();
        };
        // SAFETY: both are valid C strings that outlive the call. dgettext returns
        // either its argument (no translation) or a string owned by the catalog, which
        // stays valid; it is copied before anything else happens.
        unsafe {
            let out = dgettext(domain.as_ptr(), key.as_ptr());
            if out.is_null() || std::ptr::eq(out, key.as_ptr()) {
                return msgid.to_string();
            }
            let text = std::ffi::CStr::from_ptr(out).to_string_lossy().into_owned();
            if ctx.is_some() && text.contains('\u{4}') {
                return msgid.to_string();
            }
            text
        }
    }
    #[cfg(not(all(target_os = "linux", target_env = "gnu")))]
    {
        let _ = ctx;
        msgid.to_string()
    }
}
