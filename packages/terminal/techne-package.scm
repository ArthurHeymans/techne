;;; Terminal emulator buffers running an interactive shell, command, or serial console.
(package (techne terminal)
  (version "0.1.0")
  (editor "editor.scm"
    (commands
      (terminal "Open a new terminal running the user's shell.")
      (shell "Open an interactive terminal with local output reuse.")
      (terminal-toggle "Toggle the project's shell without killing it.")
      (terminal-here "Open a fresh shell in this pane at the project root.")
      (terminal-command "Read a shell command and run it on a new terminal.")
      (terminal-serial "Open a local serial console using socat at the configured baud rate."))
    (options
      (terminal-editor-keys
        ("C-c" "C-x" "C-\\" "C-g" "C-h" "C-u" "C-M-c" "M-x" "M-:" "M-!" "M-&")
        (list-of string)
        "Keys left to the editor profile in terminal semi-char mode.")
      (terminal-detect-passwords #f boolean
        "Whether to offer hidden input when the child disables PTY echo.
A canonical non-echoing read is not always a password prompt.")
      (terminal-close-on-exit #t boolean
        "Whether to close an interactive terminal after its shell exits zero.
Buffers from the terminal-command prompt and unsuccessful exits stay open.")
      (terminal-serial-baud 115200 (one-of 9600 19200 38400 57600 115200 230400)
        "Baud rate for a serial terminal opened with socat."))))
