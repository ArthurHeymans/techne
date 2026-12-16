;;; Private Wayland displays. The owner has the compositor's pipes. The
;;; programs it launches get its Wayland socket, never the owner's pipes.
(define-library (techne desktop)
  (export desktop-open desktop-close! call-with-headless-desktop
          desktop-launch! desktop-environment desktop-state desktop-wait
          desktop-windows desktop-window window-id window-drawn? desktop-look
          desktop-resize! desktop-layout! desktop-focus! desktop-send-keys! desktop-click!
          desktop-start-editor! desktop-restart-editor!)
  (import (techne) (techne task))
  (begin
    (define-record-type desktop
      (make-desktop process environment clients requests worker)
      desktop?
      (process compositor)
      (requests requests)
      (worker worker)
      (environment desktop-environment)
      (clients clients set-clients!))

    ;; Exactly one reply per request. A reply can span several pipe reads.
    (define (receive-reply p)
      (let loop ((parts '()))
        (let ((text (process-read p 'stdout)))
          (when (eof-object? text)
            (error "Desktop closed" (process-read-all p 'stderr)))
          (let ((all (cons text parts)))
            (if (string-suffix? "\n" text)
                (let* ((reply (string->json (apply string-append (reverse all))))
                       (failure (dict-ref reply "error" #f)))
                  (when failure (error failure))
                  reply)
                (loop all))))))

    ;; Plain data crosses the tool session boundary; dicts there would print
    ;; as opaque handles. Only protocol field names become symbols.
    (define (data x)
      (cond ((dict? x) (map (lambda (p) (list (string->symbol (car p)) (data (cdr p)))) (dict->alist x)))
            ((vector? x) (map data (vector->list x)))
            ((eq? x 'null) #f)
            (else x)))
    (define (field state key) (cadr (assq key state)))

    ;; Only this display-owned task touches the pipes after startup. Once
    ;; it accepts a request it consumes the entire reply, even if the caller
    ;; has since been cancelled. Never queue another caller behind a dead reader.
    (define (serve p inbox)
      (dynamic-wind
        (lambda () #f)
        (lambda ()
          (let loop ()
            (let ((item (channel-recv inbox)))
              (unless (eof-object? item)
                (let* ((reply (cdr item))
                       (result (guard (e ((task-cancelled-condition? e) (raise e))
                                         (#t (cons #f e)))
                                 (process-write p (car item))
                                 (cons #t (receive-reply p)))))
                  ;; The caller closes its mailbox on every exit. It may
                  ;; disappear between testing for closure and sending.
                  (guard (e ((channel-closed? reply) #f)) (channel-send reply result)))
                (loop)))))
        (lambda () (channel-close inbox))))

    ;; A caller with an END jiffy gives up then, even while another
    ;; caller's request holds the worker: the inbox has no buffer, so the
    ;; send waits too. The worker still drains a reply it accepted.
    (define (exchange d message end)
      ;; At least a millisecond: a zero timeout wins over a rendezvous
      ;; with a worker that is already waiting, so #:timeout 0 could never
      ;; read even the first state.
      (define (left) (max 1 (quotient (* 1000 (- end (current-jiffy))) (jiffies-per-second))))
      (let* ((reply (make-channel 1)) (item (cons message reply)))
        (dynamic-wind
          (lambda () #f)
          (lambda ()
            (let ((result (if end
                              (and (select (send (requests d) item #t) (timeout (left) #f))
                                   (select (recv reply (v) v) (timeout (left) #f)))
                              (begin (channel-send (requests d) item) (channel-recv reply)))))
              (cond ((not result) (error "Desktop wait timed out"))
                    ((car result) (cdr result))
                    (else (raise (cdr result))))))
          (lambda () (channel-close reply)))))

    (define (request d name . args) (apply request-by d #f name args))
    (define (request-by d end name . args)
      (let ((message (cond ((null? args) name)
                           ((null? (cdr args)) (dict name (car args)))
                           (else (dict name (list->vector args))))))
        (let* ((reply (data (exchange d (string-append (json->string message) "\n") end)))
               (identity (list 'desktop (cdr (assoc "XDG_RUNTIME_DIR" (desktop-environment d)))))
               (windows (map (lambda (w) (cons identity w)) (field reply 'windows))))
          (cons identity (cons (list 'windows windows) (filter (lambda (p) (not (eq? (car p) 'windows))) reply))))))

    (define (target-id d w)
      (unless (equal? (field w 'desktop) (cdr (assoc "XDG_RUNTIME_DIR" (desktop-environment d))))
        (error "Window belongs to a different display"))
      (window-id w))

    (define (software-env)
      (define (setting name source)
        (let ((value (get-environment-variable source)))
          (if value (list (cons name value)) '())))
      (append '(("LIBGL_ALWAYS_SOFTWARE" . "1"))
              (setting "__EGL_VENDOR_LIBRARY_FILENAMES" "TECHNE_SOFTWARE_EGL_DRIVER")
              (setting "VK_DRIVER_FILES" "TECHNE_SOFTWARE_VULKAN_DRIVER")
              (setting "FONTCONFIG_FILE" "TECHNE_HEADLESS_FONTCONFIG")))

    (define (desktop-open #:outputs [outputs #f] #:size [size '(1600 1000)] #:nested? [nested? #f] #:parent [parent #f])
      "Open a private display of SIZE in pixels.
OUTPUTS, if given, lists (width height) pairs left to right instead of SIZE.
Use a host window if NESTED? is true, or nest inside PARENT if supplied.
Close with desktop-close!."
      (let* ((env (append '(("DISPLAY" . #f) ("WAYLAND_DISPLAY" . #f)
                            ("WAYLAND_SOCKET" . #f) ("SWAYSOCK" . #f)) (software-env)))
             (p (process-spawn (file-truename "/proc/self/exe")
                              (append (if outputs
                                          (list "desktop" "--outputs" (string-join (map (lambda (r) (string-join (map number->string r) "x")) outputs) ","))
                                          (list "desktop"))
                                      (list (if (or nested? parent) "--nested-control" "--headless")) (map number->string size))
                              ;; Only a nested backend needs the host runtime directory.
                              ;; With a stale one, older wl_keyboard clients never get
                              ;; their temporary keymap file. Let Smithay use TMPDIR.
                              #:environment (cond (parent (desktop-environment parent)) (nested? '())
                                                  (else (cons '("XDG_RUNTIME_DIR" . #f) env))))))
        (guard (e (#t (process-kill p) (process-wait p) (raise e)))
          (let ((dir (dict-ref (receive-reply p) "runtime")) (inbox (make-channel)))
            (make-desktop p (append env `(("XDG_RUNTIME_DIR" . ,dir) ("WAYLAND_DISPLAY" . "wayland-0")))
                          '() inbox (spawn (lambda () (serve p inbox))))))))

    (define (desktop-launch! d program args)
      "Launch PROGRAM with ARGS on D, returning its process, not a window id."
      (let ((p (process-spawn program args #:environment (desktop-environment d) #:stdin 'null)))
        (set-clients! d (cons p (clients d)))
        p))

    (define (desktop-close! d)
      "Stop D's clients, then close its control pipe and reap the compositor."
      (for-each process-kill (clients d))
      (for-each process-wait (clients d))
      (set-clients! d '())
      (channel-close (requests d))
      (task-join (worker d))
      (process-close-input (compositor d))
      (process-wait (compositor d)))

    (define (call-with-headless-desktop f #:size [size '(1600 1000)])
      "Call F with a private display of SIZE.
Close it on return or error."
      (let ((d (desktop-open #:size size)))
        (dynamic-wind (lambda () #f) (lambda () (f d)) (lambda () (desktop-close! d)))))

    (define (desktop-state d)
      "Inspect D without requesting a frame."
      (request d "state"))
    (define (desktop-windows state)
      "Return the toplevel windows in STATE, back to front."
      (field state 'windows))
    (define (window-id w)
      "Return W's id, unique for the lifetime of its display."
      (field w 'id))
    (define (desktop-window state id)
      "Look up ID in STATE; return #f if it is gone."
      (find (lambda (w) (= id (window-id w))) (desktop-windows state)))
    (define (window-drawn? w)
      "Return whether W has been drawn since it mapped."
      (positive? (field w 'drawn)))
    (define (desktop-wait d predicate #:timeout [timeout 10])
      "Test PREDICATE on snapshots of D until true.
Return that value, or fail after TIMEOUT seconds."
      (let ((end (+ (current-jiffy) (exact (ceiling (* timeout (jiffies-per-second)))))))
        (let loop ((state (request-by d end "state")))
          (or (predicate state)
              (let ((left (- end (current-jiffy))))
                (when (<= left 0) (error "Desktop wait timed out" state))
                (loop (request-by d end "next" (field state 'seq)
                                  (max 1 (quotient (* 1000 left) (jiffies-per-second))))))))))
    (define (desktop-start-editor! d #:file [file ""])
      "Start a supervised editor on FILE as D's window manager."
      (request d "editor" file))
    (define (desktop-restart-editor! d)
      "Kill D's supervised editor.
The compositor starts another without losing guest windows."
      (request d "restart"))
    (define (desktop-resize! d width height)
      "Request a WIDTH by HEIGHT output on D.
Client redraws follow asynchronously."
      (request d "resize" width height))
    (define (desktop-layout! d state rectangles)
      "Place D's windows in STATE order at RECTANGLES.
Each is (x y width height). Reject stale layouts."
      (let ((windows (desktop-windows state)))
        (unless (= (length windows) (length rectangles)) (error "One rectangle per window required"))
        (request d "layout" (field state 'layout)
                 (list->vector (map (lambda (w r) (list->vector (cons (target-id d w) r))) windows rectangles)))))
    (define (desktop-focus! d w)
      "Give D's keyboard focus to the mapped window W."
      (request d "focus" (target-id d w)))
    (define (desktop-click! d w x y)
      "Click at output coordinates X Y on D if the hit is still W."
      (request d "click" (target-id d w) (field w 'layout) x y))
    (define (chord key)
      (let loop ((s key) (mods '()))
        (let ((prefix (and (> (string-length s) 2)
                           (assoc (substring s 0 2) '(("C-" "Control_L") ("M-" "Alt_L")
                                                      ("S-" "Shift_L") ("s-" "Super_L"))))))
          (if prefix (loop (substring s 2) (cons (cadr prefix) mods))
              (let ((name (assoc s '(("SPC" "space") ("RET" "Return") ("TAB" "Tab") ("DEL" "BackSpace")
                                     ("ESC" "Escape") ("<left>" "Left") ("<right>" "Right")
                                     ("<up>" "Up") ("<down>" "Down")))))
                (list->vector (reverse (cons (if name (cadr name) s) mods))))))))
    (define (desktop-send-keys! d w keys)
      "Deliver KEYS to W on D.
Require current focus and layout. Delivery is not a redraw."
      (request d "keys" (target-id d w) (field w 'layout) (list->vector (map chord (string-split keys " ")))))
    (define (desktop-look d #:to path #:window [window #f])
      "Capture D to a new PNG at PATH. Return the scene used for that frame.
With WINDOW, render only its own surface tree, not the whole display."
      (request d "look" path (if window (target-id d window) 0)))))
