;;; Grouped interactive buffer list.
(package (techne ibuffer)
  (version "0.1.0")
  (editor "editor.scm"
    (commands
      (ibuffer "Show the buffers, grouped by project, to act on."))
    (options
      (ibuffer-sort recency (one-of recency name size mode)
        "How the buffer list is sorted within each group.
By `recency` (the most recently shown first), `name`, `size` (the
largest first) or `mode`.")
      (ibuffer-group-by-project #t boolean
        "Whether the buffer list groups file buffers by project."))
    (keys
      (emacs ("C-x C-b" ibuffer))
      (modal ("SPC b i" ibuffer)))))
