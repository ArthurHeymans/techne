;;; A guest owns a single slot, identified by view, not pane index. The
;;; split tree and navigation commands still deal only in views.
(require "session.scm")
(require "commands.scm")
(require "dispatch.scm")
(require "keymaps.scm")
(require "modes.scm")
(provide editor-desktop! desktop-pane desktop-pane-label)

(define (guest s v)
  (find (lambda (entry) (= (view-id v) (view-id (cadr entry)))) (or (sget s 'guests) '())))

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
  (list-index (lambda (v) (= (view-id v) (view-id (cadr entry)))) (session-panes s)))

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
         (apps (map vector->list (vector->list (dict-ref message "apps"))))
         (old (or (sget s 'guests) '())))
    (unless (equal? epoch (sget s 'desktop-epoch))
      (for-each (lambda (entry)
                  (let ((i (guest-index s entry)))
                    (when (and i (not (assv (car entry) apps)))
                      (if (pair? (cdr (session-panes s))) (delete-pane! s i)
                          (set-session-panes! s (list (make-view (make-document "") "user")) 0))))) old)
      (sset! s 'guests
             (map (lambda (app)
                    (let ((was (assv (car app) old)))
                      (if was (list (car app) (cadr was) (cadr app))
                          (let ((entry (list (car app) (make-view (make-document "") "user") (cadr app))))
                            (show-guest! s entry) entry)))) apps))
      (let ((focus (dict-ref message "select")))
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
                    (let ((index (guest-index s entry))) (when index (sset! s 'focus index)))))))
      (sset! s 'desktop-epoch epoch))))

