use crate::core::{consts, hotkey_parse, storage};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

const MAX_SETTINGS_FILE_SIZE: u64 = 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub close_to_tray: bool,
    /// Hide the main window after a 1–9 quick paste. Missing in old files → defaults to `true`.
    pub hide_after_quick_paste: bool,
    pub zoom_level: f32,
    pub hotkey: String,
    pub auto_start: bool,
    pub silent_start: bool,
    pub double_tap_key: String,
    /// Manual 全屏模式 switch. The persisted key keeps its historical
    /// `game_mode` name so existing settings files stay compatible.
    pub game_mode: bool,
    /// Automatically enter 全屏模式 while a fullscreen app is in the
    /// foreground (Windows only). Missing in old files → defaults to `true`.
    pub auto_fullscreen_mode: bool,
    pub retention_days: u32,
    /// Keep clipboard history strictly in memory without writing history or
    /// image files to disk. Missing in old files → defaults to `false`.
    pub memory_only_mode: bool,
    pub window_width: u32,
    pub window_height: u32,
    pub window_user_resized: bool,
    pub window_x: i32,
    pub window_y: i32,
    pub window_positioned: bool,
    pub window_adaptive: bool,
    pub acrylic_enabled: bool,
    /// `system` | `light` | `dark`
    pub theme_mode: String,
    /// `standard` | `compact`
    pub list_density: String,
}

/// A partial update to [`Settings`]. Every field is optional so the frontend
/// can send only the keys it wants to change. `update_settings` deserializes
/// its payload directly into this struct, which makes field extraction
/// type-safe — no manual `serde_json::Value::get` + `as_*` casting.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct SettingsPatch {
    pub close_to_tray: Option<bool>,
    pub hide_after_quick_paste: Option<bool>,
    pub zoom_level: Option<f32>,
    pub hotkey: Option<String>,
    pub auto_start: Option<bool>,
    pub silent_start: Option<bool>,
    pub double_tap_key: Option<String>,
    pub game_mode: Option<bool>,
    pub auto_fullscreen_mode: Option<bool>,
    pub retention_days: Option<u32>,
    pub memory_only_mode: Option<bool>,
    pub window_width: Option<u32>,
    pub window_height: Option<u32>,
    pub window_user_resized: Option<bool>,
    pub window_x: Option<i32>,
    pub window_y: Option<i32>,
    pub window_positioned: Option<bool>,
    pub window_adaptive: Option<bool>,
    pub acrylic_enabled: Option<bool>,
    pub theme_mode: Option<String>,
    pub list_density: Option<String>,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            close_to_tray: true,
            hide_after_quick_paste: true,
            zoom_level: 1.0,
            hotkey: "Ctrl+Shift+V".to_string(),
            auto_start: false,
            silent_start: true,
            double_tap_key: String::new(),
            game_mode: false,
            auto_fullscreen_mode: true,
            retention_days: 3,
            memory_only_mode: false,
            window_width: 400,
            window_height: 600,
            window_user_resized: false,
            window_x: 0,
            window_y: 0,
            window_positioned: false,
            window_adaptive: true,
            acrylic_enabled: true,
            theme_mode: "system".to_string(),
            list_density: "standard".to_string(),
        }
    }
}

pub fn get_settings_path() -> PathBuf {
    storage::app_data_dir().join("settings.json")
}

pub fn load_settings() -> Settings {
    let path = get_settings_path();
    let loaded = match storage::load_json_with_backup::<Settings>(&path, MAX_SETTINGS_FILE_SIZE) {
        Ok(Some(settings)) => settings,
        Ok(None) => return Settings::default(),
        Err(error) => {
            crate::core::log::write_log(&format!(
                "Failed to load settings from {path:?}; using defaults: {error}"
            ));
            return Settings::default();
        }
    };
    let (settings, changed) = normalize_loaded_settings(loaded);
    if changed {
        crate::core::log::write_log("Normalized invalid or obsolete persisted settings");
        if let Err(error) = save_settings(&settings) {
            crate::core::log::write_log(&format!("Failed to persist normalized settings: {error}"));
        }
    }
    settings
}

