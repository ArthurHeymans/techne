;;; Global VC keys; `editor.scm` loads on first use.
(import (techne editor))

(for-each (lambda (binding) (define-key! emacs-map (car binding) (cadr binding)))
  '(("C-x g" vc-status) ("C-x v d" vc-status)
    ("C-x v s" vc-file-stage) ("C-x v u" vc-file-unstage)
    ("C-x v =" vc-file-diff) ("C-x v l" vc-file-history)
    ("C-x v g" vc-file-annotate) ("C-x v m" vc-git-conflicts)
    ("C-x v f" vc-find-change) ("C-x v !" vc-remote-outcome)))
(name-prefix! emacs-map "C-x v" "vc")
