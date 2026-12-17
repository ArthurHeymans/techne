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
    let binary = env!("CARGO_BIN_EXE_techne");
    let mut command = Command::new(binary);
    if script == "nested" {
        command.arg("run").arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("../techne-window/headless.scm")).arg(binary);
    }
    if script == "launcher" {
        command.env("XDG_DATA_HOME", &dir).env("XDG_DATA_DIRS", dir.join("empty"));
    }
    let status = command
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
fn output_protocols_follow_a_resize() {
    desktop_scenario("output");
}

#[cfg(feature = "desktop")]
#[test]
#[ignore = "needs Foot and the window shell"]
fn launch_from_a_guest_and_restart_the_editor() {
    desktop_scenario("launcher");
}

#[cfg(feature = "desktop")]
#[test]
fn primary_selection_reaches_a_second_client() {
    desktop_scenario("selection");
}

#[cfg(feature = "desktop")]
#[test]
#[ignore = "needs the GTK demo in the window shell"]
fn gtk_menu_accepts_keyboard_and_pointer_input() {
    let (_temp, dir) = desktop_scenario("menu");
    let before = image(&dir, "closed.png");
    let open = image(&dir, "menu.png");
    assert_eq!(before.size(), open.size());
    let [x, y, w, h]: [usize; 4] = std::fs::read_to_string(dir.join("menu.rect"))
        .unwrap()
        .split_whitespace()
        .map(|s| s.parse().unwrap())
        .collect::<Vec<_>>()
        .try_into()
        .unwrap();
    let (width, height) = open.size();
    assert!(x + w <= width as usize && y + h <= height as usize);
    // Surface metadata and hit testing alone can't prove we painted the menu.
    assert!(
        (y..y + h).any(|row| {
            let start = 4 * (row * width as usize + x);
            let span = start..start + 4 * w;
            before.0.rgba[span.clone()] != open.0.rgba[span]
        }),
        "popup rectangle did not change"
    );
}

#[cfg(feature = "desktop")]
#[test]
#[ignore = "needs Foot and the window shell"]
fn two_outputs_share_clients_but_not_splits() {
    desktop_scenario("outputs");
}

#[cfg(feature = "desktop")]
#[test]
#[ignore = "needs headless sway and grim"]
fn nested_readback_agrees_with_host() {
    let (_temp, dir) = desktop_scenario("nested");
    let nested = image(&dir, "nested.png");
    let host = image(&dir, "host.png");
    assert_eq!(host.size(), nested.size());
    assert!(nested.0.rgba == host.0.rgba, "nested readback differs from host output");
}

#[cfg(feature = "desktop")]
#[test]
fn guest_and_unsaved_edit_survive_editor_crash() {
    let (_temp, dir) = desktop_scenario("recovery");
    let output = image(&dir, "before.png");
    let canvas = image(&dir, "canvas.png");
    assert_eq!(output.size(), canvas.size());
    assert!(output.0.rgba != canvas.0.rgba, "isolated canvas must exclude the terminal above it");
}

#[cfg(feature = "desktop")]
#[test]
fn private_wayland_display_matches_editor_pixels() {
    let (_temp, dir) = desktop_scenario("capture");
    let native = image(&dir, "native.png");
    assert_eq!(native.size(), (1600, 1000));
    assert!(native.0.rgba == image(&dir, "desktop.png").0.rgba, "editor and private display disagree");
    assert!(image(&dir, "split-native.png").0.rgba == image(&dir, "split.png").0.rgba, "split readback differs");
    assert_eq!(image(&dir, "resized.png").size(), (1003, 701));
    let popup = image(&dir, "popup.png");
    assert_eq!(popup.size(), (1003, 701));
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
