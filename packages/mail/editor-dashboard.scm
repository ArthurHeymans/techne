;;; The dashboard, as mu4e's main view or Gnus's group buffer: where mail
;;; starts and q from a list returns to. The groups across accounts, then
;;; every account and its folders, with how much is unread in each, then
;;; what there is to do. RET opens a view as a list above the reader.
(define-mode mail-dashboard-mode
  "Mail's dashboard: groups, accounts and their folders, and commands.
n/p select a row and RET opens it: a group or folder as a list of its
messages above the reader. i, u, s and a open Inbox, Unread, Starred
and All mail. TAB folds an account's folders; c marks all of
the selected row's mail read. / searches all mail, g fetches mail, C
composes, D opens the drafts, and q leaves mail."
  #:parent 'listing-mode
  #:layer (lambda (d from to) (dashboard-layer d))
  #:options '((inherit-on-attach . #f) (line-numbers . #f) (eob-marker . "") (cursor-visible . #f))
  #:keys '(("n" mail-dashboard-next) ("p" mail-dashboard-previous) ("j" mail-dashboard-next) ("k" mail-dashboard-previous)
           ("C-n" mail-dashboard-next) ("C-p" mail-dashboard-previous) ("<down>" mail-dashboard-next) ("<up>" mail-dashboard-previous)
           ("SPC" mail-dashboard-next) ("RET" mail-dashboard-open) ("TAB" mail-dashboard-fold)
           ("i" mail-inbox) ("u" mail-unread) ("s" mail-starred) ("a" mail-all)
           ("/" mail-search) ("G" mail-groups) ("g" mail-sync) ("e" mail-sync-status) ("c" mail-catch-up)
           ("C" mail-compose) ("D" mail-drafts) ("q" mail-quit) ("C-c C-k" mail-cancel-sync)
           ("C-/" mail-undo) ("C-_" mail-undo))
  #:normal '(("j" mail-dashboard-next) ("k" mail-dashboard-previous) ("n" mail-dashboard-next) ("p" mail-dashboard-previous)
             ("C-n" mail-dashboard-next) ("C-p" mail-dashboard-previous) ("<down>" mail-dashboard-next) ("<up>" mail-dashboard-previous)
             ("RET" mail-dashboard-open) ("TAB" mail-dashboard-fold)
             ("i" mail-inbox) ("u" mail-unread) ("s" mail-starred) ("a" mail-all)
             ("/" mail-search) ("G" mail-groups) ("g r" mail-sync) ("e" mail-sync-status) ("c" mail-catch-up)
             ("C" mail-compose) ("D" mail-drafts) ("q" mail-quit)))

