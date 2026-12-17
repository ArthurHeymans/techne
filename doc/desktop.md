# Wayland desktops

## Native Linux session

Run from a free login VT as your normal user. Use the DRM primary node
for the GPU connected to your monitors, not its render node. For example:

```sh
nix develop .#window
cargo build -p techne-cli --features kms
TECHNE_OUTPUTS=DP-6,DP-4 target/debug/techne desktop --kms /dev/dri/card2 README.md -- foot
```

Techne takes the seat through libseat, drives KMS directly and reads
keyboards and pointers through libinput. No parent compositor is involved.
`Ctrl+Alt+F1` through `Ctrl+Alt+F12` ask the seat to change VTs. Switching
away pauses the display and input, not the applications. **There is no
screen lock.** Do not leave an unattended session on another VT.

`TECHNE_OUTPUTS` names the connectors to enable, left to right. Omit it
for all connected outputs in probe order. The `(techne monitors)` library
chooses modes and assigns a separate display controller to each connector.
The layout is fixed at startup, on one GPU. Restarting the compositor to
change monitors disconnects every client.

To exercise the seat without switching the host VT, build the debug binary
as above and boot the disposable NixOS VM from the checkout root. It needs
KVM and a render node that supports EGL. Choose a free monitor socket:

```sh
nix build .#kms-vm
export TECHNE_ROOT="$PWD" TECHNE_RENDER_NODE=/dev/dri/renderD129
work=$(mktemp -d)
export TECHNE_MONITOR="$work/qemu.sock" SHARED_DIR="$work/shared"
install -d -m 0777 "$SHARED_DIR"
echo "$work"
result/bin/run-techne-kms-vm
```

Use a fresh private directory for each run. Its `shared` subdirectory is
writable by the guest and appears at `/tmp/shared` in the VM. Foot starts
there. From another terminal, connect with `socat - UNIX-CONNECT:DIR/qemu.sock`,
replacing `DIR` with the printed directory. After both frames and Foot have
started, enter these commands one at a time at the QEMU monitor:

```text
sendkey ctrl-x
sendkey o
sendkey shift-dot
sendkey o
sendkey ctrl-alt-f2
```

This selects Foot and starts typing `>ok` in the shell. Wait for `seat
paused` on the serial console, then enter `sendkey ctrl-alt-f1`. Wait for
a **new** `first frame displayed on all outputs` after `DRM resumed`.
This reports page flip completion on both outputs, not just a successful
reset. Finish the command in the same terminal:

```text
sendkey k
sendkey ret
```

Check that `DIR/shared/ok` now exists on the host. A fresh shell or a
keyboard that did not return cannot complete the command. Enter `quit`
in the monitor to end the VM.

## Nested session

`techne desktop --nested` opens a desktop inside a window, not on a TTY.
Build with `cargo build -p techne-cli --features desktop` in
`nix develop .#window`. In that shell:

```sh
target/debug/techne desktop --nested README.md -- foot --font='DejaVu Sans Mono'
```

The file and the guest command after `--` are optional. The compositor starts
another copy of the binary as the editor. Its Scheme session makes a pane
for each new application. The editor draws the mode lines and sends back
the actual text rectangles, including the space left for the minibuffer.
The compositor clips each application to its rectangle. The editor and the
applications all use ordinary Wayland client buffers.

## Launch applications

Press **Super+d** (`s-d` or `M-x launch-app`), type part of a name, and
press Enter. The minibuffer lists installed applications with their desktop
file ids. `C-g` cancels. Techne searches the XDG application directories
once per prompt. It starts the selected entry's `Exec` directly, without a
shell. It uses Foot for `Terminal=true` entries. Entries that require D-Bus
activation without an `Exec` fallback are not listed.

For a command with arguments, press **Alt+&** (`M-&`, Alt+Shift+7 on a US
keyboard). Type e.g. `foot --title=logs` and press Enter. This runs `sh -c`
in the local directory Techne assigns to the focused pane (`default-directory`).
From an application pane, that's the editor's working directory, not the
current directory inside a terminal. To choose another directory, use
`cd ~/src && make`, for example.

Both shortcuts work from application panes. The desktop owns the processes,
so restarting the editor does not close their windows. To collect output in a
buffer instead, use `M-x async-shell-command`. That remains the `M-&` binding
outside desktop sessions.

Applications must support Wayland. Single-instance applications may forward
requests to an existing instance on another display. Use a separate profile
or a new instance when trying a browser on a private display.

Click to focus. With the default keymap, `C-x o` selects the next pane.
In addition to the launch keys, the nested backend reserves `C-x` and `M-x`
for the editor. The option `desktop-escape-keys` lists these; the first key
of every binding in `desktop-map` escapes as well, so rebinding the
launch keys moves the reservation with them. `C-x 2` splits below and `C-x 3` splits to the right.
Both panes show the same live application. The largest pane determines
its size. Other panes scale the image uniformly to fill the pane from
the top left. The right or bottom edge can be clipped. Clicks follow
the same transform. `C-x 1` keeps just the
selected pane. `C-x 0` removes a pane, not the application. Use `M-x
desktop-show-windows` to bring hidden applications back. Close the host
window to end the **whole** private display and disconnect its clients.
A crash of the editor process instead restarts it on the original file.
Its journal recovers unsaved edits. The compositor retains the guests and
their positions while the editor restarts. The new Scheme session rebuilds
the split tree; it does not persist an arbitrary custom layout.

