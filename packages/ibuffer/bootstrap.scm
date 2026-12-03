;;; Global buffer-list keys; `editor.scm` loads on first use.
(import (techne editor))

(define-key! emacs-map "C-x C-b" 'ibuffer)
(define-key! modal-map "SPC b i" 'ibuffer)
