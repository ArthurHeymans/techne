;;; A native Scheme mail application. IMAP and Maildir share one local cache,
;;; one rich reader, and one composer. No source mail is deleted or changed.
(import (techne editor) (techne mail store) (techne mail mime) (techne mail html) (techne mail address)
        (techne mail imap) (techne mail maildir) (techne mail smtp) (techne mail thread) (techne mail date)
        (techne time) (techne uuid) (techne path) (techne task) (techne secrets))


(define-face mail.title "The mail workspace title." #:fg 'blue #:weight 'bold #:height 1.35)
(define-face mail.section "Mail navigation and section labels." #:fg 'subtext #:weight 'bold)
(define-face mail.unread "Unread mail subjects." #:fg 'text #:weight 'bold)
(define-face mail.subject "Read mail subjects." #:fg 'subtext)
(define-face mail.preview "Mail sender and preview text." #:fg 'overlay)
(define-face mail.selected "The selected mail summary." #:bg 'surface0 #:extend #t)
(define-face mail.star "The star of a starred conversation." #:fg 'yellow)
(define-face mail.status "Local mail state and private-view notices." #:fg 'teal)
(define-face mail.count "Message counts on the mail dashboard." #:fg 'overlay)

(define %db #f)
(define %sync-task #f)
(define %deliveries 0)
(define %sync-imported 0)
(define %sync-removed 0)
(define %sync-issues '())
;; What a sync left out on purpose, as (ACCOUNT MAILBOX COUNT): messages
;; over the 16 MiB a message may have. Not a failure: reported, not alarming.
(define %sync-large '())
(define %idle-status "Local cache · no source changes")
(define %sync-status %idle-status)
;; What the last sync, or the one running, did for each account, by id.
(define %account-status (make-hash-table))
;; Nothing to report: no sync has run.
(define (sync-quiet?) (string=? %sync-status %idle-status))
;; The listed messages the query no longer finds, as last read from the
;; cache: read once per change, not once per key.
(define %kept (make-hash-table))
(define %last-change #f)
(define %last-before '())


(define (mail-append-map proc . lists) (apply append (apply map proc lists)))

(define (get st key . default) (hash-table-ref/default st key (if (pair? default) (car default) #f)))
(define (put! st key value) (hash-table-set! st key value))
(define (safe-text text)
  ;; Received text must not inject terminal escapes or directional overrides.
  (list->string
   (map (lambda (c)
          (let ((n (char->integer c)))
            (cond ((memv c '(#\newline #\tab)) c)
                  ((< n 32) (integer->char (+ 9216 n)))
                  ((= n 127) #\x2421)
                  ((or (<= 8234 n 8238) (<= 8294 n 8297)) #\xFFFD)
                  (else c)))) (string->list text))))
(define (one-line text)
  (list->string (map (lambda (c) (if (memv c '(#\newline #\tab #\return)) #\space c))
                    (string->list (safe-text text)))))
(define (short text n)
  (let ((text (one-line text))) (if (> (string-length text) n) (string-append (substring text 0 (- n 1)) "…") text)))
(define (ensure-directory! path)
  (unless (file-exists? path)
    (let ((parent (path-directory path)))
      (unless (or (string=? parent path) (string=? parent "")) (ensure-directory! parent))
      (create-directory path #o700))))
(define (database!)
  (or %db
      (let* ((path (or (option #f 'mail-database)
                       (string-append (or (get-environment-variable "XDG_DATA_HOME")
                                          (string-append (or (get-environment-variable "HOME") ".") "/.local/share"))
                                      "/techne/mail/cache.sqlite"))))
        (unless (string=? path ":memory:") (ensure-directory! (path-directory path)))
        (set! %db (mail-store-open path)) %db)))
(define %mail-session-count 0)
(define (mail-state s)
  (or (sget s 'mail)
      (let ((st (make-hash-table)))
        (set! %mail-session-count (+ %mail-session-count 1))
        (put! st 'session-number %mail-session-count)
        (put! st 'group 'unread) (put! st 'query "") (sset! s 'mail st) st)))
(define (mail-buffer-name st name)
  (let ((n (get st 'session-number)))
    (if (= n 1) name (string-append name "<" (number->string n) ">"))))
(define (configured-accounts)
  (let ((accounts (option #f 'mail-accounts))) (if (list? accounts) accounts '())))
(define (account-by-id id) (find (lambda (a) (equal? (mail-ref a 'id) id)) (configured-accounts)))
(define (reveal-credential value query)
  (cond ((secret? value) (secret-reveal value))
        ((secret-ref? value)
         (let ((resolved (secret-resolve value #:query query)))
           (and resolved (secret-reveal resolved))))
        ((string? value) value)
        (else #f)))

(define (mail-secret-query account purpose)
  (let* ((smtp? (eq? purpose 'smtp))
         (host (mail-ref account (if smtp? 'smtp-host 'host) #f))
         (user (if smtp? (mail-ref account 'smtp-user (mail-ref account 'user #f))
                   (mail-ref account 'user #f)))
         (security (mail-ref account (if smtp? 'smtp-security 'imap-security) 'implicit-tls))
         (port (mail-ref account (if smtp? 'smtp-port 'port)
                         (if smtp? (if (eq? security 'starttls) 587 465)
                                   (if (eq? security 'starttls) 143 993))))
         (acct (mail-ref account 'id #f)))
    (append (list (cons 'service purpose))
            (if host (list (cons 'host host)) '())
            (if user (list (cons 'user user)) '())
            (if port (list (cons 'port port)) '())
            (if acct (list (cons 'account acct)) '()))))

(define (secret account purpose)
  (let* ((query (mail-secret-query account purpose))
         (direct (mail-ref account (if (eq? purpose 'smtp) 'smtp-secret 'secret) #f))
         (provider (option #f 'mail-credential-provider)))
    (cond
      ((string? direct)
       (error "Mail account secret must be a secret-ref, not a plaintext string"))
      ((or (secret? direct) (secret-ref? direct))
       (let ((value (reveal-credential direct query)))
         (unless (string? value) (error "No mail secret found"))
         value))
      ((procedure? provider)
       (let ((value (reveal-credential (provider account purpose) query)))
         (unless (string? value) (error "The mail credential provider returned no secret"))
         value))
      (else
       (let* ((host (let ((e (assq 'host query))) (and e (cdr e))))
              (user (let ((e (assq 'user query))) (and e (cdr e))))
              (port (let ((e (assq 'port query))) (and e (cdr e))))
              (acct (let ((e (assq 'account query))) (and e (cdr e))))
              (found (secret-lookup #:service purpose
                                    #:host host
                                    #:user user
                                    #:port port
                                    #:account acct
                                    #:sources (option #f 'secret-sources))))
         (unless found
           (error "No mail secret found; configure secret-sources or mail-credential-provider"))
         (secret-reveal found))))))
(define (selected-message s)
  (let* ((st (mail-state s))
         (id (if (eq? (buffer-mode (current-buffer s)) 'mail-summary-mode)
                 (get st 'selected) (or (get st 'reader-id) (get st 'selected)))))
    (and id (mail-store-message (database!) id))))
(define (row-id s)
  (let ((t (target-at (doc s) (point s))))
    (and t (eq? (target-kind t) 'mail-message) (target-value t))))
(define (current-id s)
  (or (row-id s)
      (let ((st (mail-state s)))
        (if (eq? (buffer-mode (current-buffer s)) 'mail-summary-mode) (get st 'selected)
            (or (get st 'reader-id) (get st 'selected))))
      (error "Select a message first")))
(define (narrow? s) (< (or (sget s 'viewport-columns) 160) 110))
(define (compact-date date)
  (mail-date-label date #:zone (guard (e ((not (task-cancelled-condition? e)) "UTC")) (local-zone))))
(define (group-label group)
  (case group ((all) "All mail") ((unread) "Unread") ((starred) "Starred") (else "Inbox")))

;;; A view is what a list shows: (GROUP ACCOUNT MAILBOX). A group across
;;; accounts has neither; an account's Inbox is (inbox ID #f), and one of
;;; its folders, all that is in it, (all ID MAILBOX).
(define (view-of st) (list (get st 'group 'inbox) (get st 'account) (get st 'mailbox)))
(define (view-label view)
  (cond ((caddr view) (string-append (cadr view) " · " (caddr view)))
        ((and (cadr view) (eq? (car view) 'inbox)) (string-append (cadr view) " · Inbox"))
        ((cadr view) (cadr view))
        (else (group-label (car view)))))
(define (view-query view query #:limit [limit 500])
  (mail-store-query (database!) query #:group (car view) #:account (cadr view) #:mailbox (caddr view) #:limit limit))
(define (view-count view query)
  (mail-store-count (database!) query #:group (car view) #:account (cadr view) #:mailbox (caddr view)))
(define (folder-rank box)
  ;; Inbox first, then ordinary folders, then Gmail's labels, All Mail
  ;; last: the order folders are listed and fetched in.
  (let ((b (string-downcase box)))
    (cond ((string=? b "inbox") 0) ((string-suffix? "/all mail" b) 3)
          ((string-prefix? "[" b) 2) (else 1))))
(define (by-rank items name)
  ;; ITEMS in `folder-rank` order of their NAME, keeping their order within one.
  (append-map (lambda (rank) (filter (lambda (item) (= (folder-rank (name item)) rank)) items)) '(0 1 2 3)))
(define (grouped n)
  ;; 64234 as "64,234".
  (let loop ((digits (number->string n)) (out ""))
    (let ((k (string-length digits)))
      (if (<= k 3) (string-append digits out)
          (loop (substring digits 0 (- k 3)) (string-append "," (substring digits (- k 3) k) out))))))
(define (clock-label ms)
  (let* ((c (instant->civil ms (guard (e ((not (task-cancelled-condition? e)) "UTC")) (local-zone))))
         (two (lambda (n) (if (< n 10) (string-append "0" (number->string n)) (number->string n)))))
    (string-append (two (list-ref c 3)) ":" (two (list-ref c 4)))))
(define (mail-link action label . args) (list 'link (target 'mail-control (cons action args)) label))
(define (sender-name m)
  ;; The display name, or the address when there is none.
  (let* ((from (one-line (mail-ref m 'sender ""))) (at (string-index from #\<))
         (name (string-trim (if (and at (> at 0)) (substring from 0 at) from))))
    (if (string=? name "") from name)))
(define (long-date date)
  ;; "Thu 5 Nov 2026, 14:32" in the local zone; the header as sent if it does not parse.
  (let ((instant (mail-date->instant date)))
    (if (not instant) (one-line date)
        (let* ((zone (guard (e ((not (task-cancelled-condition? e)) "UTC")) (local-zone)))
               (c (instant->civil instant zone))
               (two (lambda (n) (if (< n 10) (string-append "0" (number->string n)) (number->string n)))))
          (string-append (list-ref '("Sun" "Mon" "Tue" "Wed" "Thu" "Fri" "Sat") (weekday (instant->days instant zone)))
                         " " (number->string (caddr c)) " "
                         (list-ref '("Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec") (- (cadr c) 1))
                         " " (number->string (car c)) ", " (two (list-ref c 3)) ":" (two (list-ref c 4)))))))


;; Fixed-column widths keep subjects on one visual row and columns aligned.
(define (char-columns c)
  ;; Two for East Asian wide and fullwidth characters and emoji, else one:
  ;; an ellipsis, a dash or a curly quote is one column, not two.
  (let ((n (char->integer c)))
    (if (or (<= #x1100 n #x115F) (<= #x2E80 n #xA4CF) (<= #xAC00 n #xD7A3) (<= #xF900 n #xFAFF)
            (<= #xFE30 n #xFE4F) (<= #xFF00 n #xFF60) (<= #xFFE0 n #xFFE6)
            (<= #x1F300 n #x1FAFF) (<= #x20000 n #x3FFFD))
        2 1)))
(define (mail-columns text)
  (fold (lambda (c n) (+ n (char-columns c))) 0 (string->list text)))
(define (mail-column text width)
  ;; TEXT on one line in WIDTH columns at most, ending in an ellipsis if cut.
  (let ((text (one-line text)))
    (if (<= (mail-columns text) width) text
        (let loop ((chars (string->list text)) (used 0) (out '()))
          (if (or (null? chars) (> (+ used (char-columns (car chars))) (- width 1)))
              (string-append (list->string (reverse out)) "…")
              (loop (cdr chars) (+ used (char-columns (car chars))) (cons (car chars) out)))))))
(define (mail-pad text width)
  (let ((text (mail-column text width))) (string-append text (make-string (max 0 (- width (mail-columns text))) #\space))))

;;; A keyed list above or beside the rich reader: one row per message, a
;;; reply drawn under what it answers, as a Gnus or mu4e summary does.
(define (summary-rows b)
  (let* ((st (listing-get b 'mail-state)) (messages (get st 'messages '()))
         (group (get st 'group 'inbox)) (query (get st 'query ""))
         ;; Counted when the list is made, not each time a row is selected.
         (total (get st 'view-total (length messages))) (unread (get st 'view-unread 0))
         (cached? (get st 'cached? #t))
         (columns (or (get st 'columns) 160))
         (width (max 16 (- (if (get st 'full-width?) columns (exact (floor (* columns 0.38)))) 6)))
         (wide? (>= width 40))
         (sender-width (min 20 (max 10 (quotient width 4))))
         (date-width 10)
         ;; Mark, dot, star and the gaps between columns take five more.
         (subject-width (if wide? (max 8 (- width sender-width date-width 5)) (- width 4))))
    (append
     (list (row #:key "group" #:target (target 'mail-control '(groups))
                (list (list (short (string-append
                                    (view-label (view-of st)) " · "
                                    (if (> total (length messages))
                                        (string-append (grouped (length messages)) " of " (grouped total) " messages")
                                        (string-append (grouped total) (if (= total 1) " message" " messages")))
                                    (if (or (eq? group 'unread) (= unread 0)) "" (string-append " · " (grouped unread) " unread"))
                                    (if (string=? query "") "" (string-append " · search: " (short query 24)))) width) 'mail.section)))
           (row #:key "header-gap" ""))
     (if (null? messages)
         (let ((caught-up? (and (eq? group 'unread) (string=? query "") cached?)))
           (list (row #:key "empty-2" (list (list (cond ((not (string=? query "")) "No messages match this search.")
                                                         (caught-up? "You're caught up.")
                                                         (else "No mail here yet.")) 'mail.unread)))
                 (row #:key "empty-3" (cond ((not (string=? query "")) "Press / to try another search; C-c C-l clears it.")
                                            (caught-up? "Nothing is unread. q goes back to the dashboard.")
                                            (cached? "q goes back to the dashboard of views and folders.")
                                            (else "Configure mail-accounts, then g fetches mail.")))
                  (row #:key "empty-action" #:target (target 'mail-control (if caught-up? '(all) '(dashboard)))
                       (list (list (if caught-up? "Browse all mail →" "Mail dashboard →") 'link)))))
         (map
          (lambda (m)
            (let* ((id (mail-ref m 'id)) (key (number->string id))
                   (unread? (= (mail-ref m 'unread) 1))
                   ;; Selection is the row's background (`summary-layer`): the
                   ;; text keeps saying whether the message is unread.
                   (face (if unread? 'mail.unread 'mail.subject))
                   (tree (mail-ref m 'tree ""))
                   ;; A reply repeating its parent's subject shows only its place.
                   (subject (if (mail-ref m 'tree-subject? #t)
                                (mail-column (mail-ref m 'subject) (max 4 (- subject-width (mail-columns tree))))
                                "")))
              (listing-row b key (target 'mail-message id)
                (append (list (list (if unread? "●" " ") 'mail.status)
                              (list (if (= (mail-ref m 'starred) 1) "★" " ") 'mail.star) " ")
                        (if wide?
                            (list (list (mail-pad (compact-date (mail-ref m 'date)) date-width) 'mail.preview) " "
                                  (list (mail-pad (sender-name m) sender-width) (if unread? 'mail.unread 'mail.preview)) " ")
                            '())
                        (if (string=? tree "") '() (list (list tree 'mail.preview)))
                        (list (list subject face))))))
          messages))
     ;; Sync status takes rows only while it has something to say.
     (if (sync-quiet?) '()
         (list (row #:key "status-gap" "")
               (row #:key "status" #:target (target 'mail-control '(sync-status))
                    (list (list (short %sync-status width) 'comment))))))))

(define (summary-layer d from to)
  (let* ((b (document-buffer d)) (st (and b (listing-get b 'mail-state))) (id (and st (get st 'selected))))
    (if id
        (filter-map (lambda (key) (let ((r (presentation-row-span d key)))
                                   (and r (list (car r) (min (document-length d) (+ 1 (cadr r))) 'mail.selected))))
                    (list (number->string id)))
        '())))

(define-mode mail-summary-mode
  "The mail list: arrows or n/p select a row, RET reads its message.
A message read stays on its row, no longer bold. Mark messages as in
mu4e, then x does it: r archive, d delete, ! read, ? unread, + star,
- unstar; u unmarks, U unmarks all, m marks several for one of those.
a undoes, until mbsync runs. c marks all of the group read. / searches,
G selects a group, g fetches mail and makes the list again, C composes,
R replies. A Maildir message's flags and folder are changed at the
source, as mu4e changes them."
  #:parent 'listing-mode
  #:layer summary-layer
  #:options '((inherit-on-attach . #f) (line-numbers . #f) (eob-marker . "") (cursor-visible . #f))
  #:keys '(("n" mail-next) ("p" mail-previous) ("j" mail-next) ("k" mail-previous)
           ("C-n" mail-next) ("C-p" mail-previous) ("<down>" mail-next) ("<up>" mail-previous) ("RET" mail-read) ("/" mail-search) ("G" mail-groups)
           ("g" mail-sync) ("e" mail-sync-status) ("c" mail-catch-up) ("C" mail-compose) ("D" mail-drafts) ("f" mail-toggle-layout) ("R" mail-reply)
           ("r" mail-mark-archive) ("!" mail-mark-read) ("?" mail-mark-unread) ("+" mail-mark-star) ("-" mail-mark-unstar)
           ("x" mail-execute) ("d" mail-mark-delete) ("S" mail-star) ("A" mail-archive) ("%" mail-mark-pattern) ("T" mail-mark-thread)
           ("a" mail-undo) ("q" mail-dashboard) ("C-c C-l" mail-clear-search) ("C-c C-k" mail-cancel-sync))
  #:normal '(("j" mail-next) ("k" mail-previous) ("n" mail-next) ("p" mail-previous)
             ("C-n" mail-next) ("C-p" mail-previous) ("<down>" mail-next) ("<up>" mail-previous) ("RET" mail-read)
             ("/" mail-search) ("G" mail-groups) ("g r" mail-sync) ("c" mail-catch-up) ("C" mail-compose) ("R" mail-reply)
             ("r" mail-mark-archive) ("!" mail-mark-read) ("?" mail-mark-unread) ("+" mail-mark-star) ("-" mail-mark-unstar)
             ("x" mail-execute) ("d" mail-mark-delete) ("S" mail-star) ("A" mail-archive) ("%" mail-mark-pattern) ("T" mail-mark-thread)
             ("a" mail-undo) ("q" mail-dashboard) ("f" mail-toggle-layout) ("D" mail-drafts)))

(define-mode mail-message-mode
  "Private rich email reader. n/p read adjacent messages; R replies.
The marks of the list work here on the open message, and go on to the
next: r archive, ! read, ? unread, + star, - unstar, u unmark, x does
them. v toggles HTML/plain, TAB folds quoted text, H shows details, s
shows source, b returns to the list and q closes the reader, as mu4e's
q does. Remote content never loads. r archives and d deletes, marked;
x does it, at the source, as in the list."
  #:parent 'rich-mode
  #:options '((inherit-on-attach . #f) (read-only . #t) (line-numbers . #f) (eob-marker . ""))
  #:keys '(("n" mail-next) ("p" mail-previous) ("R" mail-reply) ("c" mail-catch-up) ("C" mail-compose) ("v" mail-toggle-body)
           ("TAB" mail-toggle-quotes) ("H" mail-toggle-details) ("s" mail-source) ("b" mail-back) ("q" mail-close-reader)
           ("r" mail-mark-archive) ("!" mail-mark-read) ("?" mail-mark-unread) ("+" mail-mark-star) ("-" mail-mark-unstar)
           ("u" mail-unmark) ("x" mail-execute) ("d" mail-mark-delete) ("S" mail-star) ("A" mail-archive) ("a" mail-undo)
           ("/" mail-search) ("G" mail-groups) ("e" mail-sync-status) ("f" mail-toggle-layout) ("D" mail-drafts) ("SPC" scroll-up-command))
  #:normal '(("n" mail-next) ("p" mail-previous) ("R" mail-reply) ("v" mail-toggle-body)
             ("TAB" mail-toggle-quotes) ("H" mail-toggle-details) ("s" mail-source) ("b" mail-back) ("q" mail-close-reader)
             ("r" mail-mark-archive) ("!" mail-mark-read) ("?" mail-mark-unread) ("+" mail-mark-star) ("-" mail-mark-unstar)
             ("u" mail-unmark) ("x" mail-execute) ("d" mail-mark-delete) ("S" mail-star) ("A" mail-archive) ("a" mail-undo)
             ("f" mail-toggle-layout) ("D" mail-drafts)))

(define (plain-rich text quotes?)
  ;; Literal plain text, not Markdown. Consecutive quoted lines fold as a unit.
  (let loop ((lines (string-split (safe-text (string-join (string-split text "\r\n") "\n")) "\n")) (blocks '()))
    (cond ((null? lines) (reverse blocks))
          ((string=? (string-trim (car lines)) "") (loop (cdr lines) blocks))
          ((string-prefix? ">" (car lines))
           (let* ((quoted (take-while (lambda (l) (or (string-prefix? ">" l) (string=? l ""))) lines))
                  (body (map (lambda (l) (if (string-prefix? ">" l) (string-trim-left (substring l 1 (string-length l))) l)) quoted)))
             (loop (drop lines (length quoted))
                   (cons (if quotes? (cons 'quote (plain-rich (string-join body "\n") #t))
                             (list 'paragraph (mail-link 'quotes (string-append "▸ Show quoted text · " (number->string (length quoted)) " lines")))) blocks))))
          (else
           (let ((paragraph (take-while (lambda (l) (and (not (string=? (string-trim l) "")) (not (string-prefix? ">" l)))) lines)))
             (loop (drop lines (length paragraph))
                   (cons (cons 'paragraph (mail-append-map (lambda (l i) (append (if (= i 0) '() (list '(hard-break))) (list l))) paragraph (iota (length paragraph)))) blocks)))))))

(define (reader-tree tree)
  ;; The standalone HTML parser returns URL strings, not editor objects.
  (cond ((string? tree) (safe-text tree))
        ((not (pair? tree)) tree)
        ((and (eq? (car tree) 'link) (string? (cadr tree)))
         (cons 'link (cons (target 'url (cadr tree)) (map reader-tree (cddr tree)))))
        (else (map reader-tree tree))))

(define (parsed-message s m)
  (let ((st (mail-state s)) (raw (mail-ref m 'raw)) (id (mail-ref m 'id)))
    (if (and (equal? id (get st 'parsed-id)) (equal? raw (get st 'parsed-raw)))
        (get st 'parsed)
        (let ((parsed (mail-parse raw)))
          (put! st 'parsed-id id) (put! st 'parsed-raw raw) (put! st 'parsed parsed)
          (put! st 'html-tree #f) parsed))))
(define (cached-html s html)
  (let ((st (mail-state s)))
    (or (get st 'html-tree)
        (let ((tree (reader-tree (mail-html->rich html)))) (put! st 'html-tree tree) tree))))

(define (message-blocks s m)
  (let* ((st (mail-state s)) (parsed (parsed-message s m))
         (html (mail-html parsed)) (text (mail-text parsed))
         (html? (and html (case (get st 'body-view 'auto)
                            ((plain) #f) ((html) #t) (else (or (option #f 'mail-prefer-html) (not text))))))
         (attachments (mail-attachments parsed)) (id (mail-ref m 'id))
         (details? (get st 'details?))
         ;; The list draws the conversation; details repeat it for a reader
         ;; shown alone, and include what the list's group or search leaves out.
         (thread (if details? (mail-thread-members (mail-store-query (database!) "" #:group 'all #:limit 4000) m) '())))
    (append
     ;; Two rows under the subject, then the message: the body is what the pane is for.
     (list
      (list 'heading 1 (one-line (mail-ref m 'subject)))
      (list 'paragraph (list 'strong (one-line (mail-ref m 'sender))) "  ·  " (long-date (mail-ref m 'date))
            (if (= (mail-ref m 'starred) 1) "  ·  ★" "")
            '(hard-break)
            (mail-link 'details (string-append (if details? "▾ to " "▸ to ") (short (mail-ref m 'recipients) 72)))))
     (if details?
         (list (list 'paragraph
                     (list 'strong "Account  ") (one-line (mail-ref m 'account)) '(hard-break)
                     (list 'strong "Mailbox  ") (one-line (string-join (mail-store-copy-mailboxes (database!) id) ", ")) '(hard-break)
                     (list 'strong "To  ") (one-line (mail-header parsed "to")) '(hard-break)
                     (list 'strong "Cc  ") (one-line (mail-header parsed "cc" "—")) '(hard-break)
                     (list 'strong "Reply-To  ") (one-line (mail-header parsed "reply-to" "From address (no override)")) '(hard-break)
                     (list 'strong "Message-ID  ") (one-line (mail-header parsed "message-id" "—")))) '())
     (if (> (length thread) 1)
         (list (cons 'paragraph
                     (mail-append-map
                      (lambda (item i)
                        (let ((label (string-append (if (= (mail-ref item 'unread) 1) "● " "")
                                                    (mail-ref item 'tree "") (sender-name item)
                                                    " · " (compact-date (mail-ref item 'date)))))
                          (append (if (= i 0) '() (list '(hard-break)))
                                  (list (if (= id (mail-ref item 'id)) (list 'strong label)
                                            (mail-link 'thread label (mail-ref item 'id)))))))
                      (mail-thread-tree (reverse thread)) (iota (length thread)))))
         '())
     (if (pair? (mail-ref parsed 'errors '())) (list '(paragraph "Some MIME parts could not be decoded. Intact parts are shown; Source is available.")) '())
     (guard (e ((not (task-cancelled-condition? e)) (append (list '(paragraph "Rich rendering reached a safety limit. Plain text or Source remains available."))
                           (if text (plain-rich text #f) '()))))
       (cond (html? (cached-html s html))
             (text (plain-rich text (get st 'quotes?)))
             (html (cached-html s html))
             (else (list '(paragraph "This message has no displayable text part.")))))
     (if (null? attachments) '()
         (append (list '(rule) (list 'heading 3 (string-append "Attachments · " (number->string (length attachments)))))
                 (map (lambda (a i)
                        (list 'paragraph (mail-link 'attachment (string-append "↓  " (one-line (mail-ref a 'name "attachment"))) id i)
                              "   " (one-line (mail-ref a 'type "application/octet-stream"))
                              " · " (number->string (bytevector-length (mail-ref a 'bytes))) " bytes")) attachments (iota (length attachments)))))
     ;; What to do with a message comes after reading it.
     (list '(rule)
           (list 'paragraph (mail-link 'reply "Reply" id)
                 "     " (mail-link 'archive "Archive" id)
                 "     " (mail-link 'delete "Delete" id)
                 "     " (mail-link 'star (if (= (mail-ref m 'starred) 1) "Unstar" "Star") id)
                 "     " (mail-link 'source "Source" id)
                 "     " (mail-link 'back "← Back to messages")))
     (if html? (list (list 'paragraph (list 'emph "HTML view · remote images blocked · v shows plain text"))) '()))))

(define (empty-reader-blocks s)
  (let ((st (mail-state s)))
    (if (get st 'cached? #t)
        (list (list 'heading 1 (if (and (eq? (get st 'group) 'unread) (string=? (get st 'query "") ""))
                                  "You're caught up." "No messages in this view."))
              (list 'paragraph (mail-link 'all "Browse all mail →"))
              (list 'paragraph (mail-link 'dashboard "Views, accounts and folders →"))
              (list 'paragraph (mail-link 'sync-status "Sync status →")))
        (list '(heading 1 "No mail yet")
              '(paragraph "Set mail-accounts in your Scheme configuration, then g fetches mail. See doc/mail.org for examples. Nothing is fetched until you ask, and nothing is sent without confirmation.")))))

(define (reader! s)
  (let* ((st (mail-state s)) (b (reader-buffer! st))
         ;; The displayed reader has its own identity, even when opening from
         ;; Unread removes that message from the summary during this refresh.
         (m (let ((id (or (get st 'reader-id) (get st 'selected))))
              (and id (mail-store-message (database!) id))))
         (id (and m (mail-ref m 'id)))
         (same? (equal? id (get (buffer-state b) 'rendered-id)))
         (places (filter-map (lambda (v)
                               (and (document=? (view-document v) (buffer-document b))
                                    (list v (cadr (list-ref (view-ranges v) (view-primary v))) (view-scroll v))))
                             (let ((v (get st 'reader-view)))
                                (if (and v (not (memq v (session-panes s))))
                                    (cons v (session-panes s)) (session-panes s))))))
    (rich-present! b (if m (message-blocks s m) (empty-reader-blocks s)))
    ;; Generated rich rows have no source anchors. Rebuilding headers must not
    ;; drag a reader's caret/scroll to the final replacement row.
    (for-each (lambda (place)
                (let* ((v (car place)) (d (buffer-document b)) (len (document-length d))
                       (point (if same? (line-start d (min (cadr place) len)) 0))
                       (scroll (if same? (line-start d (min (caddr place) len)) 0)))
                  (view-set-ranges! v (list (list point point)) 0) (view-set-scroll! v scroll))) places)
    (put! (buffer-state b) 'rendered-id id)
    (put! st 'reader-id id)
    b))

(define (reader-buffer! st)
  ;; The reader's buffer, made empty the first time: a list opens alone.
  (or (get st 'reader)
      (let ((b (make-rich-buffer! (mail-buffer-name st "*mail reader*") #:mode 'mail-message-mode))) (put! st 'reader b) b)))
(define (refresh! s #:reader? [render-reader? #t])
  ;; The list is what its group and search found when it was last made
  ;; (`listed` unset), as a mu4e or Gnus summary is: a message read,
  ;; starred or marked since stays on its row, shown as it now is, until
  ;; the list is made again. What the query newly finds joins it.
  (let* ((st (mail-state s)) (view (view-of st)) (query (get st 'query ""))
         (found (view-query view query))
         (listed (get st 'listed))
         (rows (if (not listed) (begin (set! %kept (make-hash-table)) found)
                   (let ((fresh (make-hash-table)))
                     (for-each (lambda (m) (hash-table-set! fresh (mail-ref m 'id) #t)) found)
                     (let ((kept (filter-map (lambda (id)
                                               (and (not (hash-table-ref/default fresh id #f))
                                                    (or (hash-table-ref/default %kept id #f)
                                                        (let ((m (mail-store-message (database!) id #:raw? #f)))
                                                          (when m (hash-table-set! %kept id m))
                                                          m))))
                                             listed)))
                       (if (null? kept) found
                           (sort (append kept found)
                                 (lambda (a b)
                                   (let ((ta (mail-ref a 'sent-at 0)) (tb (mail-ref b 'sent-at 0)))
                                     (if (= ta tb) (> (mail-ref a 'id) (mail-ref b 'id)) (> ta tb))))))))))
         ;; Conversations by their newest message; inside one, a tree of replies.
         (groups (mail-thread-groups rows))
         (messages (mail-append-map mail-thread-tree groups))
         (id (get st 'selected)))
    (put! st 'listed (map (lambda (m) (mail-ref m 'id)) rows))
    (put! st 'messages messages)
    ;; A folder's list leaves out a second delivery of a message, so its
    ;; length does not say whether the limit was reached: count.
    (put! st 'view-total (max (length messages) (view-count view query)))
    (put! st 'threads (let ((threads (make-hash-table)))
                        (for-each (lambda (group)
                                    (let ((ids (map (lambda (m) (mail-ref m 'id)) group)))
                                      (for-each (lambda (id) (hash-table-set! threads id ids)) ids)))
                                  groups)
                        threads))
    (put! st 'view-unread (if (eq? (car view) 'unread) 0
                              (view-count view (string-append query " is:unread"))))
    (put! st 'cached? (or (pair? messages) (> (mail-ref (mail-store-counts (database!)) 'total) 0)))
    (unless (find (lambda (m) (equal? (mail-ref m 'id) id)) messages)
      (put! st 'selected (and (pair? messages) (mail-ref (car messages) 'id))))
    (let ((b (make-listing-buffer! (mail-buffer-name st "*mail summary*") 'mail-summary-mode summary-rows #:state (list (cons 'mail-state st)))))
      (put! st 'summary b))
    ;; The reader is made only while it is shown: a list opens alone,
    ;; and RET opens a message.
    (when (and render-reader? (get st 'reader-id) (not (get st 'reader-closed?))) (reader! s))))

(define (mail-single-pane? s)
  (if (eq? (option #f 'mail-reader-position) 'bottom)
      (< (or (sget s 'viewport-rows) 50) 36)
      (narrow? s)))
(define (mail-layout-width! s)
  (let ((st (mail-state s)))
    (put! st 'columns (or (sget s 'viewport-columns) 160))
    (put! st 'full-width? (or (eq? (option #f 'mail-reader-position) 'bottom)
                              (get st 'maximized?) (get st 'reader-closed?) (mail-single-pane? s)))))
(define (arrange-mail! s)
  ;; Reuse the views: orientation changes must not reset point/scroll or
  ;; confuse the selected row with the independently opened message.
  (let* ((st (mail-state s)) (position (option #f 'mail-reader-position))
         ;; A reader closed (q) leaves the list alone until RET opens one.
         (reader? (and (eq? (buffer-mode (current-buffer s)) 'mail-message-mode) (not (get st 'reader-closed?))))
         (single? (or (get st 'maximized?) (get st 'reader-closed?) (mail-single-pane? s))))
    (define (view-for b key)
      (or (find (lambda (v) (document=? (view-document v) (buffer-document b))) (session-panes s))
          (let ((v (get st key))) (and v (document=? (view-document v) (buffer-document b)) v))
          (make-view (buffer-document b) "user")))
    (let ((summary (view-for (get st 'summary) 'summary-view))
          (reader (view-for (reader-buffer! st) 'reader-view)))
      (put! st 'summary-view summary) (put! st 'reader-view reader)
      (put! st 'layout-position position)
      (mail-layout-width! s)
      (set-session-panes! s (if single? (list (if reader? reader summary)) (list summary reader))
                          (if (and reader? (not single?)) 1 0))
      (unless single?
        (set-session-tree! s (if (eq? position 'bottom)
                                '(split below ((0.4 . 0) (0.6 . 1)))
                                '(split right ((0.38 . 0) (0.62 . 1)))))))))
(define (workspace! s)
  (let ((st (mail-state s)))
    (unless (get st 'before)
      (put! st 'before (list (session-panes s) (session-tree s) (session-focus s))))
    ;; The list alone, as mu4e's headers and Gnus's summary open: the
    ;; reader opens with RET, beside or below it.
    (put! st 'maximized? #f) (put! st 'reader-closed? #t)
    (mail-layout-width! s)
    (put! st 'listed #f)
    (refresh! s) (arrange-mail! s) (sset! s 'focus 0)
    (let ((id (get st 'selected))) (when id (listing-goto! s (get st 'summary) (number->string id))))))

(add-hook! 'viewport-changed 'mail-layout
  (lambda (s columns rows)
    (let ((b (current-buffer s)) (st (sget s 'mail)))
      (when (and st b (memq (buffer-mode b) '(mail-summary-mode mail-message-mode)))
        (arrange-mail! s) (refresh! s))
      (when (and st b (eq? (buffer-mode b) 'mail-dashboard-mode))
        (put! st 'columns (or columns 100)) (listing-redisplay! b)))))
(add-hook! 'operation-ended 'mail-reader-position
  (lambda (s op)
    (let ((b (current-buffer s)) (st (sget s 'mail)))
      (when (and st b (memq (buffer-mode b) '(mail-summary-mode mail-message-mode))
                 (not (eq? (get st 'layout-position) (option #f 'mail-reader-position))))
        (arrange-mail! s) (listing-redisplay! (get st 'summary))))))
;; Inherited listing commands (mark/unmark, paging, buffer ends) move
;; point too. With no caret, the highlighted row must stay authoritative.
(add-hook! 'operation-ended 'mail-row-selection
  (lambda (s op)
    (let ((b (current-buffer s)) (st (sget s 'mail)))
      (when (and st b (eq? (buffer-mode b) 'mail-summary-mode) (not (sget s 'transient)))
        (let ((messages (get st 'messages '())) (at (row-id s)))
          (when (pair? messages)
            (let* ((first-id (mail-ref (car messages) 'id))
                   (first-span (presentation-row-span (doc s) (number->string first-id)))
                   (id (or at (if (and first-span (< (point s) (car first-span))) first-id
                                  (mail-ref (car (reverse messages)) 'id)))))
              ;; The highlight is drawn from `selected`: nothing to make again.
              (put! st 'selected id)
              (unless at (listing-goto! s b (number->string id))))))))))

(register-mode-line-segment! 'mail-context
  (lambda (b)
    (case (buffer-mode b)
      ((mail-dashboard-mode) "RET open · i u a views · / search · g fetch · C compose · q quit")
      ((mail-summary-mode) "RET read · r d ! ? + mark · % T several · x do · c all read · q dashboard")
      ((mail-drafts-mode) "RET open · d flag · x delete · C compose · q dashboard")
      ((mail-message-mode) "n/p next · R reply · r archive · x do · b back")
      ((mail-compose-mode)
       (let ((st (buffer-state b)))
         (cond ((get st 'uncertain?) "DELIVERY UNCERTAIN · C-c C-r resolve")
               ((get st 'sending?) "Sending…") ((get st 'sent?) "Accepted by SMTP")
               ((get st 'save-error?) "DRAFT SAVE FAILED · C-c C-d retry")
               ((not (equal? (get st 'saved-revision) (document-revision (buffer-document b)))) "Saving draft…")
               (else "Autosaved · C-c C-c send · C-c C-d later · C-c C-k discard"))))
      (else #f))))

(define-command (mail s n)
  "Open mail at its dashboard: views, then each account and its folders.
RET on one lists its messages; RET on a message opens it in a private
rich reader below or beside the list. Set `mail-accounts` in your Scheme
configuration; see doc/mail.org for examples."
  (database!) (show-dashboard! s))

(define (open-view! s view #:query [query ""])
  ;; Every way into a list comes here, from the dashboard, G, a search
  ;; or M-x from any buffer: the list above the reader, made anew.
  (let ((st (mail-state s)))
    (put! st 'group (car view)) (put! st 'account (cadr view)) (put! st 'mailbox (caddr view))
    (put! st 'query query) (put! st 'reader-id #f) (put! st 'selected #f)
    (workspace! s)))


(include "editor-dashboard.scm")
(include "editor-marks.scm")
(include "editor-sync.scm")
(include "editor-compose.scm")