## Multiple outputs

To use two frames in one desktop, specify the output sizes from left to
right. The top edges align. For example:

```sh
target/debug/techne desktop --outputs 3440x1440,1920x1080 --nested README.md -- foot
```

Each output has its own pane tree and minibuffer. Both frames share one
editor runtime, so edits to a file appear on both. Click or press `C-x 5 o`
to switch outputs. New applications open on the active output. Run `M-x desktop-show-windows`
on another output to show the same applications there. `C-x 1` keeps just
the selected pane on that output, leaving the other output alone.

The nested backend draws the outputs in one host window. To fill two
monitors on Sway, arrange them as above at scale 1 and use the rule
`for_window [title="^Techne desktop$"] fullscreen enable global`.
A smaller host window shows a scaled preview. The clients and captures
keep their original resolution. The output layout is fixed for the session.

For a private display use `(desktop-open #:outputs '((1000 720) (800 600)))`.
`desktop-state` reports `outputs` as `(x y width height)` rectangles and
`active` as a zero-based output index. Pointer coordinates refer to the
whole display. A single output can resize. The combined display supports
up to eight outputs within 8192 pixels per axis and 16,777,216 pixels total.

## An agent's display

The `(techne desktop)` library works in `techne run` and `techne tool`.
Here are three separate tool calls in the same shell and session:

```sh
target/debug/techne tool . '(begin (import (techne desktop))
  (define d (desktop-open #:size (list 1200 700)))
  (desktop-start-editor! d #:file "README.md"))'
target/debug/techne tool . '(begin
  (define w (desktop-wait d (lambda (state)
    (find window-drawn? (desktop-windows state)))))
  (desktop-look d #:to "first.png"))'
target/debug/techne tool . '(desktop-close! d)'
```

Use a new path for each capture. For scripts prefer
`(call-with-headless-desktop (lambda (d) ...) #:size '(1200 700))` to
close the display even if the body raises. `desktop-open` also accepts
`#:nested? #t` to run the same operations in a visible host window. With
`#:parent outer`, that window belongs to another private desktop. This lets
tests drive the nested backend with real keyboard events without touching
the host seat.
There is no attachment to the user's live session. The display is private,
**not a sandbox**: programs still run with the caller's file and network
access. Use only trusted clients.

- `desktop-launch!` takes the display, a program and a list of arguments.
  It returns a process. A process can open zero, one or several windows.
- `desktop-state` returns an alist. `tool-ref` reads its fields. `windows`
  lists toplevels in stacking order, each with a stable id, `app`, `rect`
  in output pixels, committed `buffer` size and visibility. For an application
  in editor panes, `views` lists `(view-id x y width height)` for each copy,
  primary first. Each rectangle clips one copy. The
  `rect` and isolated capture refer to the primary view. `popups` lists
  this window's mapped menu and tooltip rectangles in the same coordinates.
  They belong to the window, not to additional panes. `focus` is a
  window id or `#f`. `policy` identifies the last acknowledged editor
  epoch, or `#f` if there is none. `events` contains the last 32 decisions
  and frame notifications, not the keys typed.
- `desktop-wait` takes a predicate and an optional `#:timeout` in seconds.
  It checks the current state before waiting for a change. On timeout it
  reports the last state. `commit` and `drawn` identify client commits;
  `frame` counts output frames. A later frame alone does not prove a client
  handled input. For critical steps check an application result such as a
  saved file. See `crates/techne-desktop/capture.scm`.
- `desktop-look` returns the scene and a path to the PNG made from it.
  `#:window w` draws just that window's surface tree and popups offscreen. The
  `pixels` field gives the PNG size. This is not a crop of potentially
  overlapping windows. Metadata still describes the entire private display.
- `(desktop-send-keys! d w "C-x 2")` requires the observed focus and layout.
  `(desktop-click! d w x y)` checks the actual hit at output coordinates.
  Re-read the window after layout changes. To give a visible client focus
  explicitly, use `(desktop-focus! d w)`.
- Without a supervised editor, `(desktop-layout! d state rectangles)` places
  all clients in `desktop-windows` order. Each rectangle is `(x y w h)`.
  A changed layout invalidates the request. `(desktop-resize! d w h)` changes
  a headless output. Resize a nested output through the host.

## Verification and limits

```sh
cargo test -p techne-cli --features desktop --test capture -- --include-ignored --nocapture
```

The tests compare editor, compositor and host readbacks, exercise a real
Foot terminal across editor death, and retain Sway as an independent
reference. They also query the output with `wayland-info`, transfer a
primary selection between `wl-copy` and `wl-paste`, and open, resize,
dismiss and click the GTK4 demo's menu. Set `TECHNE_CAPTURE_ARTIFACTS`
to a new absolute directory to keep the pictures.

This is a development compositor for unscaled outputs and shared-memory
Wayland clients. Clients can query logical output dimensions and the
preferred scale (currently 1), crop and scale buffers with `wp_viewporter`,
and submit single-pixel buffers. Clipboard and primary selection offers
follow keyboard focus within this display. They are not shared with the host.
The window shell supplies software Vulkan for the editor. XDG popups can
use keyboard and pointer grabs within the focused application. They are
constrained to its tile, including when another window is captured.

There is no session lock, display hotplug, client DMA-BUF import, XWayland,
or screen sharing. The editor draws its own minibuffer;
a separate overlay above arbitrary guest surfaces is not implemented.

