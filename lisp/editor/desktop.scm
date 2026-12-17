;;; A guest owns a document. Splitting a view shares that document, just
;;; as it does for text. Keep one view even while the guest is hidden.
(require "session.scm")
(require "commands.scm")
(require "dispatch.scm")
(require "keymaps.scm")
(require "modes.scm")
(require "minibuffer.scm")
(require "targets.scm")
(require "buffers.scm")
(require "remote.scm")
(provide editor-desktop! editor-set-launcher! desktop-pane desktop-pane-label)

(define %launch #f)
(define (editor-set-launcher! send)
  "Use SEND to hand an argument list and working directory to the desktop."
  (set! %launch send))

(define desktop-map (make-keymap))
(define-key! desktop-map "s-d" 'launch-app)
(define-key! desktop-map "M-&" 'desktop-shell-command)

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

(define (shows-guest? v entry)
  (document=? (view-document v) (view-document (cadr entry))))

(define (guest s v)
  (find (lambda (entry) (shows-guest? v entry)) (or (sget s 'guests) '())))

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
  (unless (guest-index s entry) (split-pane! s 'right (cadr entry))))

(define-command (desktop-show-windows s n)
  "Restore application panes hidden by deleting their windows."
  (for-each (lambda (entry) (show-guest! s entry)) (or (sget s 'guests) '())))

(define (editor-desktop! s state)
  "Reconcile S with a complete compositor STATE.
A missed update needs no replay."
  (let* ((message (string->json state))
         (epoch (dict-ref message "epoch"))
         (active? (= (dict-ref message "frame" 0) (dict-ref message "active" 0)))
         (apps (map vector->list (vector->list (dict-ref message "apps"))))
         (old (or (sget s 'guests) '())))
    (unless (equal? epoch (sget s 'desktop-epoch))
      ;; Remove every copy of a closed client, in reverse pane order.
      (let loop ((i (- (length (session-panes s)) 1)))
        (when (>= i 0)
          (let ((entry (guest s (list-ref (session-panes s) i))))
            (when (and entry (not (assv (car entry) apps)))
              (if (pair? (cdr (session-panes s))) (delete-pane! s i)
                  (set-session-panes! s (list (make-view (make-document "") "user")) 0))))
          (loop (- i 1))))
      (sset! s 'guests
             (map (lambda (app)
                    (let ((was (assv (car app) old)))
                      (if was (list (car app) (cadr was) (cadr app))
                          (let ((entry (list (car app) (make-view (make-document "") "user") (cadr app))))
                             (when active? (show-guest! s entry)) entry)))) apps))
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
              ((and (integer? focus) (assv focus (sget s 'guests)))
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

