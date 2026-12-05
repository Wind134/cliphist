//! At-rest encryption for clipboard history and external image blobs.
//!
//! Format: `CLIPENC1` (8 bytes) || 12-byte random nonce || AES-256-GCM ciphertext + 16-byte tag.
//!
//! On Windows, a randomly generated 32-byte master key is sealed with DPAPI
//! (`CryptProtectData` / `CRYPTPROTECT_UI_FORBIDDEN`) and persisted in
//! `<app_data_dir>/history.key`, giving silent per-user unlock without a master
//! password. Legacy plaintext files are accepted transparently and upgraded on
//! the next write.
//!
//! On macOS (unsigned builds would prompt Keychain on every update) and Linux,
//! files rely on `0700`/`0600` permissions and OS disk encryption; the pure
//! AES-GCM helpers stay compiled everywhere for cross-platform unit tests.

#[cfg(any(target_os = "windows", test))]
use aes_gcm::aead::{Aead, KeyInit, OsRng};
#[cfg(any(target_os = "windows", test))]
use aes_gcm::{AeadCore, Aes256Gcm, Key, Nonce};

const MAGIC: &[u8; 8] = b"CLIPENC1";
const NONCE_LEN: usize = 12;
pub const ENCRYPTION_OVERHEAD: u64 = (MAGIC.len() + NONCE_LEN + 16) as u64;

pub fn is_encrypted(bytes: &[u8]) -> bool {
    bytes.starts_with(MAGIC)
}

pub fn encryption_enabled() -> bool {
    cfg!(target_os = "windows")
}

#[cfg(any(target_os = "windows", test))]
pub(crate) fn encrypt_with_key(key: &[u8; 32], plaintext: &[u8]) -> Result<Vec<u8>, String> {
    let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(key));
    let nonce = Aes256Gcm::generate_nonce(&mut OsRng);
    let ciphertext = cipher
        .encrypt(&nonce, plaintext)
        .map_err(|e| format!("Failed to encrypt storage payload: {e}"))?;
    let mut out = Vec::with_capacity(MAGIC.len() + NONCE_LEN + ciphertext.len());
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(nonce.as_slice());
    out.extend_from_slice(&ciphertext);
    Ok(out)
}

#[cfg(any(target_os = "windows", test))]
pub(crate) fn decrypt_with_key(key: &[u8; 32], blob: &[u8]) -> Result<Vec<u8>, String> {
    if !is_encrypted(blob) || blob.len() < MAGIC.len() + NONCE_LEN + 16 {
        return Err("Invalid encrypted storage payload".to_string());
    }
    let nonce_start = MAGIC.len();
    let ct_start = nonce_start + NONCE_LEN;
    let nonce = Nonce::from_slice(&blob[nonce_start..ct_start]);
    let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(key));
    cipher.decrypt(nonce, &blob[ct_start..]).map_err(|_| {
        "Failed to decrypt storage payload (wrong user credentials or corrupted data)".to_string()
    })
}

#[cfg(target_os = "windows")]
pub fn encrypt_for_storage(plaintext: &[u8]) -> Result<Vec<u8>, String> {
    let key = windows_key::get_or_init_key()?;
    encrypt_with_key(&key, plaintext)
}

#[cfg(not(target_os = "windows"))]
pub fn encrypt_for_storage(plaintext: &[u8]) -> Result<Vec<u8>, String> {
    Ok(plaintext.to_vec())
}

/// Returns `(plaintext, was_encrypted)`. Legacy plaintext payloads pass through
/// untouched with `was_encrypted = false` so callers can transparently migrate.
pub fn decrypt_from_storage(bytes: &[u8]) -> Result<(Vec<u8>, bool), String> {
    if !is_encrypted(bytes) {
        return Ok((bytes.to_vec(), false));
    }
    #[cfg(target_os = "windows")]
    {
        let key = windows_key::get_existing_key()?;
        decrypt_with_key(&key, bytes).map(|pt| (pt, true))
    }
    #[cfg(not(target_os = "windows"))]
    {
        Err(
            "Encrypted history file was created on Windows and cannot be decrypted here"
                .to_string(),
        )
    }
}

#[cfg(target_os = "windows")]
mod windows_key {
    use crate::core::storage;
    use aes_gcm::aead::rand_core::RngCore;
    use aes_gcm::aead::OsRng;
    use parking_lot::Mutex;
    use std::io::ErrorKind;
    use std::path::{Path, PathBuf};
    use std::ptr;
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{
        CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB,
    };

