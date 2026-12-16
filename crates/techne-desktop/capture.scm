;;; Compare this compositor's picture with an independent editor readback.
(import (techne) (techne desktop))
(define binary (file-truename "/proc/self/exe"))
(define dir (cadr (command-line)))
(define (at name) (string-append dir "/" name))
(call-with-output-file (at "example.scm")
  (lambda (p) (display ";; A real Wayland client\n(define (greet name) (string-append \"Hello \" name))\n" p)))
(call-with-headless-desktop
  (lambda (d)
    ;; An idle display produces no frames. Its wait must time out anyway.
    (define editor
      (begin
        (unless (guard (e ((and (error-object? e) (equal? (error-object-message e) "Desktop wait timed out")) #t))
                  (desktop-wait d (lambda (_) #f) #:timeout 1))
          (error "Idle display did not time out"))
        (desktop-launch! d binary (list "window" (at "example.scm")))))
    (define w (desktop-wait d (lambda (state)
                                (when (process-exited? editor) (error "editor exited" (process-read-all editor 'stderr)))
                                (find window-drawn? (desktop-windows state)))))
    (define capture (desktop-launch! d binary (list "window" "--screenshot" (at "native.png"))))
    (unless (zero? (process-wait capture)) (error "editor capture failed" (process-read-all capture 'stderr)))
    (let ((state (desktop-look d #:to (at "desktop.png"))))
      (unless (equal? (window-id w) (cadr (assq 'focus state))) (error "window lost focus" state)))
    ;; A saved edit, not a random subsequent frame, proves the editor consumed the keys.
    (desktop-click! d w 150 10)
    (desktop-send-keys! d w "C-x 2 C-x o C-e SPC o k C-x C-s")
    (desktop-wait d (lambda (_) (string-contains (file->string (at "example.scm")) "client ok")))
    (let ((saved (desktop-launch! d binary (list "window" "--screenshot" (at "split-native.png")))))
      (unless (zero? (process-wait saved)) (error "split capture failed")))
    (desktop-look d #:to (at "split.png"))
    (desktop-resize! d 1003 701)
    (when (guard (e (#t #f)) (desktop-send-keys! d w "x") #t) (error "Stale input accepted"))
    (let ((resized (desktop-wait d (lambda (state)
                                     (let ((now (desktop-window state (window-id w))))
                                       (and (equal? (cadr (assq 'buffer now)) '(1003 701)) now))))))
      (desktop-look d #:to (at "resized.png"))
      (desktop-send-keys! d resized "M-x s c r e e")
      ;; A later commit alone does not prove the full sequence arrived.
      (desktop-wait d
        (lambda (_)
          (let* ((form `(begin (require ,(string-append (%lisp-directory) "/editor/minibuffer.scm"))
                               (let ((s (current-session))) (and (minibuffer-open? s) (minibuffer-input s)))))
                 (p (desktop-launch! d binary (list "eval" (call-with-output-string (lambda (out) (write form out)))))))
            (unless (zero? (process-wait p)) (error "eval failed" (process-read-all p 'stderr)))
            (string-contains (process-read-all p 'stdout) "scree"))))
      (let ((popup (desktop-launch! d binary (list "window" "--screenshot" (at "popup-native.png")))))
        (unless (zero? (process-wait popup)) (error "popup capture failed")))
      (desktop-look d #:to (at "popup.png")))))

