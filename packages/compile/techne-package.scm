;;; Compilation buffers and error navigation.
(package (techne compile)
  (version "0.1.0")
  (editor "editor.scm"
    (commands
      (compile "Run a command in the project's root; show its output as it comes.")
      (recompile "Run the compilation again: *compilation*'s, else the project's.")
      (kill-compilation "Stop the compilation running.")
      (next-error "Go to the next place *compilation* names, in another pane.")
      (previous-error "Go to the place *compilation* names before the current one."))
    (options
      (compile-command #f
        "Default shell command offered by `compile` for a project or buffer.
When `#f`, `compile` chooses `cargo build` if `Cargo.toml` exists, else
`make -k `. Project `.techne.scm` values require explicit user trust."
        #:type (or (one-of #f) (string #:min 1))
        #:directory-safe #f))
    (keys
      (emacs
        (prefix "M-g" "goto")
        ("M-g n" next-error)
        ("M-g M-n" next-error)
        ("M-g p" previous-error)
        ("M-g M-p" previous-error)
        ("C-x `" next-error)
        ("C-c c c" compile)
        ("C-c c C" recompile))
      (modal
        (prefix "]" "next")
        (prefix "[" "previous")
        ("] e" next-error)
        ("[ e" previous-error)
        ("SPC c c" compile)
        ("SPC c C" recompile)))))