    const MAX_KEY_FILE_SIZE: u64 = 64 * 1024;
    static MASTER_KEY: Mutex<Option<[u8; 32]>> = Mutex::new(None);

    enum KeyRead {
        Missing,
        Valid([u8; 32]),
        Corrupt(String),
    }

    fn key_path() -> PathBuf {
        storage::app_data_dir().join("history.key")
    }

    fn backup_path() -> PathBuf {
        storage::app_data_dir().join("history.key.bak")
    }

    pub fn get_or_init_key() -> Result<[u8; 32], String> {
        get_key(true)
    }

    pub fn get_existing_key() -> Result<[u8; 32], String> {
        get_key(false)
    }

    fn get_key(create_if_missing: bool) -> Result<[u8; 32], String> {
        let mut guard = MASTER_KEY.lock();
        if let Some(key) = *guard {
            return Ok(key);
        }
        let key = load_or_create_key_at(&key_path(), &backup_path(), create_if_missing)?;
        *guard = Some(key);
        Ok(key)
    }

    fn read_sealed_key(path: &Path) -> KeyRead {
        let meta = match std::fs::symlink_metadata(path) {
            Ok(meta) => meta,
            Err(e) if e.kind() == ErrorKind::NotFound => return KeyRead::Missing,
            Err(e) => return KeyRead::Corrupt(format!("Failed to inspect key file {path:?}: {e}")),
        };
        if !meta.file_type().is_file() || meta.len() > MAX_KEY_FILE_SIZE {
            return KeyRead::Corrupt(format!("Invalid encryption key file: {path:?}"));
        }
        let sealed = match std::fs::read(path) {
            Ok(bytes) => bytes,
            Err(e) if e.kind() == ErrorKind::NotFound => return KeyRead::Missing,
            Err(e) => return KeyRead::Corrupt(format!("Failed to read key file {path:?}: {e}")),
        };
        let raw = match dpapi_unprotect(&sealed) {
            Ok(raw) => raw,
            Err(e) => return KeyRead::Corrupt(e),
        };
        match raw.try_into() {
            Ok(key) => KeyRead::Valid(key),
            Err(_) => KeyRead::Corrupt("Decrypted master key has invalid length".to_string()),
        }
    }

    pub(crate) fn load_or_create_key_at(
        key_path: &Path,
        backup_path: &Path,
        create_if_missing: bool,
    ) -> Result<[u8; 32], String> {
        let primary_err = match read_sealed_key(key_path) {
            KeyRead::Valid(key) => {
                if !backup_path.exists() {
                    if let Ok(sealed) = std::fs::read(key_path) {
                        let _ = storage::atomic_write_without_backup(backup_path, &sealed);
                    }
                }
                return Ok(key);
            }
            KeyRead::Missing => None,
            KeyRead::Corrupt(err) => Some(err),
        };

        let backup_err = match read_sealed_key(backup_path) {
            KeyRead::Valid(key) => {
                if let Ok(sealed) = std::fs::read(backup_path) {
                    let _ = storage::atomic_write_without_backup(key_path, &sealed);
                }
                crate::core::log::write_log(&format!(
                    "Recovered master key {key_path:?} from backup {backup_path:?}"
                ));
                return Ok(key);
            }
            KeyRead::Missing => None,
            KeyRead::Corrupt(err) => Some(err),
        };

        if let Some(err) = primary_err.or(backup_err) {
            return Err(err);
        }

        if !create_if_missing {
            return Err(format!("Encryption key file missing: {key_path:?}"));
        }

        let mut key = [0u8; 32];
        OsRng.fill_bytes(&mut key);
        let sealed = dpapi_protect(&key)?;
        storage::atomic_write_without_backup(key_path, &sealed)?;
        storage::atomic_write_without_backup(backup_path, &sealed)?;
        Ok(key)
    }

