//! Run with `nix develop .#window --command cargo test -p techne-cli
//! --test capture -- --ignored --nocapture`. Never touches the real desktop.
#![cfg(feature = "window")]

use std::{path::Path, process::Command};
use techne_editor::images::{Image, decode};

fn image(dir: &Path, name: &str) -> Image {
    let path = dir.join(name);
    decode(&path, &std::fs::read(&path).unwrap()).unwrap()
}

#[cfg(feature = "desktop")]
fn desktop_scenario(script: &str) -> (tempfile::TempDir, std::path::PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let dir =
        std::env::var_os("TECHNE_CAPTURE_ARTIFACTS").map(std::path::PathBuf::from).unwrap_or_else(|| temp.path().to_owned()).join(script);
    std::fs::create_dir_all(&dir).unwrap();
    let status = Command::new(env!("CARGO_BIN_EXE_techne"))
        .arg("run")
        .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("../techne-desktop").join(format!("{script}.scm")))
        .arg(&dir)
        .env("TECHNE_NO_INIT", "1")
        .env("XDG_STATE_HOME", temp.path())
        .status()
        .unwrap();
    assert!(status.success());
    (temp, dir)
}

#[cfg(feature = "desktop")]
#[test]
fn guest_and_unsaved_edit_survive_editor_crash() {
    desktop_scenario("recovery");
}

#[cfg(feature = "desktop")]
#[test]
fn private_wayland_display_matches_editor_pixels() {
    let (_temp, dir) = desktop_scenario("capture");
    let native = image(&dir, "native.png");
    assert_eq!(native.size(), (1600, 1000));
    assert!(native.0.rgba == image(&dir, "desktop.png").0.rgba, "editor and private display disagree");
    assert!(native.0.rgba != image(&dir, "split.png").0.rgba);
    assert_eq!(image(&dir, "resized.png").size(), (1003, 701));
    let popup = image(&dir, "popup.png");
    assert!(popup.0.rgba != image(&dir, "resized.png").0.rgba);
    assert!(popup.0.rgba == image(&dir, "popup-native.png").0.rgba);
}

#[test]
#[ignore = "needs headless sway, grim, wtype and window runtime libraries"]
fn screenshots_and_bounded_recording_in_a_real_window() {
    let temp = tempfile::tempdir().unwrap();
    let dir = std::env::var_os("TECHNE_CAPTURE_ARTIFACTS").map(std::path::PathBuf::from).unwrap_or_else(|| temp.path().to_owned());
    std::fs::create_dir_all(&dir).unwrap();
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let binary = env!("CARGO_BIN_EXE_techne");
    let output = Command::new(binary)
        .args([
            "run",
            root.join("crates/techne-window/headless.scm").to_str().unwrap(),
            binary,
            "run",
            root.join("crates/techne-window/capture-test.scm").to_str().unwrap(),
            binary,
            dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}\n{}\nartifacts: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr),
        dir.display()
    );
    let native = image(&dir, "split.png");
    let compositor = image(&dir, "compositor.png");
    assert_eq!(native.size(), (1600, 1000));
    assert_eq!(native.size(), compositor.size());
    assert!(native.0.rgba == compositor.0.rgba, "native and compositor pixels differ");
    assert_eq!(image(&dir, "resized.png").size(), (1003, 701));
    let interactive = image(&dir, "interactive.png");
    assert_eq!(interactive.size(), native.size());
    let popup = image(&dir, "popup.png");
    assert!(native.0.rgba != popup.0.rgba, "the minibuffer popup must be present");
    assert!(interactive.0.rgba != popup.0.rgba, "M-x must replace the screenshot file reader, not leave a stale minibuffer");
    for n in 0..3 {
        assert_eq!(image(&dir, &format!("recording/{n:06}.png")).size(), native.size());
    }
    assert!(!dir.join("missing/frame.png").exists());
    assert!(!dir.read_dir().unwrap().any(|e| e.unwrap().file_name().to_string_lossy().contains(".capture-")));
    println!("Inspected captures can be retained with TECHNE_CAPTURE_ARTIFACTS; native pixels match grim exactly.");
}
