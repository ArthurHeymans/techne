;;; Sync is explicit, asynchronous and read-only. No expunge or remote flag writes.
(define (maildir-account-folders account)
  ;; The (MAILBOX . PATH) folders of a Maildir account. With a mailbox
  ;; named, its path is that one mailbox. Else every Maildir at and under
  ;; the path is one, named by its place there (Inbox, [Gmail]/All Mail):
  ;; those of `folders` if given, and none of `skip`.
  ;; A path that is missing, or holds no Maildir, is an error, not an
  ;; account with no folders: a sync removes from the cache the folders
  ;; an account no longer has, and a disk not mounted or a typo must not
  ;; empty it.
  (let ((root (mail-ref account 'path)) (box (mail-ref account 'mailbox))
        (only (mail-ref account 'folders)) (skip (mail-ref account 'skip '())))
    (unless (string? root) (error "A Maildir account needs a path"))
    (if box (begin (maildir-check-root root) (list (cons box root)))
        (let ((all (account-maildirs account)))
          (when (null? all) (error "No Maildir at or under the account’s path" root))
          (filter (lambda (folder)
                    (and (not (member (car folder) skip))
                         (or (not (pair? only)) (member (car folder) only))))
                  all)))))
(define (issue! id box phase remedy)
  (set! %sync-issues (append %sync-issues (list (list (cons 'account id) (cons 'mailbox box)
                                                      (cons 'phase phase) (cons 'remedy remedy))))))
(define (sync-folder! id box path notify)
  ;; One folder of a Maildir account.
  (let ((skipped 0) (large 0))
    (notify 'maildir box 0)
    (mail-store-import-maildir! (database!) id box path
      #:notify (lambda (n) (notify 'cache box n))
      ;; A message over the size limit is left out by design, every sync
      ;; again: said so, but not a failure of the sync.
      #:on-error (lambda (key e)
                   (if (and (error-object? e) (string-contains (error-object-message e) "exceeds 16 MiB"))
                       (set! large (+ large 1))
                       (set! skipped (+ skipped 1))))
      ;; A message whose file is gone, moved or deleted by mbsync or by
      ;; hand, goes from the cache too, as mu's index forgets it.
      #:remove-missing (lambda (n) (set! %sync-removed (+ %sync-removed n))))
    (when (> large 0) (set! %sync-large (append %sync-large (list (list id box large)))))
    (when (> skipped 0)
      (issue! id box "Read Maildir"
              (string-append (number->string skipped)
                             " unreadable or malformed source(s) skipped. Other messages were indexed; source files are unchanged. Check file permissions, then retry explicitly.")))))
(define (sync-imap! account id notify)
  ;; Every mailbox of an IMAP account, over one connection.
  (notify 'credentials "" 0)
  (let ((password (secret account 'imap)))
    (notify 'connect "" 0)
    (let* ((security (mail-ref account 'imap-security 'implicit-tls))
           (port (mail-ref account 'port (if (eq? security 'starttls) 143 993)))
           (connection (imap-connect (mail-ref account 'host) port (mail-ref account 'user) password #:security security)))
      (dynamic-wind
        (lambda () #f)
        (lambda ()
          (for-each
           (lambda (box)
             (notify 'select box 0)
              (let* ((selected (imap-select! connection box)) (validity (mail-ref selected 'uidvalidity))
                     (db (database!)) (since (mail-store-prepare-imap! db id box validity)) (large 0))
                (notify 'fetch box 0)
                (dynamic-wind
                  (lambda () #f)
                  (lambda ()
                    (imap-for-each-message connection
                      (lambda (m)
                        (notify 'cache box 0)
                        (mail-store-import! db id box
                                            (string-append (number->string validity) ":" (number->string (mail-ref m 'uid)))
                                            (mail-ref m 'raw) (mail-ref m 'flags '()))
                        (notify 'fetch box 1)) since #:max-bytes 16777216
                      #:on-oversized (lambda (uid)
                                       (mail-store-skip-imap! db id box validity uid)
                                       (set! large (+ large 1)))))
                  (lambda ()
                    (when (> large 0) (set! %sync-large (append %sync-large (list (list id box large)))))))))
           (by-rank (mail-ref account 'mailboxes '("INBOX")) (lambda (box) box)))
          ;; A Gmail message fetched from INBOX and from All Mail is one.
          (mail-store-dedupe! (database!) id))
        (lambda () (imap-close connection))))))
(define (account-id account)
  (guard (e ((not (task-cancelled-condition? e)) "invalid account"))
    (let ((value (mail-ref account 'id #f))) (if (string? value) value "invalid account"))))
(define (sync-jobs accounts listed)
  ;; What a sync does, in order, as (ACCOUNT ID BOX PATH): a Maildir
  ;; folder, or an IMAP account (BOX and PATH #f), all its mailboxes over
  ;; one connection. Every account's Inbox is read first and All Mail
  ;; last, so that each account's new mail comes in soon, not only after
  ;; the whole of the first. An account that cannot be read is reported.
  ;; LISTED gets the folders of each account whose folders are known.
  (by-rank
   (append-map
    (lambda (account)
      (let ((id (account-id account)))
        (guard (e ((not (task-cancelled-condition? e))
                   (issue! id "" (phase-label 'maildir) (phase-remedy 'maildir)) '()))
          (cond ((not (string? (mail-ref account 'id #f)))
                 (issue! id "" (phase-label 'configuration) "Give the account a string id.") '())
                ((eq? (mail-ref account 'kind) 'maildir)
                 (let ((folders (maildir-account-folders account)))
                   (hash-table-set! listed id (map car folders))
                   (map (lambda (folder) (list account id (car folder) (cdr folder))) folders)))
                ((eq? (mail-ref account 'kind) 'imap)
                 (hash-table-set! listed id (mail-ref account 'mailboxes '("INBOX")))
                 (list (list account id #f #f)))
                (else (issue! id "" (phase-label 'configuration) "Mail account kind must be imap or maildir.") '())))))
    accounts)
   (lambda (job) (or (caddr job) "inbox"))))
(define (reconcile! accounts listed)
  ;; The cache as the configuration says, as mu's index is made as its
  ;; Maildirs are: an account no longer configured goes, and a folder an
  ;; account no longer reads (skip, folders, mailboxes). Only at a sync,
  ;; which needs accounts configured: not before a configuration is
  ;; loaded. An account whose folders could not be listed keeps them, and
  ;; while an account is configured wrongly no other one goes.
  (let* ((db (database!)) (folders (mail-store-folders db))
         (ids (map account-id accounts))
         (whole? (every (lambda (a) (guard (e ((not (task-cancelled-condition? e)) #f)) (string? (mail-ref a 'id #f))))
                        accounts))
         (gone-accounts (if whole?
                            (delete-duplicates (filter-map (lambda (f) (let ((id (mail-ref f 'account))) (and (not (member id ids)) id)))
                                                           folders))
                            '()))
         (gone-folders (filter (lambda (f)
                                 (let ((names (hash-table-ref/default listed (mail-ref f 'account) #f)))
                                   (and names (not (member (mail-ref f 'mailbox) names)))))
                               folders)))
    (for-each (lambda (id)
                (set! %sync-removed (+ %sync-removed (mail-store-forget! db id)))
                (hash-table-delete! %account-status id))
              gone-accounts)
    (for-each (lambda (f)
                (set! %sync-removed (+ %sync-removed (mail-store-forget! db (mail-ref f 'account) #:mailbox (mail-ref f 'mailbox)))))
              gone-folders)))
(define (redisplay-mail! s #:reader? [reader? #t])
  ;; What mail shows made again: the dashboard and the list, if made.
  (let ((st (mail-state s)))
    (when (get st 'dashboard) (dashboard! s))
    (when (get st 'summary) (refresh! s #:reader? reader?))))
(define (phase-label phase)
  (case phase ((credentials) "Credentials") ((connect) "Connect / authenticate") ((select) "Select mailbox")
        ((fetch) "Fetch new messages") ((maildir) "Read Maildir") ((cache) "Cache message") (else "Configuration")))
(define (phase-remedy phase)
  (case phase ((credentials) "Check secret-sources, mail-credential-provider and your secret manager; retry explicitly.")
        ((connect) "Check host, TLS port/certificates and app-password authentication; no insecure fallback exists.")
        ((select) "Check the configured mailbox wire name and account permissions.")
        ((fetch) "Check server connectivity and message limits; g resumes after cached UIDs.")
        ((maildir) "Check that the Maildir path exists and cur/new files are readable; retry after concurrent moves.")
        ((cache) "Check cache permissions/free space and the 16 MiB MIME limit; already-cached messages are safe.")
        (else "Check the account alist in mail-accounts; see doc/mail.org.")))
(define-command (mail-sync s n)
  "Fetch configured IMAP or Maildir accounts into the local cache.
Runs in a task. IMAP uses BODY.PEEK; source flags and messages stay untouched.
The cache is then as `mail-accounts' says: an account no longer
configured, a folder no longer read and a Maildir message whose file is
gone are removed from it, with their local state; drafts stay."
  (cond (%sync-task (message! s "Mail sync is already running"))
        ((not (list? (option #f 'mail-accounts))) (error "mail-accounts must be a list of account alists"))
        ((null? (option #f (quote mail-accounts))) (message! s "No mail accounts. Set mail-accounts; see doc/mail.org."))
        (else
         (database!)
         (set! %sync-imported 0) (set! %sync-removed 0) (set! %sync-issues '()) (set! %sync-large '())
         (set! %sync-status "Syncing… · C-c C-k cancel · e details")
         (let ((accounts (configured-accounts)))
           (for-each (lambda (a) (hash-table-set! %account-status (account-id a) "waiting to fetch")) accounts)
           ;; Asking for mail makes the list again, as g does in a summary.
           (put! (mail-state s) 'listed #f)
           (redisplay-mail! s #:reader? #f)
           (set! %sync-task
            (spawn
             (lambda ()
               (let* ((listed (make-hash-table)) (jobs (sync-jobs accounts listed)) (painted 0)
                      (new (make-hash-table)) (remaining (make-hash-table))
                      (issues (lambda (id) (length (filter (lambda (i) (equal? (mail-ref i 'account) id)) %sync-issues))))
                      (done (lambda (id)
                              (let ((n (hash-table-ref/default new id 0))
                                    (large (fold + 0 (map caddr (filter (lambda (l) (equal? (car l) id)) %sync-large)))))
                                (string-append (if (> (issues id) 0) "incomplete · e details · " "synced ")
                                               (clock-label (current-milliseconds))
                                               (if (> n 0) (string-append " · " (grouped n) " new") "")
                                               (if (> large 0) (string-append " · " (grouped large) " too large") ""))))))
                 (for-each (lambda (job) (hash-table-update!/default remaining (cadr job) (lambda (n) (+ n 1)) 0)) jobs)
                 ;; An account with nothing to do, as one that cannot be read, is done.
                 (for-each (lambda (a) (let ((id (account-id a)))
                                         (unless (hash-table-ref/default remaining id #f)
                                           (hash-table-set! %account-status id (done id)))))
                           accounts)
                 (for-each
                  (lambda (job)
                    (let ((account (car job)) (id (cadr job)) (phase 'configuration) (box (or (caddr job) "")))
                      (guard (e ((not (task-cancelled-condition? e)) (issue! id box (phase-label phase) (phase-remedy phase))))
                        (let ((notify
                               (lambda (next-phase mailbox count)
                                 (set! phase next-phase) (set! box (one-line mailbox))
                                 (set! %sync-imported (+ %sync-imported count))
                                 (hash-table-update!/default new id (lambda (n) (+ n count)) 0)
                                 (hash-table-set! %account-status id
                                                  (string-append "fetching " (if (string=? box "") "" (string-append box " "))
                                                                 "· " (grouped (hash-table-ref/default new id 0)) " new"))
                                 (set! %sync-status (string-append (one-line id) " · " (phase-label phase) " · "
                                                                  (grouped %sync-imported) " cached · C-c C-k cancel"))
                                 (when (> (- (current-milliseconds) painted) 750)
                                   (set! painted (current-milliseconds)) (redisplay-mail! s #:reader? #f)))))
                          (if (cadddr job) (sync-folder! id box (cadddr job) notify) (sync-imap! account id notify))))
                      (hash-table-update!/default remaining id (lambda (n) (- n 1)) 1)
                      (hash-table-set! %account-status id
                                       (if (> (hash-table-ref/default remaining id 0) 0)
                                           (string-append "waiting · " (grouped (hash-table-ref/default new id 0)) " new so far")
                                           (done id)))))
                  jobs)
                 (guard (e ((not (task-cancelled-condition? e))
                            (issue! "cache" "" (phase-label 'cache) (phase-remedy 'cache))))
                   (reconcile! accounts listed)))
               (set! %sync-status (string-append (if (null? %sync-issues) "Up to date" "Sync incomplete")
                                                " · " (grouped %sync-imported) " processed"
                                                (if (> %sync-removed 0)
                                                    (string-append " · " (grouped %sync-removed) " gone from the cache")
                                                    "")
                                                (let ((large (fold + 0 (map caddr %sync-large))))
                                                  (if (> large 0) (string-append " · " (grouped large) " over 16 MiB not cached") ""))
                                                (if (null? %sync-issues) " · sources unchanged" " · e details / recovery")))
               (set! %sync-task #f) (forget-contacts!) (redisplay-mail! s) (message! s %sync-status))))))))

(define-command (mail-sync-status s n)
  "Inspect sanitized mail-sync progress and recovery.
Show account/phase progress and partial success.
Arbitrary server text, secret-provider errors and credentials are never logged."
  (let ((b (make-rich-buffer! "*mail sync*" #:mode 'mail-info-mode)))
    (rich-present! b
     (append (list '(heading 1 "Mail sync") (list 'paragraph %sync-status)
                   (list 'paragraph (number->string %sync-imported) " messages processed. Existing cached mail and drafts remain available."))
             (if %sync-task (list (list 'paragraph (mail-link 'cancel-sync "Cancel sync (C-c C-k)"))) '())
             (append-map (lambda (issue)
                           (list (list 'heading 2 (string-append (one-line (mail-ref issue 'account)) " / " (one-line (mail-ref issue 'mailbox))))
                                 (list 'paragraph (list 'strong (mail-ref issue 'phase)) " failed. " (mail-ref issue 'remedy)))) %sync-issues)
             (if (null? %sync-large) '()
                 (list '(heading 2 "Not cached: larger than 16 MiB")
                       (cons 'paragraph
                             (mail-append-map (lambda (l i)
                                                (append (if (= i 0) '() (list '(hard-break)))
                                                        (list (string-append (one-line (car l)) " / " (one-line (cadr l)) ": " (grouped (caddr l))
                                                                             (if (= (caddr l) 1) " message" " messages")))))
                                              %sync-large (iota (length %sync-large))))
                       '(paragraph "A message over 16 MiB, mostly its attachments, is not read: it is not listed or searched here. Its file is unchanged; mu4e or another reader opens it.")))
             (list '(paragraph "No arbitrary server or credential-provider text is retained. Local state is separate from source flags; nothing is expunged, moved or deleted on the source.")
                   (list 'paragraph (mail-link 'back "← Back")))))
    (show-aside! s b)))

(define-command (mail-cancel-sync s n)
  "Cancel the current mail sync; already-cached messages stay usable."
  (if %sync-task
      (begin (task-cancel %sync-task) (set! %sync-task #f)
             (set! %sync-status "Sync cancelled · cached messages kept")
             (for-each (lambda (id) (let ((status (hash-table-ref/default %account-status id "")))
                                      (when (or (string-prefix? "fetching" status) (string-prefix? "waiting" status))
                                        (hash-table-set! %account-status id "cancelled · g fetches again"))))
                       (hash-table-keys %account-status))
             (redisplay-mail! s) (message! s "Mail sync cancelled"))
      (message! s "No mail sync is running")))

