;;; Compilation buffers and error navigation.
(package compile
  (editor "editor.scm"
    (bootstrap "bootstrap.scm")
    (commands
      (compile "Run a command in the project root; show its output as it comes.")
      (recompile "Run the compilation again.")
      (kill-compilation "Stop the compilation running.")
      (next-error "Go to the next place *compilation* names, in another pane.")
      (previous-error "Go to the previous place *compilation* names, in another pane."))))
