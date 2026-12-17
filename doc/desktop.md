# Private Wayland desktops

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
for the editor. `C-x 2` splits below and `C-x 3` splits to the right.
Both panes show the same live application. The largest pane determines
its size. Other panes scale the image to fit, and clicks in them go to
the corresponding point in the application. `C-x 1` keeps just the
selected pane. `C-x 0` removes a pane, not the application. Use `M-x
desktop-show-windows` to bring hidden applications back. Close the host
window to end the **whole** private display and disconnect its clients.
A crash of the editor process instead restarts it on the original file.
Its journal recovers unsaved edits. The compositor retains the guests and
their positions while the editor restarts. The new Scheme session rebuilds
the split tree; it does not persist an arbitrary custom layout.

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
  primary first. Coordinates exclude any padding around scaled copies. The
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

This is a development compositor for one unscaled output and shared-memory
Wayland clients. Clients can query logical output dimensions and the
preferred scale (currently 1), crop and scale buffers with `wp_viewporter`,
and submit single-pixel buffers. Clipboard and primary selection offers
follow keyboard focus within this display. They are not shared with the host.
The window shell supplies software Vulkan for the editor. XDG popups can
use keyboard and pointer grabs within the focused application. They are
constrained to its tile, including when another window is captured.

It is not a login session: no DRM, session lock, hotplug, DMA-BUF, XWayland,
or screen sharing. The editor draws its own minibuffer;
a separate overlay above arbitrary guest surfaces is not implemented.

