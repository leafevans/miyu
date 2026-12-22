// SPDX-License-Identifier: MPL-2.0
//! Embedded SVG icon assets for the Miyu desktop UI.
//!
//! The icons are unmodified Lucide v1.94.0 SVGs (ISC; Feather-derived subset MIT);
//! see `assets/icons/LICENSE` and `THIRD_PARTY_NOTICES.md`.

use std::borrow::Cow;

use gpui::{AssetSource, Result, SharedString};

pub struct Assets;

const ICONS: &[(&str, &[u8])] = &[
    (
        "art/koro_scene_8x.png",
        include_bytes!("../assets/art/koro_scene_8x.png"),
    ),
    (
        "icons/brand.svg",
        include_bytes!("../assets/icons/brand.svg"),
    ),
    (
        "icons/camera.svg",
        include_bytes!("../assets/icons/camera.svg"),
    ),
    (
        "icons/arrow-up.svg",
        include_bytes!("../assets/icons/arrow-up.svg"),
    ),
    (
        "icons/check.svg",
        include_bytes!("../assets/icons/check.svg"),
    ),
    (
        "icons/chevron-down.svg",
        include_bytes!("../assets/icons/chevron-down.svg"),
    ),
    (
        "icons/chevron-left.svg",
        include_bytes!("../assets/icons/chevron-left.svg"),
    ),
    (
        "icons/chevron-right.svg",
        include_bytes!("../assets/icons/chevron-right.svg"),
    ),
    (
        "icons/chevron-up.svg",
        include_bytes!("../assets/icons/chevron-up.svg"),
    ),
    ("icons/copy.svg", include_bytes!("../assets/icons/copy.svg")),
    (
        "icons/fast-forward.svg",
        include_bytes!("../assets/icons/fast-forward.svg"),
    ),
    (
        "icons/folder-open.svg",
        include_bytes!("../assets/icons/folder-open.svg"),
    ),
    (
        "icons/folder.svg",
        include_bytes!("../assets/icons/folder.svg"),
    ),
    (
        "icons/house.svg",
        include_bytes!("../assets/icons/house.svg"),
    ),
    ("icons/info.svg", include_bytes!("../assets/icons/info.svg")),
    (
        "icons/keyboard.svg",
        include_bytes!("../assets/icons/keyboard.svg"),
    ),
    (
        "icons/library.svg",
        include_bytes!("../assets/icons/library.svg"),
    ),
    (
        "icons/minus.svg",
        include_bytes!("../assets/icons/minus.svg"),
    ),
    (
        "icons/monitor.svg",
        include_bytes!("../assets/icons/monitor.svg"),
    ),
    ("icons/moon.svg", include_bytes!("../assets/icons/moon.svg")),
    (
        "icons/pause.svg",
        include_bytes!("../assets/icons/pause.svg"),
    ),
    ("icons/play.svg", include_bytes!("../assets/icons/play.svg")),
    ("icons/plus.svg", include_bytes!("../assets/icons/plus.svg")),
    (
        "icons/refresh-cw.svg",
        include_bytes!("../assets/icons/refresh-cw.svg"),
    ),
    (
        "icons/rotate-ccw.svg",
        include_bytes!("../assets/icons/rotate-ccw.svg"),
    ),
    ("icons/save.svg", include_bytes!("../assets/icons/save.svg")),
    (
        "icons/sliders-horizontal.svg",
        include_bytes!("../assets/icons/sliders-horizontal.svg"),
    ),
    (
        "icons/sparkles.svg",
        include_bytes!("../assets/icons/sparkles.svg"),
    ),
    (
        "icons/square.svg",
        include_bytes!("../assets/icons/square.svg"),
    ),
    ("icons/sun.svg", include_bytes!("../assets/icons/sun.svg")),
    (
        "icons/trash-2.svg",
        include_bytes!("../assets/icons/trash-2.svg"),
    ),
    (
        "icons/triangle-alert.svg",
        include_bytes!("../assets/icons/triangle-alert.svg"),
    ),
    (
        "icons/volume-2.svg",
        include_bytes!("../assets/icons/volume-2.svg"),
    ),
    (
        "icons/volume-x.svg",
        include_bytes!("../assets/icons/volume-x.svg"),
    ),
    ("icons/x.svg", include_bytes!("../assets/icons/x.svg")),
];

