# Terminal buffers

`M-x terminal` opens a new PTY running `$SHELL` (or `sh`) in the current
buffer's directory. `M-x terminal-command` prompts for a command to run via
`sh -c` on its own PTY. Both work in the window and terminal frontends.

From a remote file such as `/ssh:HOST:/work/notes`, the editor and emulator
stay local while the shell and PTY run on the node for that route. The
interactive command uses the endpoint account's shell; Bash, Zsh and Fish
start as login shells. The usual Techne remote access configuration and
noninteractive SSH authentication apply. Killing the buffer stops the PTY.
If the connection is lost, the output remains readable; open a new terminal
to reconnect rather than expecting a detached session to resume.

Terminals start in **semi-char** mode, as in Ebb. Typing goes to the child;
editor shortcuts such as `M-x` and `C-x` stay with the active editor profile.
`terminal-editor-keys` controls which ordinary keys are left to the editor.

| Key | Action |
| --- | --- |
| `C-c C-e` | Copy mode: use the usual editor keys to browse, select, and copy. |
| `C-c C-j` | Return to semi-char mode. |
| `C-c M-d` | Char mode: send editor shortcuts as well as ordinary keys to the child. |
| `C-M-m` (or `M-RET`) | Leave char mode for semi-char mode. |
| `F12` | Toggle between terminal input and copy mode, returning to semi-char. |
| `C-c C-c` | Interrupt the foreground child; in char mode use plain `C-c`. |
| `C-q` | In semi-char mode, send the next key literally, even an editor shortcut. |
| `C-y`, `S-Insert`, `C-S-v` | In semi-char mode, paste the latest kill or imported clipboard text. |
| `M-y` | In semi-char mode, paste the next older kill. It does not erase text already sent. |
| `C-c C-k` | Stop the process without discarding the buffer. |
| `C-c C-p` / `C-c C-n` | Go to the preceding / following shell prompt. |
| `C-c M-p` / `C-c M-n` | Go to the preceding / following hyperlink. |
| `RET` in copy mode | Open the HTTP(S) hyperlink at point with `xdg-open`. |
| `C-c C-w` | Read a hidden answer for a child already waiting for a password. |

The child can request bracketed paste. In copy mode, `M-x terminal-yank`
can also send the latest kill to the child. Switching buffers leaves the
child running. To stop it and discard the buffer, use `C-x k` (`kill-buffer`).
An interactive shell that exits successfully (for example, after `C-d` at
an empty prompt) closes its buffer. Set `terminal-close-on-exit` to `#f`
to keep it. Failed or interrupted shells and `terminal-command` runs
retain their output and exit status.

For prompt navigation and current-directory tracking, source the matching
script in `lisp/terminal-integration/` from your Bash, Zsh or Fish config,
on the machine running the shell. Techne sets `TERM_PROGRAM=techne`.
Scripts are not injected into a remote account. OSC 7 can update the path
of a terminal but cannot change its route or connect to a new host. OSC 133
marks prompts and OSC 8 marks HTTP(S) hyperlinks in the grid.

Use the hidden password prompt only when the child has disabled echo. It
bypasses the editor's normal key hooks and does not insert the answer into
a buffer or command history. `terminal-detect-passwords` is opt-in: it
checks for canonical input with echo off after output, on both local and
updated remote nodes. That signal is a heuristic, not proof of a password
prompt. It is not an SSH askpass or a credential store.

`M-x terminal-serial` opens a local device under `/dev` through `socat`
(which must be on `PATH`). Set `terminal-serial-baud` to select the speed
(default 115200). This is a basic raw serial console, not a serial settings
or reconnect manager.

The terminal uses the existing PTY primitives and advertises
`xterm-256color` with `COLORTERM=truecolor`. It implements common VT and
xterm operations used by shells and text TUIs: scroll margins, main and
alternate screens, cursor addressing, application cursor keys,
ANSI/indexed/RGB colors, and DEC line drawing. It also handles horizontal
margins, protected cells, rectangular editing, and VT mode, setting, and
screen checksum reports. Child-requested grid sizes are bounded, and do
not resize the editor window. A focused terminal follows pane size changes.
DEC double-width and double-height rows use double-width spacing with
normal-size glyphs. Scrollback retains up to 2,000 rows of the main screen.
Saved text reflows on width changes; the live and alternate grids do not.
Visual wraps copy as separate lines. Wide CJK characters and common
combining sequences are supported. Applications can request xterm mouse
and focus reports in both frontends. The text frontend reports button and drag
events, not no-button motion. Shift or copy mode keeps mouse input with the
editor. OSC clipboard access is not supported.

Unloading or reloading the terminal package stops its children and leaves each
terminal's last projected text in an ordinary read-only buffer. It does not
reattach a new terminal to the old buffer. Remote PTY probes and frontend input
require matching node (version 4) and attachment (version 3) protocol versions.

