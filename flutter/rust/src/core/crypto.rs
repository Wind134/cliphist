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
    encrypt_with_key(key, plaintext)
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
        let key = windows_key::get_or_init_key()?;
        decrypt_with_key(key, bytes).map(|pt| (pt, true))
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
    use std::path::PathBuf;
    use std::ptr;
    use std::sync::OnceLock;
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{
        CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB,
    };

    const MAX_KEY_FILE_SIZE: u64 = 64 * 1024;
    static MASTER_KEY: OnceLock<Result<[u8; 32], String>> = OnceLock::new();

    fn key_path() -> PathBuf {
        storage::app_data_dir().join("history.key")
    }

    pub fn get_or_init_key() -> Result<&'static [u8; 32], String> {
        MASTER_KEY
            .get_or_init(load_or_create_key)
            .as_ref()
            .map_err(Clone::clone)
    }

    fn load_or_create_key() -> Result<[u8; 32], String> {
        let path = key_path();
        if path.exists() {
            let meta = std::fs::symlink_metadata(&path)
                .map_err(|e| format!("Failed to inspect key file {path:?}: {e}"))?;
            if !meta.file_type().is_file() || meta.len() > MAX_KEY_FILE_SIZE {
                return Err(format!("Invalid encryption key file: {path:?}"));
            }
            let sealed = std::fs::read(&path)
                .map_err(|e| format!("Failed to read key file {path:?}: {e}"))?;
            let raw = dpapi_unprotect(&sealed)?;
            return raw
                .try_into()
                .map_err(|_| "Decrypted master key has invalid length".to_string());
        }

        let mut key = [0u8; 32];
        OsRng.fill_bytes(&mut key);
        let sealed = dpapi_protect(&key)?;
        storage::atomic_write_without_backup(&path, &sealed)?;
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
}
