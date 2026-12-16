;;; Only inside the private Sway created by techne-window/headless.scm.
(import (techne) (techne desktop))
(define binary (file-truename "/proc/self/exe"))
(define (at name) (string-append (cadr (command-line)) "/" name))
(unless (string-contains (or (get-environment-variable "XDG_RUNTIME_DIR") "") "/techne-headless.")
  (error "Run inside headless.scm"))

(define (field s key) (cadr (assq key s)))
(define d (desktop-open #:nested? #t))
(dynamic-wind
  (lambda () #f)
  (lambda ()
    (desktop-start-editor! d)
    (desktop-wait d (lambda (s) (and (cadr (assq 'policy s)) (find window-drawn? (desktop-windows s)))))
    (let ((p (desktop-launch! d binary (list "window" "--screenshot" (at "ready.png")))))
      (unless (zero? (process-wait p)) (error "editor not ready" (process-read-all p 'stderr))))
    (desktop-look d #:to (at "nested.png"))
    (unless (zero? (call-with-process "grim" (list (at "host.png")) process-wait)) (error "grim failed")))
  (lambda () (desktop-close! d)))

;; Drive a second nested desktop with the real keycodes of our own seat.
;; wtype numbers its symbols in a temporary keymap, not as physical keys.
(call-with-headless-desktop
 (lambda (outer)
   (define d (desktop-open #:parent outer))
   (define (host-keys keys)
     (desktop-send-keys! outer (car (desktop-windows (desktop-state outer))) keys))
   (dynamic-wind (lambda () #f)
    (lambda ()
     (desktop-start-editor! d)
     (desktop-launch! d "foot" (list "--config=/dev/null" "--font=DejaVu Sans Mono" binary "repl"))
    (let* ((guest (desktop-wait d (lambda (s) (find (lambda (w) (and (not (field w 'base)) (window-drawn? w)))
                                                    (desktop-windows s)))))
           (id (window-id guest))
           (in-guest? (lambda (s) (equal? (field s 'focus) id))))
      (host-keys "C-x o")
      (let ((before (field (desktop-wait d (lambda (s) (and (in-guest? s) s))) 'seq)))
        (host-keys "C-x C-g")
        (desktop-wait d (lambda (s) (and (in-guest? s)
                                        (any (lambda (e) (and (> (car e) before) (equal? (cadr e) "focus")
                                                              (not (= id (caddr e))))) (field s 'events))))))
      ;; Switch straight back when the prefix borrows focus. Both commands
      ;; can finish in one frame, with the same guest selected as before.
      (do ((i 0 (+ i 1))) ((= i 3))
        (host-keys "C-x o")
        (desktop-wait d (lambda (s) (not (in-guest? s))))
        (host-keys "C-x o")
        (desktop-wait d in-guest?))
      ;; Make Foot the sole pane. A host narrower than the editor padding
      ;; leaves it no drawable pixels. The placement must still be accepted.
      (host-keys "C-x 1")
      (desktop-wait d (lambda (s) (and (in-guest? s) (< (car (field (desktop-window s id) 'rect)) 20))))
      ;; One live client, three views. Click the scaled lower-left copy
      ;; while the same client already has keyboard focus. Keeping just that
      ;; view must promote it, not switch back to the largest one.
      (define (views n)
        (desktop-wait d (lambda (s)
                          (let ((w (desktop-window s id)))
                            (and (in-guest? s) (field s 'policy) w
                                 (= n (length (field w 'views)))
                                 (equal? (cddr (field w 'rect)) (field w 'buffer))
                                 (= (field w 'drawn) (field w 'commit)) w)))))
      (host-keys "C-x 3")
      (views 2)
      (host-keys "C-x 2")
      (let* ((w (views 3)) (copy (find (lambda (v) (> (caddr v) 400)) (field w 'views))))
        (desktop-look d #:to (at "views.png"))
        ;; A wide copy keeps its top left and fills the pane instead of
        ;; shrinking the terminal into the middle of the available space.
        (unless (and (< (cadr copy) 20) (> (list-ref copy 3) 750)) (error "Letterboxed copy" copy))
        (desktop-click! d w 30 (+ (caddr copy) 10))
        (desktop-wait d (lambda (s) (and (field s 'policy) (in-guest? s))))
        (unless (equal? (field w 'views) (field (views 3) 'views)) (error "Edge click changed layout"))
        ;; Click a different copy and send the command through the same
        ;; host seat without waiting for a round trip through the editor.
        (let ((other (find (lambda (v) (< (caddr v) 20)) (cdr (field w 'views)))))
          (desktop-click! outer (car (desktop-windows (desktop-state outer))) (+ (cadr other) 10) (+ (caddr other) 10))
          (host-keys "C-x 1")
          (unless (= (car other) (caar (field (views 1) 'views))) (error "Wrong copy survived"))))
      (desktop-resize! outer 400 10)
      (desktop-wait d (lambda (s) (and (equal? (field s 'size) '(400 10)) (field s 'policy)
                                      (not (field (desktop-window s id) 'visible)))))
      (desktop-resize! outer 900 600)
      (desktop-wait d (lambda (s) (and (equal? (field s 'size) '(900 600)) (field s 'policy)
                                      (field (desktop-window s id) 'visible))))))
    (lambda () (desktop-close! d)))))