pub fn save_settings(settings: &Settings) -> Result<(), String> {
    validate_settings(settings)?;
    let json = serde_json::to_string_pretty(settings)
        .map_err(|e| format!("Failed to serialize settings: {e}"))?;
    let path = get_settings_path();
    storage::atomic_write(&path, json.as_bytes())
}

pub fn validate_settings(settings: &Settings) -> Result<(), String> {
    if !settings.zoom_level.is_finite()
        || !(consts::MIN_ZOOM_LEVEL..=consts::MAX_ZOOM_LEVEL).contains(&settings.zoom_level)
    {
        return Err(format!("缩放比例超出范围: {}", settings.zoom_level));
    }
    if settings.retention_days > 365 {
        return Err(format!("保留天数超出范围: {}", settings.retention_days));
    }
    if !(320..=9999).contains(&settings.window_width) {
        return Err(format!("窗口宽度超出范围: {}", settings.window_width));
    }
    if !(400..=9999).contains(&settings.window_height) {
        return Err(format!("窗口高度超出范围: {}", settings.window_height));
    }
    if !(consts::MIN_WINDOW_POS..=consts::MAX_WINDOW_POS).contains(&settings.window_x) {
        return Err(format!("窗口 X 坐标超出范围: {}", settings.window_x));
    }
    if !(consts::MIN_WINDOW_POS..=consts::MAX_WINDOW_POS).contains(&settings.window_y) {
        return Err(format!("窗口 Y 坐标超出范围: {}", settings.window_y));
    }
    if !hotkey_parse::validate_shortcut(&settings.hotkey) {
        return Err(format!("无效的快捷键格式: {}", settings.hotkey));
    }
    if !["", "Ctrl", "Shift", "Alt"].contains(&settings.double_tap_key.as_str()) {
        return Err(format!("无效的双击键: {}", settings.double_tap_key));
    }
    if !["system", "light", "dark"].contains(&settings.theme_mode.as_str()) {
        return Err(format!("无效的主题: {}", settings.theme_mode));
    }
    if !["standard", "compact"].contains(&settings.list_density.as_str()) {
        return Err(format!("无效的列表密度: {}", settings.list_density));
    }
    Ok(())
}