The window frontend draws traditional Kitty inline placements. The direct
base64 medium accepts chunked PNG and raw RGB/RGBA within fixed storage
and pixel limits. File, temporary-file and shared-memory transfers are
refused, even for local children. Virtual placements support whole rectangles
with an on-screen origin placeholder, explicit cell dimensions, and a 24-bit
image ID. Per-cell slices, source cropping, compression, animation, and image
scrollback are not implemented.
The text frontend does not draw image overlays.

The Scheme implementation follows the architecture of `el-be-back`: an
independent cell grid and incremental VT parser, cached row projections
into a read-only editor document, and asynchronous PTY I/O. The parser
works in bounded slices, while a separate Scheme task batches output into
one projection roughly every 16 ms during a burst. EOF flushes the last
update immediately. The screen, parser and key encoder live in `packages/terminal` and can be used
without the editor as `(techne terminal)` (after `(use-package-directory! "packages/terminal")`).

## Command history and pipelines

Open `M-x shell`. It runs your real shell on the same kind of PTY as
`M-x terminal`. Local Bash, Fish and Zsh load the integration at startup
without editing your dotfiles. At the first prompt, try:

```sh
seq 5
t last | sort -r | t buffer
```

Press `C-c C-v` in the terminal to open the five lines in reverse order.
`C-x o` returns to the shell when the output opened in a second pane.

| In the terminal | Action |
| --- | --- |
| `C-c C-h` | Search recent prompts, exit codes and directories. Return opens the chosen output. |
| `C-c C-o` | Open the last command's displayed output in a read-only buffer. |
| `C-c C-y` | Copy the last output without its prompt. |
| `C-c C-f` | Open the last failed command's output. |
| `C-c C-v` | Open the last text piped to `t buffer`. |

The first four commands also work in `M-x terminal` with integration.
The scripts mark execution and exit with OSC 133 C and D. Techne keeps
32 results per terminal in memory, including the displayed prompt and
input as a label. Labels are never executed. Output is the tail of the
visible text, limited by scrollback and 65,536 characters. This joins
soft wraps but cannot separate stderr, background output or reconstruct
text after a screen redraw. A pager's alternate screen isn't a text log.

Local `M-x shell` also publishes the latest result as a private file in
`$XDG_RUNTIME_DIR`, or in a private directory in `/tmp` when it is unset.
The scripts define `t` if there isn't already a command by that name.

* `t last` writes the previous result to stdout. Wait for the next prompt
  before using it. Each completed command replaces that result.
* `command | t buffer` stores up to 1 MiB of UTF-8 input separately,
  without terminal rendering. Only `C-c C-v` opens it. A new successful
  pipe replaces the pending text, not any buffer already opened.
* `t edit FILE` invokes `techne --open` for one file. On Linux the local
  shell gets the running executable's path as `TECHNE_SHELL_CLI`. On other
  systems put `techne` on PATH.

The shell and its children can read the two runtime files. Techne removes
both on normal PTY shutdown. A crash can leave them until runtime directory
cleanup. Use `M-x terminal` instead if you don't want output in runtime
files. Neither command installs scripts on remote hosts.

### SSH paths in a local shell

In a local `M-x shell`, try these examples with your own SSH alias in
place of `build`:

```sh
ls /ssh:build:~/src
cat /ssh:build:/etc/os-release | grep PRETTY_NAME
diff README.md /ssh:build:~/src/project/README.md
cp /ssh:build:~/out/build.log ./build.log
cp ./notes.txt '/ssh:build:~/work/meeting notes.txt'
printf 'done\n' | tee /ssh:build:~/work/status
```

When all `ls` operands are on one SSH host, Techne runs `ls` there. This
shows the server's `..` and symlink targets, including absolute Nix store
links. Interactive listings request color. If Fish aliases `ls` to
`eza --icons=auto`, Techne uses the server's `eza` for icons and colors,
falling back to colored `ls` if `eza` is missing. Pipes and redirected
output use plain `ls` unless you request styling explicitly.

Mixed listings and other programs run **locally**. For those, the
integration passes remote operands as paths on temporary SSHFS mounts.
It shares a mount within one command for
paths on the same host, port and base (home or root), then unmounts it.
This supports mixed local and remote arguments, including different hosts.
Changes to mounted files affect the remote machine. Output such as `find`
results can name the temporary mount, which expires when the command exits.
Use `t at` for stable server paths, large searches and builds.

The scripts wrap common file commands, including `ls`, `cat`, `rg`,
`grep`, `find`, `head`, `tail`, `wc`, `diff`, `cp`, `mv`, `mkdir`, `rm`
and `tee`. `t run PROGRAM ...` applies the same path handling to any local
executable. Fish delegates local calls to the previous function, including
zoxide's `cd`. Bash and Zsh leave existing functions alone. Use `t shell`
or `t run` if a function or alias takes precedence.

```sh
t run git -C /ssh:build:~/src/project status
t at /ssh:build:~/src/project git status
cd /ssh:build:~/src/project
```

