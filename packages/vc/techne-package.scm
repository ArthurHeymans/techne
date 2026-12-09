;;; Version control status, staging, history, Jujutsu, and GitHub forge views.
(package (techne vc)
  (version "0.1.0")
  (editor "editor.scm"
    (commands
      (vc-status "Show the state of the repository of this buffer's file.")
      (vc-file-stage "Stage this buffer's file in its Git index.")
      (vc-file-unstage "Unstage this buffer's file from its Git index.")
      (vc-file-diff "Inspect this file's staged or unstaged Git patch, or its jj patch.")
      (vc-file-history "List the recent recorded history of this path in Git or Jujutsu.")
      (vc-file-annotate "Annotate the Git file's saved lines with their commits.")
      (vc-git-conflicts "Inspect and resolve each Git conflict block, without saving or staging.")
      (vc-find-change "Choose a changed file of this buffer's repository.")
      (vc-remote-outcome "Inspect an unresolved remote write without replaying it.")
      (vc-forge "List or refresh open pull requests from the GitHub origin.")
      (vc-process-log "Show the commands version control ran here, and what they said."))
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
        "Override the GitHub repository for this buffer, as owner/repo."))
    (keys
      (emacs
        (prefix "C-x v" "vc")
        ("C-x g" vc-status)
        ("C-x v d" vc-status)
        ("C-x v s" vc-file-stage)
        ("C-x v u" vc-file-unstage)
        ("C-x v =" vc-file-diff)
        ("C-x v l" vc-file-history)
        ("C-x v g" vc-file-annotate)
        ("C-x v m" vc-git-conflicts)
        ("C-x v f" vc-find-change)
        ("C-x v !" vc-remote-outcome)))))
