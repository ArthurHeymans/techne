;;; Optional Emacs profile bindings. Evaluate this file with C-c c e.
(import (techne editor))

(define-key! emacs-map "C-c g r" 'search-project)
(define-key! emacs-map "C-c o g" 'terminal-toggle)
(define-key! emacs-map "C-c o G" 'terminal-here)
(define-key! emacs-map "C-c p t" 'popup-toggle)
(define-key! emacs-map "C-c p c" 'popup-cycle)
(define-key! emacs-map "C-c p T" 'popup-toggle-type)
(name-prefix! emacs-map "C-c p" "project and popups")