(define (overview)
  ;; (ID FOLDER ...) for every account: configured ones in the order of
  ;; `mail-accounts`, then any the cache holds mail of that no longer is.
  (let* ((folders (mail-store-folders (database!)))
         (configured (filter-map (lambda (a) (let ((id (mail-ref a 'id))) (and (string? id) id))) (configured-accounts)))
         (cached (delete-duplicates (map (lambda (f) (mail-ref f 'account)) folders)))
         (ids (append configured (remove (lambda (id) (member id configured)) cached))))
    (map (lambda (id)
           (cons id (by-rank (filter (lambda (f) (equal? (mail-ref f 'account) id)) folders)
                             (lambda (f) (mail-ref f 'mailbox)))))
         ids)))
(define (sum-of folders key) (fold (lambda (f n) (+ n (or (mail-ref f key) 0))) 0 folders))
(define (inbox-folder? f) (string=? (string-downcase (mail-ref f 'mailbox)) "inbox"))
(define (account-view id cached)
  ;; An account's row opens its Inbox; one without, all of its mail.
  (if (any inbox-folder? cached) (list 'inbox id #f) (list 'all id #f)))
(define (account-folders-shown cached)
  ;; What an account's row counts: its Inbox, else all its mail, a
  ;; message once.
  (let ((inbox (filter inbox-folder? cached)))
    (if (pair? inbox) inbox (map (lambda (f) (list (cons 'messages (mail-ref f 'shown)) (cons 'unread (mail-ref f 'shown-unread)))) cached))))

(define (dashboard-rows b)
  (let* ((st (listing-get b 'mail-state)) (accounts (get st 'overview '()))
         (folders (append-map cdr accounts)) (folded (get st 'folded '()))
         (width (max 48 (- (get st 'columns 100) 2)))
         (name-width (max 18 (min 40 (- width 36))))
         (keys '()))
    (define (pad-left text n) (string-append (make-string (max 0 (- n (mail-columns text))) #\space) text))
    (define (line key target hint label unread total note #:indent [indent ""])
      ;; A row to select: the key that opens it, its name, how many of its
      ;; messages are unread and how many there are, and a note.
      (set! keys (cons key keys))
      (row #:key key #:target target
           (list (list (string-append "  " (mail-pad hint 3)) 'mail.status)
                 (list (mail-pad (string-append indent label) name-width) (if (> unread 0) 'mail.unread 'mail.subject))
                 (list (pad-left (if (> unread 0) (grouped unread) "") 8) 'mail.unread)
                 (list (pad-left (if total (grouped total) "") 10) 'mail.count)
                 (list (if note (string-append "   " (short note (max 10 (- width name-width 26)))) "") 'mail.preview))))
    (define (heading key label #:counts? [counts? #f])
      (row #:key key (list (list (string-append "  " (if counts? (mail-pad label (+ 3 name-width)) label)) 'mail.section)
                           (list (if counts? (string-append (pad-left "Unread" 8) (pad-left "Messages" 10)) "") 'mail.section))))
    (define (account-note id cached)
      (let ((status (hash-table-ref/default %account-status id #f)))
        (cond (status status)
              ((not (account-by-id id)) "not configured · g drops it")
              ((null? cached) "not fetched yet · g fetches it")
              (else #f))))
    (let ((rows
           (append
            (list (row #:key "title" (list (list "  Mail" 'mail.title)))
                  (row #:key "status" #:target (target 'mail-control '(sync-status))
                       (list (list (string-append "  " (short (if (sync-quiet?)
                                                                  (string-append (grouped (sum-of folders 'shown)) " messages cached"
                                                                                 (if (pair? (configured-accounts)) " · g fetches new mail" ""))
                                                                  %sync-status)
                                                              (- width 2)))
                                   'mail.preview)))
                  (row #:key "gap-1" "")
                  (heading "views" "Views" #:counts? #t)
                  (line "inbox" (target 'mail-view '(inbox #f #f)) "i" "Inbox"
                        (sum-of (filter inbox-folder? folders) 'unread) (sum-of (filter inbox-folder? folders) 'messages) #f)
                  (line "unread" (target 'mail-view '(unread #f #f)) "u" "Unread"
                        (sum-of folders 'shown-unread) #f #f)
                  (line "starred" (target 'mail-view '(starred #f #f)) "s" "Starred" 0 (sum-of folders 'starred) #f)
                  (line "all" (target 'mail-view '(all #f #f)) "a" "All mail" (sum-of folders 'shown-unread) (sum-of folders 'shown) #f)
                  (line "drafts" (target 'mail-control '(drafts)) "D" "Drafts" 0 (get st 'drafts 0) #f)
                  (row #:key "gap-2" "")
                  (heading "accounts" "Accounts" #:counts? #t))
            (if (null? accounts)
                (list (row #:key "no-accounts" (list (list "  No accounts yet. Set mail-accounts in your Scheme configuration." (quote mail.preview)))))
                (append-map
                 (lambda (account)
                   (let* ((id (car account)) (cached (cdr account)) (open? (not (member id folded))))
                     (cons (line (string-append "account:" id) (target 'mail-view (account-view id cached))
                                 (if (null? cached) "" (if open? "▾" "▸")) id
                                 (sum-of (account-folders-shown cached) 'unread) (and (pair? cached) (sum-of (account-folders-shown cached) 'messages))
                                 (account-note id cached))
                           (if open?
                               (map (lambda (f)
                                      (line (string-append "folder:" id "\x0;" (mail-ref f 'mailbox))
                                            (target 'mail-view (list 'all id (mail-ref f 'mailbox)))
                                            "" (mail-ref f 'mailbox) (mail-ref f 'unread) (mail-ref f 'messages) #f #:indent "  "))
                                    cached)
                               '()))))
                 accounts))
            (list (row #:key "gap-3" "")
                  (heading "do" "Do")
                  (line "search" (target 'mail-control '(search)) "/" "Search all mail" 0 #f #f)
                  (line "compose" (target 'mail-control '(compose)) "C" "Compose" 0 #f #f)

                  (line "sync" (target 'mail-control '(sync)) "g" "Fetch mail" 0 #f
                        (if %sync-task "running · C-c C-k cancels" #f))
                  (line "quit" (target 'mail-control '(quit)) "q" "Leave mail" 0 #f #f)))))
      (put! st 'dash-keys (reverse keys))
      rows)))

(define (dashboard-layer d)
  ;; The selected row's background, as in the list of messages.
  (let* ((b (document-buffer d)) (st (and b (listing-get b 'mail-state))) (key (and st (get st 'dash-key)))
         (span (and key (presentation-row-span d key))))
    (if span (list (list (car span) (min (document-length d) (+ 1 (cadr span))) 'mail.selected)) '())))

(define (dashboard! s)
  ;; The dashboard's rows made again, from what the cache holds now.
  (let ((st (mail-state s)))
    (put! st 'columns (or (sget s 'viewport-columns) 100))
    (put! st 'overview (overview))
    (put! st 'drafts (length (mail-store-drafts (database!))))
    (let ((b (make-listing-buffer! (mail-buffer-name st "*mail*") 'mail-dashboard-mode dashboard-rows #:state (list (cons 'mail-state st)))))
      (put! st 'dashboard b)
      (let ((keys (get st 'dash-keys '())))
        (unless (member (get st 'dash-key) keys)
          (put! st 'dash-key (and (pair? keys) (car keys)))
          (listing-redisplay! b)))
      b)))
(define (dashboard-shown? s)
  (let ((b (get (mail-state s) 'dashboard)))
    (and b (any (lambda (v) (document=? (view-document v) (buffer-document b))) (session-panes s)))))
(define (show-dashboard! s)
  ;; The dashboard alone in the frame, the panes before mail kept for q.
  (let ((st (mail-state s)))
    (unless (get st 'before)
      (put! st 'before (list (session-panes s) (session-tree s) (session-focus s))))
    (let* ((b (dashboard! s))
           (v (or (let ((v (get st 'dashboard-view))) (and v (document=? (view-document v) (buffer-document b)) v))
                  (make-view (buffer-document b) "user"))))
      (put! st 'dashboard-view v)
      (set-session-panes! s (list v) 0)
      (when (get st 'dash-key) (listing-goto! s b (get st 'dash-key))))))

(define (dashboard-step! s n)
  (let* ((st (mail-state s)) (b (get st 'dashboard)) (keys (get st 'dash-keys '()))
         (at (or (list-index (lambda (k) (equal? k (get st 'dash-key))) keys) 0))
         (next (max 0 (min (- (length keys) 1) (+ at n)))))
    (when (pair? keys)
      (put! st 'dash-key (list-ref keys next))
      (listing-redisplay! b)
      (listing-goto! s b (list-ref keys next)))))
(define (dashboard-target s)
  (let* ((st (mail-state s)) (b (get st 'dashboard)) (key (get st 'dash-key))
         (r (and b key (hash-table-ref/default (listing-get b 'rows) key #f))))
    (and r (row-target r))))
(define-command (mail-dashboard-next s n) "Select the next row of the mail dashboard." (dashboard-step! s n))
(define-command (mail-dashboard-previous s n) "Select the previous row of the mail dashboard." (dashboard-step! s (- n)))
(define-command (mail-dashboard-open s n)
  "Open the selected group, account or folder, or do the selected command."
  (let ((t (dashboard-target s)))
    (cond ((not t) (message! s "Nothing to open here"))
          ((eq? (target-kind t) 'mail-view) (open-view! s (target-value t)))
          (else (mail-use-control s (target-value t))))))
(define-command (mail-dashboard-fold s n)
  "Show or hide the folders of the selected account, as Gnus folds a topic."
  (let* ((st (mail-state s)) (t (dashboard-target s)) (view (and t (eq? (target-kind t) 'mail-view) (target-value t))))
    (if (not (and view (cadr view)))
        (message! s "Select an account to fold its folders")
        (let ((id (cadr view)) (folded (get st 'folded '())))
          (put! st 'folded (if (member id folded) (delete id folded) (cons id folded)))
          (put! st 'dash-key (string-append "account:" id))
          (listing-redisplay! (get st 'dashboard))
          (listing-goto! s (get st 'dashboard) (get st 'dash-key))))))
(define-command (mail-dashboard s n)
  "Show the mail dashboard: groups, accounts and folders, and commands."
  (database!) (show-dashboard! s))
(define-action mail-view (mail-open-view s view)
  "List the messages of this group, account or folder above the reader."
  (open-view! s view))
(define-command (mail-inbox s n) "List the Inbox of every account." (open-view! s '(inbox #f #f)))
(define-command (mail-unread s n) "List the unread mail of every account." (open-view! s '(unread #f #f)))
(define-command (mail-starred s n) "List the starred mail of every account." (open-view! s '(starred #f #f)))

(define-command (mail-all s n) "List all mail of every account." (open-view! s '(all #f #f)))
;; Selection is the row's background; whatever moved point (a click,
;; M-<) selects the row it is on, or goes back to the selected one.
(add-hook! 'operation-ended 'mail-dashboard-selection
  (lambda (s op)
    (let ((b (current-buffer s)) (st (sget s 'mail)))
      (when (and st b (eq? (buffer-mode b) 'mail-dashboard-mode) (not (sget s 'transient)))
        (let ((at (listing-key-at b (point s))))
          (cond ((and at (member at (get st 'dash-keys '())))
                 (unless (equal? at (get st 'dash-key)) (put! st 'dash-key at) (listing-redisplay! b)))
                ((get st 'dash-key) (listing-goto! s b (get st 'dash-key)))))))))

(define (reveal-summary! s)
  ;; Reader navigation updates an unfocused view. Frontends only auto-follow
  ;; the focused caret, so ask their existing visual recenter mechanism to
  ;; reveal this row without guessing pixels or changing the reader's focus.
  (let* ((st (mail-state s)) (b (get st 'summary)) (id (get st 'selected))
         (span (and b id (presentation-row-span (buffer-document b) (number->string id))))
         (shown (and b (find (lambda (v) (document=? (view-document v) (buffer-document b))) (session-panes s))))
         (v (or shown (get st 'summary-view))))
    (when (and span v (document=? (view-document v) (buffer-document b)))
      (view-set-ranges! v (list (list (car span) (car span))) 0)
      (when shown (request-view! s '(recenter middle) #:view v)))))

(define-command (mail-next s n)
  "Select the next summary without decoding its body.
In the reader, open it and mark it read."
  (step! s n))
(define-command (mail-previous s n)
  "Select the previous summary; in the reader, mark it read."
  (step! s (- n)))
(define (step! s n)
  (let* ((st (mail-state s)) (messages (get st 'messages '()))
         (reader? (eq? (buffer-mode (current-buffer s)) 'mail-message-mode))
         (ids (if reader? (get st 'navigation '()) (map (lambda (m) (mail-ref m 'id)) messages)))
         (index (or (list-index (lambda (id) (equal? id (if reader? (get st 'reader-id) (or (row-id s) (get st 'selected))))) ids) 0)))
    (if (null? ids) (message! s "No messages here")
        (let ((next (+ index n)))
          (if (or (< next 0) (>= next (length ids))) (message! s "No more messages in this group")
              ;; Selecting a row only moves the highlight, which is drawn
              ;; from `selected` each time: the list is not made again.
              (begin (put! st 'selected (list-ref ids next))
                     (if reader?
                         (begin
                           (put! st 'reader-id (list-ref ids next)) (put! st 'quotes? #f) (put! st 'body-view 'auto)
                           (remember-state! (list (get st 'reader-id)) 'unread #f)
                           (shown-read! s (get st 'reader-id))
                           (reader! s)
                           (move! s (lambda (p) 0)) (view-set-scroll! (session-view s) 0)
                           (reveal-summary! s))
                         (listing-goto! s (get st 'summary) (number->string (get st 'selected))))))))))
(define (shown-read! s id)
  ;; Message ID, just read, as its row and the header's count show it:
  ;; what the list holds is changed, not asked of the cache again.
  (let* ((st (mail-state s)) (was? #f)
         (messages (map (lambda (m)
                          (if (and (equal? (mail-ref m 'id) id) (= (mail-ref m 'unread) 1))
                              (begin (set! was? #t) (cons (cons 'unread 0) m))
                              m))
                        (get st 'messages '()))))
    (when was?
      (put! st 'messages messages)
      (put! st 'view-unread (max 0 (- (get st 'view-unread 0) 1)))
      (when (get st 'summary) (listing-redisplay! (get st 'summary))))))

(define-command (mail-read s n)
  "Read the message at point, marking it read (S, for a Maildir message).
In the reader, n and p then follow the list: through a conversation's
replies in order, then on to the next one."
  (let* ((st (mail-state s)) (id (current-id s)))
    (put! st 'selected id) (put! st 'reader-id id)
    (put! st 'navigation (map (lambda (m) (mail-ref m 'id)) (get st 'messages '())))
    (put! st 'quotes? #f) (put! st 'body-view 'auto)
    (remember-state! (list id) 'unread #f) (shown-read! s id) (reader! s)
    ;; The list stays when a message opens: a reader closed with q, a
    ;; list given the frame with f, or the list shown alone any other
    ;; way, splits again. Only a frame too small for two keeps one pane.
    (unless (or (mail-single-pane? s) (= (length (session-panes s)) 2))
      (put! st 'reader-closed? #f) (put! st 'maximized? #f)
      (focus-mail-buffer! s (get st 'summary) 0)
      (arrange-mail! s) (listing-redisplay! (get st 'summary)))
    (focus-mail-buffer! s (get st 'reader) 1)
    (move! s (lambda (p) 0)) (view-set-scroll! (session-view s) 0)
    (reveal-summary! s)))
(define-action mail-message (mail-open-message s id)
  "Read this cached message in the private reader."
  (put! (mail-state s) 'selected id) (put! (mail-state s) 'reader-id id) (mail-read s 1))

(define (focus-mail-buffer! s b preferred)
  (let* ((panes (session-panes s))
         (shown (list-index (lambda (v) (document=? (view-document v) (buffer-document b))) panes)))
    (sset! s 'focus (or shown (min preferred (- (length panes) 1))))
    (show-buffer! s b)))

(define-command (mail-toggle-layout s n)
  "Maximize this mail pane, or restore the list and reader split.
Short bottom layouts and narrow side layouts stay in one pane."
  (if (and (= (length (session-panes s)) 1) (mail-single-pane? s))
      (message! s "Full-width mail · b back to messages · RET opens a message")
      (let ((st (mail-state s)))
        (cond ((and (get st 'reader-closed?) (not (get st 'reader-id)))
               (message! s "RET opens the selected message beside the list"))
              ((get st 'reader-closed?)
               ;; The list alone after q: f splits again, as RET would.
               (put! st 'reader-closed? #f) (reader! s)
               (arrange-mail! s) (listing-redisplay! (get st 'summary)))
              (else
               (put! st 'maximized? (> (length (session-panes s)) 1))
               (arrange-mail! s) (listing-redisplay! (get st 'summary)))))))
(define-command (mail-close-reader s n)
  "Close the reader's pane, leaving the list the frame; RET opens it again.
In one pane, as a narrow frame has, go back to the list."
  (let ((st (mail-state s)))
    (if (or (= (length (session-panes s)) 1) (mail-single-pane? s))
        (mail-back s 1)
        (begin (put! st 'reader-closed? #t)
               (focus-mail-buffer! s (get st 'summary) 0)
               (arrange-mail! s) (listing-redisplay! (get st 'summary))
               (when (get st 'selected) (listing-goto! s (get st 'summary) (number->string (get st 'selected))))))))
(define-command (mail-toggle-reader-position s n)
  "Switch the mail reader between bottom and side, preserving views.
Set the global mail-reader-position preference for this runtime."
  (set-option! 'mail-reader-position (if (eq? (option #f 'mail-reader-position) 'bottom) 'side 'bottom))
  (let ((b (current-buffer s)))
    (when (and (sget s 'mail) b (memq (buffer-mode b) '(mail-summary-mode mail-message-mode)))
      (arrange-mail! s) (listing-redisplay! (get (mail-state s) 'summary))))
  (message! s (string-append "Mail reader: " (symbol->string (option #f 'mail-reader-position)))))

(define (mail-mode? b modes) (and b (memq (buffer-mode b) modes) #t))
(define (note-origin! s)
  ;; Where b and q go back to from help, setup, sync details, source or
  ;; a draft: the dashboard, or the list and reader.
  (let ((b (current-buffer s)))
    (cond ((mail-mode? b '(mail-dashboard-mode)) (put! (mail-state s) 'origin 'dashboard))
          ((mail-mode? b '(mail-drafts-mode)) (put! (mail-state s) 'origin 'drafts))
          ((mail-mode? b '(mail-summary-mode mail-message-mode)) (put! (mail-state s) 'origin 'messages)))))
(define (show-aside! s b)
  ;; Shown in the pane it was asked from.
  (note-origin! s)
  (show-buffer! s b))
(define-command (mail-back s n)
  "Return to the selected summary, saving an open draft before leaving it.
From what the dashboard showed (help, a draft), return to the dashboard."
  (let ((b (current-buffer s)))
    (when (and (eq? (buffer-mode b) 'mail-compose-mode) (draft-dirty? b)) (mail-save-draft s 1)))
  (return-from-aside! s))
(define (return-from-aside! s)
  (let* ((st (mail-state s)) (b (get st 'summary))
         (aside? (not (mail-mode? (current-buffer s) '(mail-summary-mode mail-message-mode mail-dashboard-mode mail-drafts-mode)))))
    (cond ((and aside? (eq? (get st 'origin) 'dashboard)) (show-dashboard! s))
          ((and aside? (eq? (get st 'origin) 'drafts)) (show-drafts! s))
          (b (focus-mail-buffer! s b 0)
             (when (get st 'selected) (listing-goto! s b (number->string (get st 'selected)))))
          (else (workspace! s)))))
(define-command (mail-quit s n)
  "Leave mail and restore the panes that were shown before it."
  (let* ((st (mail-state s)) (before (get st 'before)))
    (when before (set-session-panes! s (car before) (caddr before)) (set-session-tree! s (cadr before)) (put! st 'before #f))))

(define-command (mail-search s n)
  "Search cached mail by text, fields, or message state.
Use from:, subject:, in:, account:, is:unread, is:read or is:starred.
Bare words search sender, subject and body; field
filters match literal substrings. All terms must match. For example, use
from:ada subject:release is:unread. From a mail list, search within that
list; from the dashboard or outside mail, search all cached mail."
  (let* ((st (mail-state s))
         (within? (mail-mode? (current-buffer s) '(mail-summary-mode mail-message-mode)))
         (view (if within? (view-of st) '(all #f #f))))
    (completing-read s (if within? (string-append "Search " (view-label view) ": ") "Search all mail: ") '()
                     #:require-match #f #:initial (if within? (get st 'query "") "") #:history 'mail-search
                     #:accept (lambda (s c) (open-view! s view #:query (candidate-text c))))))
(define-command (mail-clear-search s n)
  "Clear the current mail search, keeping the selected group."
  (open-view! s (view-of (mail-state s))))
(define-command (mail-groups s n)
  "Choose a group, an account or one of its folders, and list its mail.
Groups are across accounts: Inbox, Unread, Starred, All mail."
  (let* ((accounts (overview))
         (candidates
          (append
           (map (lambda (g) (candidate (group-label g) #:target (target 'mail-view (list g #f #f)))) '(inbox unread starred all))
           (append-map
            (lambda (account)
              (let ((id (car account)))
                (cons (candidate id #:annotation (string-append (grouped (sum-of (account-folders-shown (cdr account)) 'unread)) " unread")
                                 #:target (target 'mail-view (account-view id (cdr account))))
                      (map (lambda (f)
                             (candidate (view-label (list 'all id (mail-ref f 'mailbox)))
                                        #:annotation (string-append (grouped (mail-ref f 'unread)) " unread · "
                                                                    (grouped (mail-ref f 'messages)) " messages")
                                        #:target (target 'mail-view (list 'all id (mail-ref f 'mailbox)))))
                           (cdr account)))))
            accounts))))
    (completing-read s "Mail group or folder: " candidates
                     #:accept (lambda (s c) (open-view! s (target-value (candidate-target c)))))))

(define (affected-ids s)
  (let ((b (current-buffer s)))
    (if (and b (eq? (buffer-mode b) 'mail-summary-mode))
        (let ((marked (listing-marked b #\*)))
          (if (pair? marked) (map target-value marked) (list (current-id s))))
        (list (current-id s)))))
(define (remember-state! ids field value #:more? [more? #f] #:copies? [copies? #t])
  ;; Record each changed copy, only after its batch has been written.
  (let ((more? more?))
    (for-each (lambda (id) (hash-table-delete! %kept id)) ids)
    (mail-store-state! (database!) ids field value #:copies? copies?
      #:on-change (lambda (entries) (remember! entries #:more? more?) (set! more? #t)))))
(define (remember! changed #:more? [more? #f])
  (when (pair? changed)
    (set! %last-before (if more? (append changed %last-before) changed)) (set! %last-change #t)))
(define (change! s field)
  (let* ((ids (affected-ids s)) (messages (map (lambda (id) (mail-store-message (database!) id #:raw? #f)) ids))
         (value (not (= (mail-ref (car messages) field) 1))))
    (remember-state! ids field value)
    (refresh! s)
    (message! s (string-append (number->string (length ids)) (if (= (length ids) 1) " message" " messages")
                               " updated · a undoes"))))

