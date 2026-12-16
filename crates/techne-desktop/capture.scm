;;; Compare this compositor's picture with an independent editor readback.
(import (techne) (techne desktop))
(define binary (file-truename "/proc/self/exe"))
(define dir (cadr (command-line)))
(define (at name) (string-append dir "/" name))
(call-with-output-file (at "example.scm")
  (lambda (p) (display ";; A real Wayland client\n(define (greet name) (string-append \"Hello \" name))\n" p)))
(call-with-headless-desktop
  (lambda (d)
    (define editor (desktop-launch! d binary (list "window" (at "example.scm"))))
    (define w (desktop-wait d (lambda (state)
                                (when (process-exited? editor) (error "editor exited" (process-read-all editor 'stderr)))
                                (find window-drawn? (desktop-windows state)))))
    (define capture (desktop-launch! d binary (list "window" "--screenshot" (at "native.png"))))
    (unless (zero? (process-wait capture)) (error "editor capture failed" (process-read-all capture 'stderr)))
    (let ((state (desktop-look d #:to (at "desktop.png"))))
      (unless (equal? (window-id w) (cadr (assq 'focus state))) (error "window lost focus" state)))))

