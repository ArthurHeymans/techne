(import (techne test) (techne uuid))
(test-file #:environment 'editor)
(require "../api.scm")
(require "../faces.scm")

(define-test "init overrides its theme and owns its overrides"
  (let* ((dir (string-append (or (get-environment-variable "TMPDIR") "/tmp") "/init-" (uuid-v4)))
         (theme (string-append dir "/theme.scm"))
         (init (string-append dir "/init.scm")))
    (make-directory dir)
    (dynamic-wind
      (lambda () #f)
      (lambda ()
        (call-with-output-file theme
          (lambda (p) (display "(import (techne editor))\n(set-face! 'default #:bg \"#111111\")\n" p)))
        (call-with-output-file init
          (lambda (p)
            (write '(import (techne editor)) p) (newline p)
            (write `(load-theme 'test-theme ,theme) p) (newline p)
            (write '(set-face! 'default #:bg "#222222") p)))
        (with-init-themes (lambda () (load-package 'test-init init)))
        (assert-equal "#222222" (cdr (assq 'bg (face-attributes 'default))))
        (unload-package 'test-init)
        (assert-equal "#111111" (cdr (assq 'bg (face-attributes 'default)))))
      (lambda () (unload-package 'test-init) (unload-theme 'test-theme) (delete-path dir #t)))))
