;;; Global compilation option and entry keys; `editor.scm` loads on first use.
(import (techne editor))

;; Declared here rather than in techne-package.scm because manifests
;; do not yet express `#:directory-safe #f`.
(define-option compile-command #f
  "Default shell command offered by `compile` for a project or buffer.
When `#f`, `compile` chooses `cargo build` if `Cargo.toml` exists, else
`make -k `. Project `.techne.scm` values require explicit user trust."
  #:type '(or (one-of #f) (string #:min 1))
  #:directory-safe #f)

(for-each (lambda (b) (define-key! emacs-map (car b) (cadr b)))
          '(("M-g n" next-error) ("M-g M-n" next-error) ("M-g p" previous-error) ("M-g M-p" previous-error)
            ("C-x `" next-error) ("C-c c c" compile) ("C-c c C" recompile)))
(for-each (lambda (b) (define-key! modal-map (car b) (cadr b)))
          '(("] e" next-error) ("[ e" previous-error) ("SPC c c" compile) ("SPC c C" recompile)))
(name-prefix! emacs-map "M-g" "goto")
(for-each (lambda (n) (name-prefix! modal-map (car n) (cadr n))) '(("]" "next") ("[" "previous")))
