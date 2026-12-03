;;; Archive and delete, at the source, as mu4e's refile and trash. A
;;; Maildir message is renamed only: given the T flag, which mbsync
;;; expunges, or moved to another folder of its account; mbsync carries
;;; it to the server. Undone (a) by renaming back, until mbsync runs.
(define (account-maildirs account)
  ;; Every folder of a Maildir account on disk, skipped ones too, as
  ;; (NAME . PATH): where archive and trash may go.
  (let ((root (mail-ref account 'path)))
    (if (not (string? root)) '()
        (map (lambda (f) (cons (if (string=? (car f) "") "INBOX" (car f)) (cdr f)))
             (maildir-folders root)))))

(define (folder-named folders name)
  (find (lambda (f) (string=? (car f) name)) folders))
(define (trash-folder account folders)
  ;; The folder delete moves to: the account's trash, else one named as
  ;; trash usually is.
  (let ((named (mail-ref account 'trash)))
    (if named (or (folder-named folders named) (error "The account's trash folder is not there" named))
        (find (lambda (f) (member (string-downcase (car f)) '("trash" "deleted items" "deleted messages" "[gmail]/trash" "[gmail]/bin")))
              folders))))
(define (dispose! ids how #:more? [more? #f])
  ;; Publish undo entries as moves complete, even if a later move fails.
  (let ((db (database!)) (done 0) (more? more?))
    (define (completed! entries)
      (remember! entries #:more? more?) (set! more? #t) (set! done (+ done 1)))
    (for-each
     (lambda (id)
       (let* ((m (or (mail-store-message db id #:raw? #f) (error "No such message" id)))
              (account (account-by-id (mail-ref m 'account)))
              (file? (not (string=? (mail-ref m 'source-path "") "")))
              (copies (mail-store-copies db (list id)))
              (inbox (map car (filter (lambda (r) (string=? (string-downcase (caddr r)) "inbox")) copies))))
         (define (trash! ids)
            ;; T for explicit Inbox-label removal, or cache-only hiding.
            (mail-store-state! db ids 'trashed #t #:copies? #f
              #:on-change completed!))
          (define (move! folder)
            (unless (string=? (mail-ref m 'mailbox) (car folder))
              (let ((back (mail-store-move! db id (car folder) (cdr folder) #:undo? #t)))
                (when back (completed! (list (list id 'move back)))))))
         (hash-table-delete! %kept id)
         (cond
          ;; Kept here only (an IMAP account, or not from a file): hidden here.
          ((not file?) (trash! (if (eq? how 'archive) (if (pair? inbox) inbox (list id)) (map car copies))))
          ((not account) (error "This message's account is no longer configured" (mail-ref m 'account)))
          (else
           (let ((folders (account-maildirs account)))
             (case how
               ((archive)
                (let ((named (mail-ref account 'archive)))
                  (cond (named (move! (or (folder-named folders named) (error "The account's archive folder is not there" named))))
                        ;; Gmail keeps everything in All Mail: archiving is
                        ;; leaving the Inbox, which drops its Inbox label.
                        ((eq? (mail-ref account 'archive-inbox-label?) #t)
                          (unless (any (lambda (r)
                                         (and (string-ci=? (caddr r) "[Gmail]/All Mail")
                                              (not (string=? (list-ref r 4) ""))
                                              (file-exists? (list-ref r 4)))) copies)
                            (error "Inbox-label archive requires a cached Gmail All Mail copy on disk"))
                          (trash! inbox))
                        (else (error "Set archive, the folder archiving moves mail to, for this account" (mail-ref account 'id))))))
               (else
                 (let ((trash (trash-folder account folders)))
                   (unless trash (error "Set trash to an existing Maildir folder; Delete does not expunge messages"))
                   (move! trash)))))))))
     ids)
    done))
(define (dispose-now! s how)
  (let ((done (dispose! (affected-ids s) how)))
    (put! (mail-state s) 'listed #f)
    (refresh! s)
    (message! s (string-append (grouped done) (if (= done 1) " message " " messages ")
                               (if (eq? how 'archive) "archived" "deleted")
                               (if (> done 0) " · a undoes until mbsync runs" "")))))
(define-command (mail-star s n) "Toggle the star of marked messages, or the current message.
A Maildir message is given or loses its F flag, as mu4e does." (change! s 'starred))
(define-command (mail-archive s n) "Archive marked messages, or the current message, now.
Gmail's: out of the Inbox, so its Inbox label goes; an account's archive
folder, if set, is where it is moved. Press a to undo, until mbsync runs."
  (dispose-now! s 'archive))
(define-command (mail-toggle-unread s n) "Toggle unread on marked messages, or the current message." (change! s 'unread))
(define-command (mail-undo s n)
  "Undo the last mail change if its source and location still match.
Copies moved or removed since the change are left alone."
  (if %last-change
      (let ((db (database!)) (undone 0))
        (set! %kept (make-hash-table))
        (for-each (lambda (field)
                    (for-each (lambda (before)
                                (let ((expected (filter-map (lambda (entry)
                                                              (and (eq? (cadr entry) field) (eq? (caddr entry) before) (cadddr entry)))
                                                            %last-before)))
                                  (when (pair? expected)
                                    (mail-store-state! db (map car expected) field before #:expected expected
                                      #:on-change (lambda (entries) (set! undone (+ undone (length entries))))))))
                              '(#t #f)))
                  '(unread starred trashed))
        (for-each (lambda (entry)
                    (when (eq? (cadr entry) 'move)
                      (let ((back (caddr entry)))
                        (when (mail-store-move! db (car entry) (car back) (path-directory (path-directory (cadr back)))
                                                #:expected (caddr back))
                          (set! undone (+ undone 1))))))
                  %last-before)
        (let ((skipped (- (length %last-before) undone)))
          (set! %last-change #f) (set! %last-before '()) (put! (mail-state s) 'listed #f)
          (redisplay-mail! s)
          (message! s (cond ((= skipped 0) "Mail change undone")
                            ((= undone 0) "Nothing to undo · the original messages or flags changed")
                            (else "Mail change partly undone · changed sources skipped")))))
      (message! s "No mail change to undo")))

;;; Marks, as mu4e's: a row is marked for what is to be done with its
;;; message, and x does it for all of them. The first column shows the
;;; mark. m marks rows with * for one of these to be given to them all.
(define (mark! s c)
  (let* ((st (mail-state s)) (b (or (get st 'summary) (error "Open mail first"))) (marks (listing-get b 'marks))
         (generic (filter (lambda (key) (eqv? (hash-table-ref/default marks key #f) #\*)) (hash-table-keys marks)))
         (set (lambda (key) (if c (hash-table-set! marks key c) (hash-table-delete! marks key)))))
    (if (pair? generic)
        (begin (for-each set generic) (listing-redisplay! b))
        (begin (set (number->string (current-id s)))
               (listing-redisplay! b)
               ;; On to the next message, as mu4e goes: its row in the
               ;; list, the message itself in the reader.
               (step! s 1)))))
(define-command (mail-mark-archive s n) "Mark this message to be archived; x does it." (mark! s #\r))
(define-command (mail-mark-delete s n) "Mark this message to be deleted, to the trash; x does it." (mark! s #\D))
(define-command (mail-mark-read s n) "Mark this message to be made read; x does it." (mark! s #\!))
(define-command (mail-mark-unread s n) "Mark this message to be made unread; x does it." (mark! s #\?))
(define-command (mail-mark-star s n) "Mark this message to be starred; x does it." (mark! s #\+))
(define-command (mail-mark-unstar s n) "Mark this message to lose its star; x does it." (mark! s #\-))
(define-command (mail-unmark s n) "Take the mark off this message." (mark! s #f))
(define-command (mail-catch-up s n)
  "Mark every unread message of this group and search read, as Gnus's c.
That is all of them, not only the rows listed, and then, done with it,
back to the dashboard, as Gnus goes back to its groups. On the
dashboard, the selected row's. \\[mail-undo] undoes it all."
  (let* ((st (mail-state s)) (db (database!))
         (dashboard? (mail-mode? (current-buffer s) '(mail-dashboard-mode)))
         ;; On the dashboard, the selected group or folder's.
         (view (if dashboard?
                   (let ((t (dashboard-target s)))
                     (if (and t (eq? (target-kind t) 'mail-view)) (target-value t)
                         (error "Select a group, account or folder to catch up")))
                   (view-of st)))
         (query (string-append (if dashboard? "" (get st 'query "")) " is:unread"))
         (total
          ;; Record each successful batch before attempting the next one.
          (let loop ((total 0))
            (let ((ids (map (lambda (m) (mail-ref m 'id)) (view-query view query #:limit 512))))
              (if (null? ids) total
                  (let ((changed 0))
                    (mail-store-state! db ids 'unread #f
                      #:on-change (lambda (entries)
                                    (remember! entries #:more? (or (> total 0) (> changed 0)))
                                    (set! changed (+ changed (length entries)))))
                    (if (> changed 0) (loop (+ total (length ids))) total)))))))
    (set! %kept (make-hash-table))
    (put! st 'listed #f)
    (when (get st 'summary) (refresh! s))
    (show-dashboard! s)
    (message! s (if (= total 0) "Nothing unread here"
                    (string-append (grouped total) (if (= total 1) " message" " messages") " marked read in "
                                   (view-label view) " · C-/ undoes")))))

;;; Several rows marked at once, as mu4e's % and T: with *, which one of
;;; the mark keys then turns into its own (`mark!`), and x does.
(define (mark-rows! s ids what)
  (let* ((st (mail-state s)) (b (or (get st 'summary) (error "Open a list first")))
         (marks (listing-get b 'marks)) (wanted (make-hash-table)) (n 0))
    (for-each (lambda (id) (hash-table-set! wanted id #t)) ids)
    (for-each (lambda (m)
                (let ((id (mail-ref m 'id)))
                  (when (hash-table-ref/default wanted id #f)
                    (hash-table-set! marks (number->string id) #\*) (set! n (+ n 1)))))
              (get st 'messages '()))
    (listing-redisplay! b)
    (message! s (if (= n 0) (string-append "No row is " what)
                    (string-append (grouped n) (if (= n 1) " row " " rows ") what
                                   " marked * · then ! read, r archive, + star… and x does it")))))
(define-command (mail-mark-pattern s n)
  "Mark with * the listed rows a search finds, as mu4e's %.
The search is as \\[mail-search]'s, within the list's: from:github,
subject:release, words. A mark key then gives them all its mark: ! to
make them read, r to archive. \\[mail-execute] does it."
  (let ((st (mail-state s)))
    (unless (get st 'summary) (error "Open a list first"))
    (completing-read s "Mark rows matching: " '() #:require-match #f #:history 'mail-mark-pattern
                     #:accept (lambda (s c)
                                (mark-rows! s (map (lambda (m) (mail-ref m 'id))
                                                   (view-query (view-of st) (string-append (get st 'query "") " " (candidate-text c))
                                                               #:limit 5000))
                                            (string-append "matching " (candidate-text c)))))))
(define-command (mail-mark-thread s n)
  "Mark with * the listed messages of this conversation, as mu4e's T.
A mark key then gives them all its mark, and \\[mail-execute] does it."
  (let* ((st (mail-state s)) (id (current-id s)))
    (mark-rows! s (hash-table-ref/default (get st 'threads (make-hash-table)) id (list id)) "of this conversation")))
(define-command (mail-execute s n)
  "Do what messages are marked for: archive, delete, read, star...
A Maildir message is renamed, its flags or folder changed as mu4e changes
them, and mbsync carries that to the server; \\[mail-undo] undoes them
all until it runs. The list is then made again, so what left it goes."
  (let* ((st (mail-state s)) (b (get st 'summary)) (marks (and b (listing-get b 'marks)))
         (todo (if marks
                   (filter (lambda (entry) (memv (cdr entry) '(#\r #\D #\! #\? #\+ #\-)))
                           (map (lambda (key) (cons key (hash-table-ref/default marks key #f))) (hash-table-keys marks)))
                   '())))
    (if (null? todo)
        (message! s "Nothing is marked · r archive · d delete · ! read · ? unread · + star · - unstar")
        (begin
          (set! %last-change #f) (set! %last-before '())
          (for-each (lambda (entry)
                      (let ((ids (list (string->number (car entry)))))
                        (case (cdr entry)
                          ((#\r #\D) (dispose! ids (if (eqv? (cdr entry) #\r) 'archive 'delete) #:more? #t))
                          ((#\!) (remember-state! ids 'unread #f #:more? #t))
                          ((#\?) (remember-state! ids 'unread #t #:more? #t))
                          ((#\+) (remember-state! ids 'starred #t #:more? #t))
                          ((#\-) (remember-state! ids 'starred #f #:more? #t)))
                        (hash-table-delete! marks (car entry))))
                    todo)
          (put! st 'listed #f) (refresh! s)
          (message! s (string-append (number->string (length todo)) (if (= (length todo) 1) " mark" " marks")
                                     " done · a undoes until mbsync runs"))))))
(define-command (mail-toggle-body s n)
  "Toggle the private HTML and literal plain-text views."
  (let* ((st (mail-state s)) (m (selected-message s))
         (parsed (and m (parsed-message s m))))
    (if (and parsed (mail-html parsed) (mail-text parsed))
        (begin (put! st 'body-view
                     (case (get st 'body-view 'auto) ((html) 'plain) ((plain) 'html)
                           (else (if (option #f 'mail-prefer-html) 'plain 'html))))
               (reader! s))
        (message! s "This message has no alternative HTML/plain part"))))
(define-command (mail-toggle-details s n)
  "Show or hide message recipient, identity and routing details."
  (let ((st (mail-state s))) (put! st 'details? (not (get st 'details?))) (reader! s)))
(define-command (mail-toggle-quotes s n)
  "Expand or fold quoted lines in the plain-text message."
  (let ((st (mail-state s))) (put! st 'quotes? (not (get st 'quotes?))) (reader! s)))
(define-mode mail-info-mode
  "Mail help or setup. b or q returns to the mailbox."
  #:parent 'rich-mode #:options '((inherit-on-attach . #f) (read-only . #t) (line-numbers . #f) (eob-marker . ""))
  #:keys '(("b" mail-back) ("q" mail-back) ("C-c C-k" mail-cancel-sync)) #:normal '(("b" mail-back) ("q" mail-back)))
(define-mode mail-source-mode
  "Cached MIME source as safe text. b or q returns to summaries."
  #:parent 'special-mode #:keys '(("b" mail-back) ("q" mail-back)) #:normal '(("b" mail-back) ("q" mail-back)))

(define-command (mail-source s n)
  "Show cached MIME source as read-only UTF-8 text.
Invalid UTF-8 bytes display as replacements; original octets remain in SQLite."
  (let* ((m (or (selected-message s) (error "Select a message first")))
         (raw (mail-ref m 'raw))
         (b (make-generated-buffer! "*mail source*" (make-document (safe-text (string-join (string-split (if (bytevector? raw) (mail-decode-utf8 raw) raw) "\r\n") "\n"))) 'mail-source-mode)))
    (show-aside! s b)))

