;;; No privileged data-control protocol. wl-clipboard uses a temporary
;;; surface to obtain keyboard focus and the seat's selection offer.
(import (techne) (techne desktop))
(call-with-headless-desktop
 (lambda (d)
   (define source (desktop-launch! d "wl-copy" '("--foreground" "--primary" "selected text")))
   (desktop-wait d (lambda (s)
                     (when (process-exited? source) (error "copy failed" (process-read-all source 'stderr)))
                     (any (lambda (e) (equal? (cadr e) "primary")) (cadr (assq 'events s)))) #:timeout 5)
   (let ((sink (desktop-launch! d "wl-paste" '("--primary" "--no-newline"))))
     (desktop-wait d (lambda (_) (process-exited? sink)) #:timeout 5)
     (unless (and (zero? (process-wait sink)) (equal? (process-read-all sink 'stdout) "selected text"))
       (error "wrong primary selection" (process-read-all sink 'stderr))))))
