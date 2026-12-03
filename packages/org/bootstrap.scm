;;; Lazy `org-mode` entry and global keys; `editor.scm` loads on first use.
(require "../../lisp/editor/keymaps.scm")
(require "../../lisp/editor/emacs.scm")
(require "../../lisp/editor/modal.scm")
(require "../../lisp/editor/modes.scm")
(require "../../lisp/editor/dispatch.scm")

(define (ensure-org-runtime!)
  (unless (find-package 'org)
    (activate-command-package! 'org)))

(define-mode org-mode
  "Outline-based notes management and organizer."
  #:parent 'text-mode
  #:files '(".org")
  #:input (lambda (s key)
            (ensure-org-runtime!)
            #f))

(add-hook! 'file-buffer-added 'org-lazy-load
  (lambda (s b)
    (when (eq? (buffer-mode b) 'org-mode)
      (ensure-org-runtime!))))

;; Global Org entry points (Doom leader on SPC in modal, C-c in emacs).
(let ((m (make-keymap)))
  (for-each (lambda (e) (define-key! m (car e) (cdr e)))
            '(("f" . org-node-find) ("i" . org-node-insert-link) ("b" . org-node-backlinks)
              ("r" . org-node-visit-random) ("g" . org-node-grep) ("s" . org-search)))
  (define-key! modal-map "SPC o A" 'org-agenda-open)
  (define-key! modal-map "SPC n a" 'org-agenda)
  (define-key! modal-map "SPC n t" 'org-agenda-list-todos)
  (define-key! modal-map "SPC n m" 'org-agenda-tags)
  (define-key! modal-map "SPC n v" 'org-agenda-text-search)
  (define-key! modal-map "SPC X" 'org-capture)
  (define-key! modal-map "SPC N" m)
  (define-key! emacs-map "C-c o A" 'org-agenda-open)
  (define-key! emacs-map "C-c n a" 'org-agenda)
  (define-key! emacs-map "C-c n t" 'org-agenda-list-todos)
  (define-key! emacs-map "C-c n m" 'org-agenda-tags)
  (define-key! emacs-map "C-c n v" 'org-agenda-text-search)
  (define-key! emacs-map "C-c X" 'org-capture)
  (define-key! emacs-map "C-c N" m))
(name-prefix! modal-map "SPC n" "notes")
(name-prefix! emacs-map "C-c n" "notes")
(name-prefix! modal-map "SPC N" "org-node")