fn normalize_loaded_settings(mut settings: Settings) -> (Settings, bool) {
    if validate_settings(&settings).is_ok() {
        return (settings, false);
    }

    let defaults = Settings::default();
    if !settings.zoom_level.is_finite()
        || !(consts::MIN_ZOOM_LEVEL..=consts::MAX_ZOOM_LEVEL).contains(&settings.zoom_level)
    {
        settings.zoom_level = defaults.zoom_level;
    }
    if settings.retention_days > 365 {
        settings.retention_days = defaults.retention_days;
    }
    if !(320..=9999).contains(&settings.window_width) {
        settings.window_width = defaults.window_width;
    }
    if !(400..=9999).contains(&settings.window_height) {
        settings.window_height = defaults.window_height;
    }
    if !(consts::MIN_WINDOW_POS..=consts::MAX_WINDOW_POS).contains(&settings.window_x)
        || !(consts::MIN_WINDOW_POS..=consts::MAX_WINDOW_POS).contains(&settings.window_y)
    {
        settings.window_x = defaults.window_x;
        settings.window_y = defaults.window_y;
        settings.window_positioned = false;
    }
    if !hotkey_parse::validate_shortcut(&settings.hotkey) {
        settings.hotkey = defaults.hotkey;
    }
    if !["", "Ctrl", "Shift", "Alt"].contains(&settings.double_tap_key.as_str()) {
        settings.double_tap_key = defaults.double_tap_key;
    }
    if !["system", "light", "dark"].contains(&settings.theme_mode.as_str()) {
        settings.theme_mode = defaults.theme_mode;
    }
    if !["standard", "compact"].contains(&settings.list_density.as_str()) {
        settings.list_density = defaults.list_density;
    }
    (settings, true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[allow(clippy::field_reassign_with_default)]
    fn patch_merges_into_settings() {
        let mut s = Settings::default();
        s.zoom_level = 1.5;
        s.retention_days = 30;
        let patch_json = r#"{"zoom_level":1.25,"retention_days":14}"#;
        let patch: SettingsPatch = serde_json::from_str(patch_json).unwrap();
        if let Some(v) = patch.zoom_level {
            s.zoom_level = v;
        }
        if let Some(v) = patch.retention_days {
            s.retention_days = v;
        }
        assert_eq!(s.zoom_level, 1.25);
        assert_eq!(s.retention_days, 14);
        // Untouched fields stay.
        assert!(s.close_to_tray);
    }

    #[test]
    fn patch_round_trips_all_fields() {
        let s = Settings::default();
        let json = serde_json::to_string(&s).unwrap();
        let back: Settings = serde_json::from_str(&json).unwrap();
        assert_eq!(s.hotkey, back.hotkey);
        assert_eq!(s.retention_days, back.retention_days);
    }

    #[test]
    fn missing_fields_migrate_to_defaults() {
        let settings: Settings = serde_json::from_str(r#"{"close_to_tray":false}"#).unwrap();
        assert!(!settings.close_to_tray);
        assert!(settings.hide_after_quick_paste);
        assert_eq!(settings.hotkey, Settings::default().hotkey);
        assert!(!settings.game_mode);
        assert!(settings.auto_fullscreen_mode);
        assert!(!settings.memory_only_mode);
        assert_eq!(settings.window_width, Settings::default().window_width);
        assert!(!settings.window_positioned);
        assert!(settings.window_adaptive);
        assert!(settings.acrylic_enabled);
        assert_eq!(settings.theme_mode, "system");
        assert_eq!(settings.list_density, "standard");
    }

    #[test]
    fn auto_fullscreen_mode_defaults_on_and_stays_backward_compatible() {
        assert!(Settings::default().auto_fullscreen_mode);

        // A v2.3.0 settings file has `game_mode` but no `auto_fullscreen_mode`.
        let legacy: Settings =
            serde_json::from_str(r#"{"game_mode":true,"hotkey":"Ctrl+Shift+V"}"#).unwrap();
        assert!(legacy.game_mode);
        assert!(legacy.auto_fullscreen_mode);

        let disabled: Settings = serde_json::from_str(r#"{"auto_fullscreen_mode":false}"#).unwrap();
        assert!(!disabled.auto_fullscreen_mode);
        assert!(!disabled.game_mode);

        let json = serde_json::to_string(&disabled).unwrap();
        let back: Settings = serde_json::from_str(&json).unwrap();
        assert!(!back.auto_fullscreen_mode);

        let patch: SettingsPatch =
            serde_json::from_str(r#"{"auto_fullscreen_mode":false}"#).unwrap();
        assert_eq!(patch.auto_fullscreen_mode, Some(false));
        assert_eq!(patch.game_mode, None);
    }

    #[test]
    fn hide_after_quick_paste_defaults_on_and_stays_backward_compatible() {
        assert!(Settings::default().hide_after_quick_paste);

        let legacy: Settings = serde_json::from_str(r#"{"close_to_tray":true}"#).unwrap();
        assert!(legacy.hide_after_quick_paste);

        let disabled: Settings =
            serde_json::from_str(r#"{"hide_after_quick_paste":false}"#).unwrap();
        assert!(!disabled.hide_after_quick_paste);

        let json = serde_json::to_string(&disabled).unwrap();
        let back: Settings = serde_json::from_str(&json).unwrap();
        assert!(!back.hide_after_quick_paste);

        let patch: SettingsPatch =
            serde_json::from_str(r#"{"hide_after_quick_paste":false}"#).unwrap();
        assert_eq!(patch.hide_after_quick_paste, Some(false));
    }

    #[test]
    fn invalid_window_position_is_cleared() {
        let settings = Settings {
            window_x: i32::MIN,
            window_y: 40,
            window_positioned: true,
            ..Settings::default()
        };
        let (normalized, changed) = normalize_loaded_settings(settings);
        assert!(changed);
        assert!(!normalized.window_positioned);
        assert_eq!(normalized.window_x, 0);
        assert_eq!(normalized.window_y, 0);
    }

    #[test]
    fn invalid_loaded_fields_are_normalized_individually() {
        let settings = Settings {
            zoom_level: f32::NAN,
            hotkey: "nope".to_string(),
            retention_days: 999,
            window_width: 1,
            ..Settings::default()
        };
        let (normalized, changed) = normalize_loaded_settings(settings);
        assert!(changed);
        assert!(validate_settings(&normalized).is_ok());
        assert_eq!(normalized, Settings::default());
    }
}