`t at` executes a single program **on the server** in that directory.
For an interactive program use `t tty /ssh:build:~/ sudo dmesg`. It
requests a remote terminal and returns to the local prompt on exit.
`cd` with a remote operand (or `t shell LOCATION`) starts an interactive
SSH session there. Use `exit` to resume your unchanged local shell.
Inside SSH use the server's ordinary paths and shell setup.
This is not a switch of the terminal's Techne node or editor route.

With the default Fish bindings in a local `M-x shell`:

* Press Tab after `/ssh:` for hosts known to Fish, then after
  `/ssh:build:~/` for remote entries. `cd` offers directories only.
  Tab uses a bounded SSH request and GNU `find` on the server. Typing
  alone does not connect. Names containing control characters are omitted.
* Enter recognizes `cd /ssh:build:~/; sudo dmesg` as shorthand for one
  `t tty` command. Use literal words only. For quoted arguments use `t tty`
  directly. For several commands, enter the remote shell first.

These shortcuts do not replace custom Fish key bindings. In other shells,
scripts or with custom bindings, never rely on `cd LOCATION; command`
to run the command remotely: it can run locally after SSH exits.

* A standalone `/ssh:[user@]host[#port]:path` operand is recognized after
  shell parsing. Empty paths, `~` and relative paths start in the login
  directory. Use one hop, or an SSH config alias with `ProxyJump`. Mounted
  operands reject `..` and SSHFS restricts escaping symlinks.
* Globs, `<`, `>` and substitutions are processed by your local shell
  before argument handling. Use `cat` or `tee` for remote input/output,
  or `t at /ssh:build:~/src sh -c 'wc -l *.c'` for server-side expansion.
* These helpers require Bash 4.4+ and OpenSSH with noninteractive access
  (`BatchMode=yes`). File operands also need SSHFS with `contain_symlinks`,
  SFTP on the server, working FUSE, `fusermount3` and `mountpoint` locally.
  `cd` and `t at` do not need FUSE. None needs `techne-node` on the server.
  Mounts are private to the user, not a sandbox. If the helper is killed
  before cleanup, unmount the leftover `$TECHNE_LAST.mnt.*` directory
  with `fusermount3 -u` before removing the empty directory.

## Verifying shell integration

The normal Scheme suite opens `M-x shell` through editor keys in a fresh
editor process for each startup profile. It uses real PTYs, not the desktop
or your dotfiles. `nix develop` supplies Fish, Zsh, Bash, zoxide and Starship.

```
target/debug/techne test lisp/tests/terminal/shell-session.scm
target/debug/techne test lisp/tests/terminal/shell-paths.scm
```

The three `remote-` profiles skip outside the VM check. On a KVM-enabled
x86-64 Linux builder, run `nix build -L --no-link .#checks.x86_64-linux.shell-session`.
It boots a client and server on a private network, runs the installed editor
as an ordinary user and compares shell results with independent SSH commands.
The two machines have different contents at the same path. The test also
interrupts an active SSHFS reader and checks mount cleanup. No personal
SSH host, account or key is needed.

## Benchmarks

The `terminal-bench` example runs the Scheme parser and document projection
on the same four byte streams Ebb uses: plain scrolling text, indexed SGR
colors, uniform full-screen updates, and per-cell checkerboard colors. Each
sample starts with a fresh 80×24 grid and document, feeds the entire stream,
and projects it once. Both runners warm up and report the median of five
samples by default. No PTY, asynchronous batching, or frontend drawing is
measured. The projects retain and materialize scrollback differently, so
these are measurements of their shipped pipelines, not a language benchmark.

Run the two on the same machine, one after the other, without a competing
build. The arguments are bytes, iterations, and an optional TSV output path:

```sh
cargo run --release -p techne-editor --example terminal-bench -- 262144 5 /tmp/techne-terminal.tsv
EBB_BENCH_NATIVE=1 bash ../el-be-back/bench/run-ebb-bench.sh \
  --size 262144 --iterations 5 --out /tmp/ebb-terminal.tsv
techne run lisp/bench/compare-terminal.scm /tmp/techne-terminal.tsv /tmp/ebb-terminal.tsv
```

Use an Emacs with native compilation for the Ebb numbers; omitting
`EBB_BENCH_NATIVE` measures byte-compiled Elisp instead. The Techne example's
`--fixtures DIR [BYTES]` mode writes the four input streams without timing
for checking or replaying them.

## Compatibility testing

The terminal passes Ebb's focused `esctest2` selection: **258 passed,
28 known bugs, 0 failed**. The test runs the unmodified Python suite
through a real child PTY in `techne term`. To reproduce, use `tmux`,
`python3`, and [esctest2](https://github.com/ThomasDickey/esctest2) at
revision `664be3cf2c1e3f06bc93a8bafb48a0db83c607db`:

```sh
./target/debug/techne run lisp/tests/terminal/esctest.scm \
  /path/to/esctest2 ./target/debug/techne
```

This is VT protocol parity on that selection, not parity with Ebb's
Emacs-specific features or every graphics and serial extension.
