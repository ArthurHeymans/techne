;;; Directory listings, wdired, and dirvish three-pane browser.
(package (techne dired)
  (version "0.1.0")
  (editor "editor.scm"
    (commands
      (dired "Show a directory's listing, reading its name.")
      (dired-jump "Show the listing of this buffer's directory, at its file's entry.")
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
        "The most bytes of a file the preview of dirvish shows."))
    (actions
      (directory
        (visit-directory "List the directory." #:key "f" #:default #t)
        (visit-directory-other-pane "List the directory in a new pane below." #:key "o"))
      (file
        (list-file-directory "List the file's directory, at the file." #:key "j")))
    (keys
      (emacs
        (prefix "C-c o" "open")
        ("C-x d" dired)
        ("C-x C-j" dired-jump)
        ("C-c o -" dired-jump)
        ("C-c o v" dirvish))
      (modal
        (prefix "SPC o" "open")
        ("SPC o -" dired-jump)
        ("SPC o v" dirvish)
        ("SPC f d" dired)))))