impl AssetSource for Assets {
    fn load(&self, path: &str) -> Result<Option<Cow<'static, [u8]>>> {
        Ok(ICONS
            .iter()
            .find(|(name, _)| *name == path)
            .map(|(_, bytes)| Cow::Borrowed(*bytes)))
    }

    fn list(&self, path: &str) -> Result<Vec<SharedString>> {
        let prefix = format!("{path}/");
        Ok(ICONS
            .iter()
            .filter(|(name, _)| name.starts_with(&prefix))
            .map(|(name, _)| SharedString::from(*name))
            .collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;

    #[test]
    fn icon_asset_names_are_unique() {
        let unique: BTreeSet<&str> = ICONS.iter().map(|(name, _)| *name).collect();
        assert_eq!(unique.len(), ICONS.len(), "duplicate asset path in ICONS");
    }

    #[test]
    fn every_svg_on_disk_is_embedded_and_loads() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("assets")
            .join("icons");
        let mut on_disk = BTreeSet::new();
        for entry in std::fs::read_dir(&dir).expect("read assets/icons") {
            let name = entry
                .expect("dir entry")
                .file_name()
                .to_string_lossy()
                .into_owned();
            if name.ends_with(".svg") {
                on_disk.insert(format!("icons/{name}"));
            }
        }
        assert!(!on_disk.is_empty());
        let embedded: BTreeSet<String> = ICONS
            .iter()
            .map(|(name, _)| (*name).to_string())
            .filter(|name| name.starts_with("icons/"))
            .collect();
        assert_eq!(
            embedded, on_disk,
            "every bundled SVG must be embedded and listed in assets.rs"
        );
        for name in &on_disk {
            let bytes = Assets
                .load(name)
                .expect("asset load must not error")
                .unwrap_or_else(|| panic!("{name} missing from embedded assets"));
            assert!(
                String::from_utf8_lossy(&bytes).contains("<svg"),
                "{name} does not look like an SVG"
            );
        }
    }

    #[test]
    fn every_icon_constant_points_at_an_embedded_asset() {
        let source = include_str!("icons.rs");
        let mut checked = 0;
        for line in source.lines() {
            let line = line.trim();
            let Some(rest) = line.strip_prefix("pub const ") else {
                continue;
            };
            let Some((_, value)) = rest.split_once(": &str = \"") else {
                continue;
            };
            let Some(path) = value.strip_suffix("\";") else {
                continue;
            };
            let loaded = Assets
                .load(path)
                .expect("asset load must not error")
                .unwrap_or_else(|| panic!("icon constant points at missing asset: {path}"));
            assert!(!loaded.is_empty(), "{path} is empty");
            checked += 1;
        }
        assert_eq!(checked, 35, "expected every icon constant to be inspected");
    }

    #[test]
    fn list_returns_assets_under_the_requested_prefix_only() {
        let icons = Assets.list("icons").expect("list icons");
        assert_eq!(icons.len(), 34);
        assert!(icons.iter().all(|name| name.starts_with("icons/")));
        assert!(icons.iter().any(|name| name == "icons/play.svg"));
        let art = Assets.list("art").expect("list art");
        assert_eq!(
            art.iter().map(|name| name.as_ref()).collect::<Vec<_>>(),
            vec!["art/koro_scene_8x.png"]
        );
        assert!(Assets.list("missing").expect("list missing").is_empty());
        assert!(
            Assets
                .load("icons/does-not-exist.svg")
                .expect("load missing")
                .is_none()
        );
        assert!(
            Assets
                .load("art/koro_scene_8x.png")
                .expect("load art")
                .is_some()
        );
    }
}