    pub(crate) fn dpapi_protect(data: &[u8]) -> Result<Vec<u8>, String> {
        let input = CRYPT_INTEGER_BLOB {
            cbData: u32::try_from(data.len()).map_err(|_| "DPAPI input too large".to_string())?,
            pbData: data.as_ptr().cast_mut(),
        };
        let mut output = CRYPT_INTEGER_BLOB {
            cbData: 0,
            pbData: ptr::null_mut(),
        };
        let ok = unsafe {
            CryptProtectData(
                &input,
                ptr::null(),
                ptr::null(),
                ptr::null_mut(),
                ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        };
        if ok == 0 {
            return Err(format!(
                "DPAPI CryptProtectData failed: {}",
                std::io::Error::last_os_error()
            ));
        }
        let slice = unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize) };
        let result = slice.to_vec();
        unsafe {
            LocalFree(output.pbData.cast());
        }
        Ok(result)
    }

    pub(crate) fn dpapi_unprotect(data: &[u8]) -> Result<Vec<u8>, String> {
        let input = CRYPT_INTEGER_BLOB {
            cbData: u32::try_from(data.len()).map_err(|_| "DPAPI input too large".to_string())?,
            pbData: data.as_ptr().cast_mut(),
        };
        let mut output = CRYPT_INTEGER_BLOB {
            cbData: 0,
            pbData: ptr::null_mut(),
        };
        let ok = unsafe {
            CryptUnprotectData(
                &input,
                ptr::null_mut(),
                ptr::null(),
                ptr::null_mut(),
                ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        };
        if ok == 0 {
            return Err(format!(
                "DPAPI CryptUnprotectData failed: {}",
                std::io::Error::last_os_error()
            ));
        }
        let slice = unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize) };
        let result = slice.to_vec();
        unsafe {
            LocalFree(output.pbData.cast());
        }
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aes_gcm_round_trips_and_rejects_tampering() {
        let key = [0x42u8; 32];
        let plaintext = b"secret clipboard payload";
        let encrypted = encrypt_with_key(&key, plaintext).unwrap();
        assert!(is_encrypted(&encrypted));
        assert_ne!(&encrypted[..], plaintext);

        let decrypted = decrypt_with_key(&key, &encrypted).unwrap();
        assert_eq!(decrypted, plaintext);

        // Wrong key must fail authentication.
        let wrong_key = [0x24u8; 32];
        assert!(decrypt_with_key(&wrong_key, &encrypted).is_err());

        // Tampered ciphertext must fail authentication.
        let mut tampered = encrypted.clone();
        let last = tampered.len() - 1;
        tampered[last] ^= 0xff;
        assert!(decrypt_with_key(&key, &tampered).is_err());

        // Truncated payload must fail cleanly.
        assert!(decrypt_with_key(&key, b"CLIPENC1short").is_err());
    }

    #[test]
    fn plaintext_passes_through_decrypt_from_storage() {
        let legacy = br#"[{"id":1}]"#;
        let (out, was_encrypted) = decrypt_from_storage(legacy).unwrap();
        assert!(!was_encrypted);
        assert_eq!(out, legacy);
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn windows_dpapi_round_trips() {
        let secret = [0x5au8; 32];
        let sealed = windows_key::dpapi_protect(&secret).unwrap();
        assert_ne!(sealed.as_slice(), &secret);
        let unsealed = windows_key::dpapi_unprotect(&sealed).unwrap();
        assert_eq!(unsealed.as_slice(), &secret);
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn windows_master_key_creates_backup_and_recovers_without_caching_failure() {
        let dir = std::env::temp_dir().join(format!(
            "cliphist-key-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let primary = dir.join("history.key");
        let backup = dir.join("history.key.bak");

        // Missing on read-only path fails without creating a new key, and can succeed once created.
        assert!(windows_key::load_or_create_key_at(&primary, &backup, false).is_err());
        assert!(!primary.exists());
        assert!(!backup.exists());

        let created = windows_key::load_or_create_key_at(&primary, &backup, true).unwrap();
        assert!(primary.exists());
        assert!(backup.exists());

        // Corrupt primary -> recovers from backup and heals primary.
        std::fs::write(&primary, b"corrupt-key").unwrap();
        let recovered = windows_key::load_or_create_key_at(&primary, &backup, false).unwrap();
        assert_eq!(recovered, created);
        assert_eq!(
            windows_key::load_or_create_key_at(&primary, &backup, false).unwrap(),
            created
        );

        // Missing primary -> recovers from backup.
        std::fs::remove_file(&primary).unwrap();
        let recovered_again = windows_key::load_or_create_key_at(&primary, &backup, false).unwrap();
        assert_eq!(recovered_again, created);
        assert!(primary.exists());

        // Both corrupt -> errors instead of overwriting keys.
        std::fs::write(&primary, b"bad1").unwrap();
        std::fs::write(&backup, b"bad2").unwrap();
        assert!(windows_key::load_or_create_key_at(&primary, &backup, true).is_err());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
