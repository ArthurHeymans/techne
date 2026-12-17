;;; A guest owns a read-only presentation buffer. Splitting a view shares
;;; that buffer across panes and outputs.
(require "session.scm")
(require "commands.scm")
(require "dispatch.scm")
(require "keymaps.scm")
(require "modes.scm")
(require "minibuffer.scm")
(require "targets.scm")
(require "buffers.scm")
(require "remote.scm")
(provide editor-desktop! editor-set-launcher! editor-set-frame-switcher! desktop-pane desktop-pane-label)

(define %launch #f)
(define (editor-set-launcher! send)
  "Use SEND to hand an argument list and working directory to the desktop."
  (set! %launch send))

(define %switch-frame #f)
(define (editor-set-frame-switcher! send)
  "Use SEND to cycle active compositor output focus by a signed delta."
  (set! %switch-frame send))

(define desktop-map (make-keymap))
(define-key! desktop-map "s-d" 'launch-app)
(define-key! desktop-map "M-&" 'desktop-shell-command)
(define-key! desktop-map "C-x 5 o" 'other-frame)
(name-prefix! desktop-map "C-x 5" "frame")

(define-command (other-frame s n)
  "Move focus to the next output frame."
  (unless (and %switch-frame (sget s 'desktop-epoch))
    (error "No desktop attached to this session"))
  (%switch-frame (or n 1)))

(define (require-launcher s)
  (unless (and %launch (sget s 'desktop-epoch)) (error "No desktop attached to this session")))

(define-action application (launch-application s app)
  "Start the selected application on the private display."
  (require-launcher s)
  (%launch (dict-ref app 'argv) (dict-ref app 'directory)))

(define-command (launch-app s n)
  "Choose an installed application and start it on this desktop."
  (require-launcher s)
  (completing-read s "Launch app: "
    (async-source
     (lambda (_)
       (let ((installed (eval 'installed-applications (environment '(techne applications)))))
         (map (lambda (app) (candidate (dict-ref app 'name) #:annotation (dict-ref app 'id) #:target (target 'application app)))
              (installed))))
     #:once #t #:fresh-only #t)
    #:history 'desktop-applications))

(define-command (desktop-shell-command s n)
  "Start a local shell command owned by this desktop, not by the editor.
Use async-shell-command instead to collect output in an editor buffer."
  (require-launcher s)
  (let ((dir (default-directory s)))
    (when (remote-path? dir) (error "Desktop commands need a local directory"))
    (completing-read s "Desktop command: " '() #:require-match #f #:history 'shell-command
      #:accept (lambda (s c)
                 (require-launcher s)
                 (%launch (list "sh" "-c" (candidate-text c)) dir)))))

(define-mode desktop-guest-mode
  "A Wayland application hosted in a desktop pane."
  #:parent 'special-mode
  #:options '((read-only . #t) (buffer-killable . #f))
  ;; M-x desktop-guest-mode can reach any buffer, guest or not.
  #:annotation (lambda (b)
                 (let ((st (buffer-state b)))
                   (and (pair? st) (eq? (car st) 'desktop-guest)
                        (string-append "[Wayland " (number->string (cadr st)) "]")))))

(define %guests '())
(define %guests-epoch 0)

(define (guest-buffer? b)
  (let ((st (buffer-state b)))
    (and (pair? st) (eq? (car st) 'desktop-guest))))

(define (guest-buffer-name label self)
  (let ((base (if (and (string? label) (not (string=? label ""))) label "Application"))
        (free? (lambda (name) (let ((b (buffer-named name))) (or (not b) (eq? b self))))))
    (if (free? base)
        base
        (let loop ((n 2))
          (let ((name (string-append base "<" (number->string n) ">")))
            (if (free? name) name (loop (+ n 1))))))))

(define (shows-guest? v entry)
  (document=? (view-document v) (buffer-document (cadr entry))))

(define (guest s v)
  (find (lambda (entry) (shows-guest? v entry)) %guests))

(define (desktop-pane s v)
  "Return the desktop epoch and guest id of V in S.
Outside desktop sessions, return no fields."
  (let ((epoch (sget s 'desktop-epoch)))
    (if epoch
        (list epoch (cond ((guest s v) => car) (else 0))
              (or (pair? (sget s 'pending)) (pair? (sget s 'prefix-keys))))
        '())))

(define (desktop-pane-label s v)
  "Return the mode line for a guest view V of S, or #f for a native view."
  (let ((entry (guest s v)))
    (and entry (string-append (caddr entry) "  [Wayland " (number->string (car entry)) "]"))))

(define (guest-index s entry)
  (list-index (lambda (v) (shows-guest? v entry)) (session-panes s)))

(define (show-guest! s entry)
  (let ((b (cadr entry)))
    (remember-buffer! b)
    (unless (guest-index s entry)
      (let ((v (make-view (buffer-document b) "user")))
        (set-buffer-view! b v)
        (split-pane! s 'right v)))))

(define (close-guest! s entry)
  (let* ((b (cadr entry))
         (d (buffer-document b))
         (fallback (lambda ()
                     (let ((other (find (lambda (x) (and (not (eq? x b)) (not (guest-buffer? x)))) (buffer-list))))
                       (if other (make-view (buffer-document other) "user")
                           (make-view (make-document "") "user"))))))
    (for-each
     (lambda (sess)
       (let loop ((i (- (length (session-panes sess)) 1)))
         (when (>= i 0)
           (when (document=? (view-document (list-ref (session-panes sess) i)) d)
             (if (pair? (cdr (session-panes sess))) (delete-pane! sess i)
                 (set-session-panes! sess (list (fallback)) 0)))
           (loop (- i 1))))
       (minibuffer-replace-document! sess d fallback))
     (cons s (remove (lambda (x) (eq? x s)) (attached-sessions))))
    (forget-buffer! b)))

(define-command (desktop-show-windows s n)
  "Restore application panes hidden by deleting their windows."
  (for-each (lambda (entry) (show-guest! s entry)) %guests))

(define (editor-desktop! s state)
  "Reconcile S with a complete compositor STATE.
A missed update needs no replay."
  (let* ((message (string->json state))
         (epoch (dict-ref message "epoch"))
         (active? (= (dict-ref message "frame" 0) (dict-ref message "active" 0)))
         (apps (map vector->list (vector->list (dict-ref message "apps"))))
         (seen (or (sget s 'seen-guests) '())))
    (unless (equal? epoch (sget s 'desktop-epoch))
      ;; Only a newer epoch may add, rename, or close shared guest buffers;
      ;; an older epoch arriving late on another output must not drop live apps.
      (when (> epoch %guests-epoch)
        (set! %guests-epoch epoch)
        (for-each (lambda (entry)
                    (unless (assv (car entry) apps) (close-guest! s entry)))
                  %guests)
        (set! %guests
              (map (lambda (app)
                     (let* ((id (car app))
                            (label (cadr app))
                            (was (assv id %guests)))
                       (if was
                           (let* ((b (cadr was))
                                  (entry (list id b label)))
                             (unless (equal? (caddr was) label)
                               (set-buffer-name! b (guest-buffer-name label b)))
                             entry)
                           (let* ((b (make-buffer (make-presentation) (guest-buffer-name label #f) 'desktop-guest-mode
                                                  #:state (list 'desktop-guest id)))
                                  (entry (list id b label)))
                             (remember-buffer! b)
                             entry))))
                   apps)))
      (when active?
        (for-each (lambda (entry)
                    (unless (memv (car entry) seen) (show-guest! s entry)))
                  %guests))
      (sset! s 'seen-guests (map car %guests))
      (let ((focus (and active? (dict-ref message "select"))))
        (cond ((equal? focus (dict-ref message "base"))
               ;; A click may already have selected a particular native pane.
               ;; An explicit canvas request has no click to do that for it.
               (when (guest s (pane-view s))
                 (let ((native (find (lambda (v) (not (guest s v))) (session-panes s))))
                   (if native (focus-view! s native)
                       (let ((v (make-view (make-document "") "user")))
                         (split-pane! s 'right v)
                         (focus-view! s v))))))
              ((and (integer? focus) (assv focus %guests))
               => (lambda (entry)
                    (let* ((view (dict-ref message "view" #f))
                           (index (or (and (integer? view)
                                           (list-index (lambda (v) (and (= view (view-id v)) (shows-guest? v entry)))
                                                       (session-panes s)))
                                      (and (shows-guest? (pane-view s) entry) (session-focus s))
                                      (guest-index s entry))))
                      (when index (sset! s 'focus index)))))))
      (sset! s 'desktop-map desktop-map)
      (sset! s 'desktop-epoch epoch)
      (let ((notice (dict-ref message "notice" #f)))
        (when (and active? (string? notice)) (message! s notice))))))

