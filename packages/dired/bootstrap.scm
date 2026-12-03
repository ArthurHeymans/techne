;;; Early Dired global keys and directory target actions; `editor.scm` loads on first use.
(import (techne editor))
(require "../../lisp/editor/dispatch.scm")
(require "../../lisp/editor/targets.scm")

(define %dired-activating #f)
(define (dired-activate-action! s kind name path)
  (when %dired-activating
    (error "Dired action stub invoked recursively after activation" name))
  (unless (find-package 'dired)
    (activate-command-package! 'dired))
  (let ((a (find (lambda (x) (eq? (action-name x) name)) (actions-for kind))))
    (dynamic-wind
      (lambda () (set! %dired-activating #t))
      (lambda () (run-action! s a (target kind path)))
      (lambda () (set! %dired-activating #f)))))

(define-action directory (visit-directory s path)
  #:key "f" #:default #t
  "List the directory."
  (dired-activate-action! s 'directory 'visit-directory path))
(define-action directory (visit-directory-other-pane s path)
  #:key "o"
  "List the directory in a new pane below."
  (dired-activate-action! s 'directory 'visit-directory-other-pane path))
(define-action directory (copy-directory-name s path)
  #:key "w"
  "Save the directory's name as a kill."
  (kill-save! s path #f #f))
(define-action file (list-file-directory s path)
  #:key "j"
  "List the file's directory, at the file."
  (dired-activate-action! s 'file 'list-file-directory path))

(define-key! emacs-map "C-x d" 'dired)
(define-key! emacs-map "C-x C-j" 'dired-jump)
(define-key! emacs-map "C-c o -" 'dired-jump)
(define-key! emacs-map "C-c o v" 'dirvish)
(name-prefix! emacs-map "C-c o" "open")
(define-key! modal-map "SPC o -" 'dired-jump)
(define-key! modal-map "SPC o v" 'dirvish)
(define-key! modal-map "SPC f d" 'dired)
(name-prefix! modal-map "SPC o" "open")
