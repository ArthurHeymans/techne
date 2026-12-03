;;; Directory listings, wdired, and dirvish three-pane browser.
(package dired
  (editor "editor.scm"
    (bootstrap "bootstrap.scm")
    (commands
      (dired "Show the listing of a directory.")
      (dired-jump "Show the listing of this buffer's directory, at its file.")
      (dirvish "Show this buffer's directory as dirvish does, in three panes."))
    (options
      (dired-details #t boolean
        "Whether a directory's listing shows each entry's mode, size and date.
\\[dired-toggle-details] turns them on and off in one listing.")
      (dired-hide-dotfiles #f boolean
        "Whether a directory's listing leaves out the dotfiles, named .something.
\\[dired-toggle-dotfiles] turns them on and off in one listing.")
      (dired-sort name (one-of name time size)
        "How a directory's listing is sorted, directories first.
By `name`, by `time` (the newest first) or by `size` (the largest
first); \\[dired-cycle-sort] goes to the next in one listing.")
      (dired-preview-bytes 65536 natural
        "The most bytes of a file the preview of dirvish shows."))))
