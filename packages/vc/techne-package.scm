;;; Version control status, staging, history, Jujutsu, and GitHub forge views.
(package vc
  (editor "editor.scm"
    (bootstrap "bootstrap.scm")
    (commands
      (vc-status "Show the state of the repository of this buffer's file.")
      (vc-file-stage "Stage this buffer's file in its Git index.")
      (vc-file-unstage "Unstage this buffer's file from its Git index.")
      (vc-file-diff "Inspect this file's staged or unstaged Git patch, or its jj patch.")
      (vc-file-history "Show the history of this buffer's file.")
      (vc-file-annotate "Show who last changed each line of this buffer's file.")
      (vc-git-conflicts "Inspect and resolve Git conflict blocks.")
      (vc-find-change "Choose a changed file of this buffer's repository.")
      (vc-remote-outcome "Inspect an unresolved remote write without replaying it.")
      (vc-forge "List open pull requests from the GitHub origin.")
      (vc-process-log "Show the version control process log."))
    (options
      (vc-show-hints #t boolean
        "Whether version control views show a line of the keys most used.")
      (vc-refresh-interval #f (or (one-of #f) natural)
        "How often local status buffers refresh themselves, in milliseconds.
With #f refresh explicitly. Remote status always refreshes on demand.")
      (vc-refresh-on-save #t boolean
        "Whether saving a file refreshes its repository's status where shown.
A Jujutsu working copy is recorded first, as Magit and Majutsu do.")
      (vc-forge-repository #f (or (one-of #f) string)
        "Override the GitHub repository for this buffer, as owner/repo."))))
