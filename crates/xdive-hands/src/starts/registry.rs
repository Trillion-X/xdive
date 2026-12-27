//! The Windows registry. Written from Microsoft's pages, and nobody has run it yet. On other systems it is a file in the
//! pretend computer of a test, so that the rows for Windows and all that is done with them can be tried there.

use super::rows::Here;
use std::collections::BTreeMap;

/// The kind of a value, and its bytes.
pub(super) type Value = (u32, Vec<u8>);
pub(super) type Values = BTreeMap<String, Value>;

/// Values in a key inside this one are written `Inside\Name`.
pub(super) fn spot<'a>(key: &str, name: &'a str) -> (String, &'a str) {
    match name.rsplit_once('\\') {
        Some((inside, name)) => (format!("{key}\\{inside}"), name),
        None => (key.into(), name),
    }
}

/// What a person can read of it.
pub(super) fn words((kind, is): &Value) -> String {
    match (kind, is.len()) {
        // Text, text with names of folders in it, and several texts.
        (1 | 2 | 7, _) => String::from_utf16_lossy(&is.chunks_exact(2).map(|two| u16::from_le_bytes([two[0], two[1]])).collect::<Vec<_>>()).trim_end_matches('\0').replace('\0', " "),
        (4, 4) => u32::from_le_bytes([is[0], is[1], is[2], is[3]]).to_string(),
        _ => format!("{} bytes", is.len()),
    }
}

/// Outcome of opening/reading a registry key during enumeration, where a restricted subkey
/// (such as a protected service key for a standard user) is reported as denied instead of
/// discarding the entire row.
pub(super) enum KeyRead {
    Values(Values),
    Denied(String),
}

pub(super) enum Subkeys {
    Names(Vec<String>),
    Denied(String),
}

pub(super) use system::{inside_any, read, read_any, write};

#[cfg(windows)]
mod system {
    use super::*;
    use windows_sys::Win32::Foundation::{
        ERROR_ACCESS_DENIED, ERROR_FILE_NOT_FOUND, ERROR_MORE_DATA, ERROR_NO_MORE_ITEMS, ERROR_SUCCESS,
    };
    use windows_sys::Win32::System::Registry::{
        RegCloseKey, RegDeleteValueW, RegEnumKeyExW, RegEnumValueW, RegOpenKeyExW, RegSetValueExW, HKEY, HKEY_CURRENT_USER,
        HKEY_LOCAL_MACHINE, KEY_READ, KEY_SET_VALUE, KEY_WOW64_64KEY,
    };

    /// The longest name of a value, and of a key, that Windows allows, with the zero at its end.
    const NAME: usize = 16_384;
    /// The most of one value, as much as a whole look may keep.
    const MOST: usize = 32 << 20;

    struct Key(HKEY);

    impl Drop for Key {
        fn drop(&mut self) {
            // Safe: it was opened, and is closed once.
            unsafe { RegCloseKey(self.0) };
        }
    }

    enum Opened {
        Key(Key),
        Missing,
        Denied(String),
    }

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain([0]).collect()
    }

    fn check(done: u32, what: &str) -> Result<(), String> {
        match done {
            ERROR_SUCCESS => Ok(()),
            done => Err(format!("{what}: {}", std::io::Error::from_raw_os_error(done as i32))),
        }
    }

    fn open_any(key: &str, may: u32) -> Result<Opened, String> {
        let (from, path) = key.split_once('\\').ok_or("a key needs a place")?;
        let from = if from == "HKLM" { HKEY_LOCAL_MACHINE } else { HKEY_CURRENT_USER };
        let mut opened = std::ptr::null_mut();
        // Safe: the name ends in a zero and outlives the call.
        match unsafe { RegOpenKeyExW(from, wide(path).as_ptr(), 0, may | KEY_WOW64_64KEY, &mut opened) } {
            ERROR_FILE_NOT_FOUND => Ok(Opened::Missing),
            ERROR_ACCESS_DENIED => Ok(Opened::Denied("can't be opened (access denied)".into())),
            done => check(done, key).map(|()| Opened::Key(Key(opened))),
        }
    }

    fn read_open(open: &Key, key: &str) -> Result<Values, String> {
        let mut all = Values::new();
        let (mut name, mut is) = (vec![0u16; NAME], vec![0u8; 4_096]);
        let mut n = 0;
        loop {
            let (mut letters, mut kind, mut bytes) = (name.len() as u32, 0, is.len() as u32);
            // Safe: it writes at most the sizes given.
            let done = unsafe {
                RegEnumValueW(open.0, n, name.as_mut_ptr(), &mut letters, std::ptr::null(), &mut kind, is.as_mut_ptr(), &mut bytes)
            };
            match done {
                ERROR_NO_MORE_ITEMS => return Ok(all),
                // It says how much it needs, so that a long one hides no other.
                ERROR_MORE_DATA if is.len() < MOST => {
                    let next = (bytes as usize).max(is.len().saturating_mul(2)).min(MOST);
                    is.resize(next, 0);
                }
                done => {
                    check(done, key)?;
                    all.insert(String::from_utf16_lossy(&name[..letters as usize]), (kind, is[..bytes as usize].to_vec()));
                    n += 1;
                }
            }
        }
    }

    pub fn read(here: &Here, key: &str) -> Result<Values, String> {
        match read_any(here, key)? {
            KeyRead::Values(values) => Ok(values),
            KeyRead::Denied(why) => Err(format!("{key}: {why}")),
        }
    }

    pub fn read_any(_: &Here, key: &str) -> Result<KeyRead, String> {
        match open_any(key, KEY_READ)? {
            Opened::Missing => Ok(KeyRead::Values(Values::new())),
            Opened::Denied(why) => Ok(KeyRead::Denied(why)),
            Opened::Key(open) => read_open(&open, key).map(KeyRead::Values),
        }
    }

    /// The names of the keys inside.
    pub fn inside_any(_: &Here, key: &str) -> Result<Subkeys, String> {
        let open = match open_any(key, KEY_READ)? {
            Opened::Missing => return Ok(Subkeys::Names(Vec::new())),
            Opened::Denied(why) => return Ok(Subkeys::Denied(why)),
            Opened::Key(open) => open,
        };
        let mut all = Vec::new();
        let mut name = vec![0u16; NAME];
        loop {
            let mut letters = name.len() as u32;
            // Safe: it writes at most the size given, and nothing where there is no place.
            let done = unsafe {
                RegEnumKeyExW(open.0, all.len() as u32, name.as_mut_ptr(), &mut letters, std::ptr::null(), std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut())
            };
            if done == ERROR_NO_MORE_ITEMS {
                return Ok(Subkeys::Names(all));
            }
            check(done, key)?;
            all.push(String::from_utf16_lossy(&name[..letters as usize]));
        }
    }

    /// None takes a value away.
    pub fn write(_: &Here, key: &str, name: &str, is: Option<&Value>) -> Result<(), String> {
        let open = match open_any(key, KEY_SET_VALUE)? {
            Opened::Missing => return if is.is_none() { Ok(()) } else { Err(format!("{key} is gone")) },
            Opened::Denied(why) => return Err(format!("{key}: {why}")),
            Opened::Key(open) => open,
        };
        let name = wide(name);
        // Safe, both: the name ends in a zero, and the bytes are as many as it says.
        let done = match is {
            Some((kind, is)) => unsafe { RegSetValueExW(open.0, name.as_ptr(), 0, *kind, is.as_ptr(), is.len() as u32) },
            None => unsafe { RegDeleteValueW(open.0, name.as_ptr()) },
        };
        if is.is_none() && done == ERROR_FILE_NOT_FOUND {
            return Ok(());
        }
        check(done, key)
    }
}

/// `registry.json` in the pretend computer: every key with its values.
#[cfg(not(windows))]
mod system {
    use super::*;

    fn all(here: &Here) -> BTreeMap<String, Values> {
        std::fs::read(here.root.join("registry.json")).ok().and_then(|text| serde_json::from_slice(&text).ok()).unwrap_or_default()
    }

    pub fn read(here: &Here, key: &str) -> Result<Values, String> {
        Ok(all(here).remove(key).unwrap_or_default())
    }

    pub fn read_any(here: &Here, key: &str) -> Result<KeyRead, String> {
        read(here, key).map(KeyRead::Values)
    }

    pub fn inside_any(here: &Here, key: &str) -> Result<Subkeys, String> {
        let names = all(here).into_keys().filter_map(|one| one.strip_prefix(key)?.strip_prefix('\\').map(Into::into));
        Ok(Subkeys::Names(names.filter(|name: &String| !name.contains('\\')).collect()))
    }

    pub fn write(here: &Here, key: &str, name: &str, is: Option<&Value>) -> Result<(), String> {
        let mut all = all(here);
        let values = all.entry(key.into()).or_default();
        match is {
            Some(is) => drop(values.insert(name.into(), is.clone())),
            None => drop(values.remove(name)),
        }
        std::fs::write(here.root.join("registry.json"), serde_json::to_vec(&all).unwrap()).map_err(|e| e.to_string())
    }
}
