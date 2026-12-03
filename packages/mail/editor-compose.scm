;;; Composition: ordinary editable buffers with durable drafts and explicit send.
;;; Who you are and whom you write to, learnt from the mail cached, as
;;; mu4e learns its contacts from mu's index.
(define %contacts #f)
(define (own-senders account)
  ;; (FROM COUNT LAST) of what ACCOUNT, or every account, sent: the From
  ;; headers of its sent folders, the most used first.
  (mail-store-senders (database!) #:account account #:sent? #t))
(define (mailboxes-of header)
  ;; HEADER's mailboxes, or none when it does not parse.
  (guard (e ((not (task-cancelled-condition? e)) '())) (mail-parse-addresses header)))
(define (mailbox-text name address)
  ;; Name <address>, the name quoted only when it must be.
  (cond ((string=? name "") address)
        ((any (lambda (c) (memv c '(#\, #\; #\: #\< #\> #\@ #\" #\( #\) #\[ #\] #\\))) (string->list name))
         (string-append "\"" (apply string-append (map (lambda (c) (if (memv c '(#\\ #\")) (string #\\ c) (string c))) (string->list name)))
                        "\" <" address ">"))
        (else (string-append name " <" address ">"))))
(define (own-addresses account)
  ;; The addresses ACCOUNT, or every account, sends from, lower case.
  (delete-duplicates
   (append (filter-map (lambda (a) (let ((from (mail-ref a 'from)))
                                     (and (string? from) (or (not account) (equal? (mail-ref a 'id) account))
                                          (let ((boxes (mailboxes-of from)))
                                            (and (pair? boxes) (string-downcase (mail-ref (car boxes) 'address)))))))
                       (configured-accounts))
           (append-map (lambda (r) (map (lambda (b) (string-downcase (mail-ref b 'address))) (mailboxes-of (car r))))
                       (own-senders account)))))
(define (default-from account #:to [to ""])
  ;; ACCOUNT's from; else the From it sends with that TO, the mail
  ;; answered, was addressed to; else the one it sends with most.
  (or (mail-ref account 'from)
      (let* ((sent (filter-map (lambda (r) (let ((boxes (mailboxes-of (car r))))
                                             (and (= (length boxes) 1) (car boxes))))
                               (own-senders (mail-ref account 'id))))
             (addressed (map (lambda (b) (string-downcase (mail-ref b 'address))) (mailboxes-of to)))
             (box (or (find (lambda (b) (member (string-downcase (mail-ref b 'address)) addressed)) sent)
                      (and (pair? sent) (car sent)))))
        (and box (mailbox-text (mail-ref box 'name "") (mail-ref box 'address))))
      (mail-ref account 'user "")))
(define (automated? address)
  (any (lambda (part) (string-contains address part))
       '("noreply" "no-reply" "donotreply" "do-not-reply" "notifications@" "mailer-daemon@" "bounce")))
(define (contacts-now)
  ;; As mu4e completes them: people of personal mail, not lists or
  ;; notifications. First those you wrote to, then those who wrote to
  ;; you; within each the most, then the newest first.
  (let* ((db (database!)) (sent (own-senders #f))
         (own (own-addresses #f)) (table (make-hash-table)))
    (define (add! header count last field)
      (for-each (lambda (box)
                  (let* ((address (string-downcase (mail-ref box 'address))) (name (mail-ref box 'name ""))
                         (old (or (hash-table-ref/default table address #f)
                                  (let ((new (vector name (mail-ref box 'address) 0 0 0))) (hash-table-set! table address new) new))))
                    (unless (or (member address own) (automated? address))
                      (when (string=? (vector-ref old 0) "") (vector-set! old 0 name))
                      (vector-set! old field (+ (vector-ref old field) count))
                      (vector-set! old 4 (max (vector-ref old 4) last)))))
                (mailboxes-of header)))
    ;; Fields: name, address, written to, written by, newest.
    (for-each (lambda (r) (add! (car r) (cadr r) (caddr r) 2)) (mail-store-recipients db (map car sent)))
    (for-each (lambda (r) (add! (car r) (cadr r) (caddr r) 3)) (mail-store-senders db #:to own))
    (map (lambda (v) (candidate (mailbox-text (vector-ref v 0) (vector-ref v 1))
                                #:annotation (if (> (vector-ref v 2) 0) "you wrote to" "wrote to you")))
         (sort (filter (lambda (v) (> (+ (vector-ref v 2) (vector-ref v 3)) 0)) (hash-table-values table))
               (lambda (a b)
                 (cond ((not (eq? (> (vector-ref a 2) 0) (> (vector-ref b 2) 0))) (> (vector-ref a 2) 0))
                       ((not (= (vector-ref a 2) (vector-ref b 2))) (> (vector-ref a 2) (vector-ref b 2)))
                       ((not (= (vector-ref a 3) (vector-ref b 3))) (> (vector-ref a 3) (vector-ref b 3)))
                       (else (> (vector-ref a 4) (vector-ref b 4)))))))))
;; Learnt in a task when a draft opens, so that they are there by the
;; time a name is typed; again after a sync or a message sent.
(define %contacts-task #f)
(define (learn-contacts!)
  (unless (or %contacts %contacts-task)
    (set! %contacts-task
          (spawn (lambda ()
                   (guard (e (#t (set! %contacts-task #f) (raise e)))
                     (set! %contacts (contacts-now))
                     (set! %contacts-task #f)))))))
(define (forget-contacts!) (set! %contacts #f) (set! %contacts-task #f))
(define (contacts)
  (or %contacts
      (begin (learn-contacts!)
             (let ((t %contacts-task)) (when t (task-join t)))
             (or %contacts '()))))
;; What completion takes as a word, as `completion-at-point' does: an
;; address or a part of a name, up to a space or a comma.
(define (word-char? c) (not (or (char-whitespace? c) (memv c '(#\( #\) #\[ #\] #\{ #\} #\' #\" #\` #\, #\;)))))
(define (word-start d pos)
  (let loop ((p pos))
    (if (and (> p 0) (word-char? (string-ref (document-substring d (- p 1) p) 0))) (loop (- p 1)) p)))
(define (address-field? d pos)
  ;; Whether POS is in the To, Cc or Bcc header of a draft, or on a line
  ;; continuing one: above the first empty line.
  (define (line-at p) (document-substring d (line-start d p) (line-end d p)))
  (define (in-headers? p)
    (or (= (line-start d p) 0)
        (let ((above (- (line-start d p) 1)))
          (and (not (string=? (line-at above) "")) (in-headers? above)))))
  (let loop ((p pos))
    (let ((text (line-at p)))
      (cond ((string=? (string-trim text) "") #f)
            ((memv (string-ref text 0) '(#\space #\tab))
             (and (> (line-start d p) 0) (loop (- (line-start d p) 1))))
            (else (and (any (lambda (h) (string-prefix? h (string-downcase text))) '("to:" "cc:" "bcc:"))
                       (in-headers? p)))))))

(define-mode mail-compose-mode
  "Compose a plain-text email, with automatic local draft saving.
\\[mail-save-draft] saves now; \\[mail-send] confirms and sends through native
SMTP over TLS. \\[mail-back] returns without discarding.
Headers end at the first blank line. Bcc is used only in the SMTP envelope.
In To, Cc and Bcc, the people you write to and who write to you
complete, after two characters or with \\[completion-at-point]."
  #:parent 'text-mode #:options '((inherit-on-attach . #f) (line-numbers . #f) (eob-marker . ""))
  #:complete (lambda (b pos)
               (let ((d (buffer-document b)))
                 (and (address-field? d pos) (cons (word-start d pos) (contacts)))))
  #:keys '(("C-c C-d" mail-postpone) ("C-x C-s" mail-save-draft) ("C-c C-c" mail-send) ("C-c C-r" mail-resolve-delivery) ("C-c C-k" mail-discard-draft)
           ("C-M-i" completion-at-point) ("M-TAB" completion-at-point)))
(define (compose! s account text #:id [id (uuid-v4)] #:reply [reply ""] #:references [references ""] #:delivery-state [delivery-state "draft"] #:resuming? [resuming? #f])
  (let ((st (make-hash-table)))
    (put! st 'account account) (put! st 'draft-id id) (put! st 'reply reply) (put! st 'references references)
    (put! st 'uncertain? (and (member delivery-state '("sending" "uncertain")) #t))
    (let* ((b (make-generated-buffer! (string-append "*mail draft " (substring id 0 8) "*") (make-document text) 'mail-compose-mode #:state st))
           (db (database!)) (d (buffer-document b)))
      (put! st 'db db)
      (when (get st 'uncertain?) (set-option! 'read-only #t #:buffer b))
      (if resuming? (put! st 'saved-revision (document-revision d)) (persist-draft! b))
      (put! st 'autosave
            (let ((initial-revision (get st 'saved-revision (document-revision d))))
              (spawn (lambda ()
                       (let loop ((revision initial-revision) (debounce? #t))
                         (when (and (memq b (buffer-list))
                                    (or (not (= revision (document-revision d)))
                                        (document-await-change d revision)))
                           (when debounce? (sleep 400))
                           (when (memq b (buffer-list))
                             (let ((saved (guard (e (#t (put! st 'save-error? #t) #f)) (persist-draft! b))))
                               ;; A write acknowledges its captured revision, not edits
                               ;; arriving during SQLite I/O. Drain newer edits now.
                               (if saved (loop saved (= saved (document-revision d)))
                                   (loop (document-revision d) #t))))))))))
      (note-origin! s)
      (learn-contacts!)
      (focus-mail-buffer! s b 1)
      (let* ((crlf (string-contains text "\r\n\r\n")) (lf (string-contains text "\n\n"))
             (body (cond (crlf (+ crlf 4)) (lf (+ lf 2)) (else (string-length text)))))
        (move! s (lambda (p) (bytevector-length (string->utf8 (substring text 0 body))))))
      (message! s (if (get st 'uncertain?) "Delivery uncertain · read-only inspection · check server delivery, then C-c C-r to resolve"
                      "Draft autosaves locally · C-c C-c send · C-c C-d later · C-c C-k discard")))))
(define (context-account s)
  ;; The account of what mail shows, as mu4e's context follows the
  ;; message: the dashboard row's, the list's, else the message read or
  ;; selected; #f across accounts with nothing selected.
  (let* ((st (mail-state s)) (b (current-buffer s)) (mode (and b (buffer-mode b)))
         (id (cond ((eq? mode 'mail-dashboard-mode)
                    (let ((t (dashboard-target s))) (and t (eq? (target-kind t) 'mail-view) (cadr (target-value t)))))
                   ((memq mode '(mail-summary-mode mail-message-mode))
                    (or (get st 'account)
                        (let ((m (let ((id (if (eq? mode 'mail-message-mode) (get st 'reader-id) (or (row-id s) (get st 'selected)))))
                                   (and id (mail-store-message (database!) id #:raw? #f)))))
                          (and m (mail-ref m 'account)))))
                   (else #f))))
    (and id (account-by-id id))))
(define (choose-account s accept)
  ;; Asked whenever there is a choice; the account of what mail shows is
  ;; first, so RET takes it.
  (let* ((accounts (configured-accounts)) (here (context-account s))
         (ordered (if here (cons here (remove (lambda (a) (eq? a here)) accounts)) accounts)))
    (cond ((null? accounts) (error "Set mail-accounts in your Scheme configuration first"))
          ((null? (cdr accounts)) (accept (car accounts)))
          (else (completing-read s "From account: "
                                 (map (lambda (a) (candidate (mail-ref a 'id) #:annotation (default-from a)
                                                             #:target (target 'mail-account a)))
                                      ordered)
                                 #:accept (lambda (s c) (accept (target-value (candidate-target c)))))))))
(define-command (mail-compose s n)
  "Compose a new message, starting in the recipient field.
The account is that of the group, folder or message mail shows, else
chosen; From is its from, else the address it sends from most."
  (choose-account s (lambda (a)
                      (compose! s a (string-append "From: " (default-from a) "\nTo: \nCc: \nBcc: \nSubject: \n\n"))
                      (move! s (lambda (p) (line-end (doc s) (line-down (doc s) 0 1 0)))))))
(define-command (mail-reply s n)
  "Compose a reply to the current message.
Preserve its Message-ID threading headers."
  (let* ((m (or (mail-store-message (database!) (current-id s)) (error "Select a message first"))) (parsed (mail-parse (mail-ref m 'raw)))
         (a (or (account-by-id (mail-ref m 'account)) (error "This message's account is no longer configured")))
         (subject (mail-ref m 'subject)) (parent (mail-header parsed "message-id"))
         (text (or (mail-text parsed) "[HTML message; open the original to read it.]")))
    (compose! s a
              (string-append "From: " (default-from a #:to (string-append (mail-header-raw parsed "to") ", " (mail-header-raw parsed "cc")))
                             "\nTo: "
                             (one-line (mail-display-addresses (mail-header-raw parsed "reply-to" (mail-header-raw parsed "from"))))
                             "\nCc: \nBcc: \nSubject: " (if (string-prefix? "re:" (string-downcase subject)) "" "Re: ") (one-line subject)
                             "\n\n\n\n" (one-line (mail-ref m 'sender)) " wrote:\n"
                             (string-join (map (lambda (l) (string-append "> " l)) (string-split text "\n")) "\n"))
              #:reply parent #:references (string-trim (string-append (mail-header parsed "references") " " parent)))))
(define (draft-buffer s)
  (let ((b (current-buffer s))) (unless (and b (eq? (buffer-mode b) 'mail-compose-mode)) (error "Not a mail draft")) b))
(define (draft-text b)
  (let* ((st (buffer-state b)) (text (document-string (buffer-document b))) (parsed (mail-parse text)))
    (string-append
     (if (or (string=? (get st 'reply "") "") (not (string=? (mail-header parsed "in-reply-to") ""))) ""
         (string-append "In-Reply-To: " (get st 'reply) "\n"))
     (if (or (string=? (get st 'references "") "") (not (string=? (mail-header parsed "references") ""))) ""
         (string-append "References: " (get st 'references) "\n")) text)))
(define (draft-dirty? b)
  (not (equal? (get (buffer-state b) 'saved-revision) (document-revision (buffer-document b)))))
(define (persist-draft! b)
  (let ((st (buffer-state b)))
    (if (or (get st 'sent?) (get st 'sending?) (get st 'uncertain?)) #f
        (let* ((revision (document-revision (buffer-document b))) (text (draft-text b)))
          (put! st 'saving-revision revision)
          (guard (e (#t (put! st 'saving-revision #f) (put! st 'save-error? #t) (raise e)))
            (mail-store-draft! (get st 'db) (get st 'draft-id) (mail-ref (get st 'account) 'id) text))
          (put! st 'saving-revision #f) (put! st 'save-error? #f)
          (put! st 'saved-revision revision)
          ;; Manual saves can overlap the follower too. Every writer drains a
          ;; newer revision before returning, so an older queued write cannot
          ;; remain the final durable text after a newer one.
          (if (= revision (document-revision (buffer-document b))) revision
              (persist-draft! b))))))
(add-hook! 'buffer-killed 'mail-drafts
           (lambda (s b)
             (when (eq? (buffer-mode b) 'mail-compose-mode)
               (let ((st (buffer-state b)))
                 (when (get st 'autosave) (task-cancel (get st 'autosave)))
                  ;; Don't rewrite a saved snapshot just by closing its buffer.
                  (when (and (not (get st 'discarded?)) (draft-dirty? b))
                    (guard (e (#t (message! s "Draft save failed; check your local cache"))) (persist-draft! b)))))))
(define-command (mail-postpone s n)
  "Save this draft and leave it for later, as message mode's postponing.
\\[mail-drafts] resumes it."
  (mail-back s 1))
(define (draft-empty? b)
  ;; Nothing written yet: no recipient, subject or text.
  (let ((parsed (mail-parse (document-string (buffer-document b)))))
    (and (every (lambda (h) (string=? (string-trim (mail-header parsed h)) "")) '("to" "cc" "bcc" "subject"))
         (string=? (string-trim (or (mail-text parsed) "")) ""))))
(define (forget-draft! b)
  ;; The draft gone from the cache, its buffer no longer saving it.
  (let ((st (buffer-state b)))
    (when (or (get st 'sending?) (get st 'uncertain?))
      (error "Its delivery is not settled; resolve it with C-c C-r first"))
    (when (get st 'autosave) (task-cancel (get st 'autosave)))
    (mail-store-delete-draft! (get st 'db) (get st 'draft-id))
    (put! st 'discarded? #t)))
(define (discard-draft! s b)
  ;; The draft gone from the cache and its buffer killed, unsaved.
  (forget-draft! b)
  (drop-buffer! s b))
(define-command (mail-discard-draft s n)
  "Discard this draft, unsaved, and go back, as message mode's kill.
A draft with something in it asks first; one being sent cannot go."
  (let ((b (draft-buffer s)))
    (define (discard! s)
      (forget-draft! b) (return-from-aside! s) (drop-buffer! s b) (message! s "Draft discarded"))
    (let ((st (buffer-state b)))
      (cond ((or (get st 'sent?) (equal? (mail-store-draft-state (get st 'db) (get st 'draft-id)) "sent"))
             (return-from-aside! s) (drop-buffer! s b) (message! s "Sent message closed · delivery record retained"))
            ((draft-empty? b) (discard! s))
            (else (completing-read s "Discard this draft? " '("no" "yes")
                    #:accept (lambda (s c)
                               (if (string=? (candidate-text c) "yes") (discard! s) (message! s "Draft kept")))))))))
(define-command (mail-save-draft s n)
  "Save this draft in the local SQLite cache, including threading headers."
  (let* ((b (draft-buffer s)) (st (buffer-state b))) (persist-draft! b)
    (message! s (if (or (get st 'sent?) (get st 'sending?) (get st 'uncertain?))
                    "Delivery state protected · no draft state was reset · C-c C-r resolves uncertainty"
                    "Draft saved locally · M-x mail-drafts to resume"))))
;;; Drafts are a mailbox as the others are: a list of them, RET opening
;;; one below it, as a message opens below its list; d flags one to be
;;; deleted and x deletes those flagged, as dired and mu4e do.
(define-mode mail-drafts-mode
  "The saved drafts, listed as a mailbox's messages are.
RET opens the selected one below the list, to go on writing it. d flags
a draft to be deleted, u unflags it, x deletes those flagged. C composes
another; q goes back to the dashboard. Nothing is sent from here."
  #:parent 'listing-mode
  #:layer (lambda (d from to) (drafts-layer d))
  #:options '((inherit-on-attach . #f) (line-numbers . #f) (eob-marker . "") (cursor-visible . #f))
  #:keys '(("n" mail-drafts-next) ("p" mail-drafts-previous) ("j" mail-drafts-next) ("k" mail-drafts-previous)
           ("C-n" mail-drafts-next) ("C-p" mail-drafts-previous) ("<down>" mail-drafts-next) ("<up>" mail-drafts-previous)
           ("RET" mail-drafts-open) ("x" mail-drafts-execute) ("C" mail-compose) ("g" mail-drafts) ("q" mail-dashboard))
  #:normal '(("j" mail-drafts-next) ("k" mail-drafts-previous) ("n" mail-drafts-next) ("p" mail-drafts-previous)
             ("C-n" mail-drafts-next) ("C-p" mail-drafts-previous) ("<down>" mail-drafts-next) ("<up>" mail-drafts-previous)
             ("RET" mail-drafts-open) ("x" mail-drafts-execute) ("C" mail-compose) ("g r" mail-drafts) ("q" mail-dashboard)))

(define (draft-label ms)
  ;; When a draft was last written: a clock today, else a date; blank
  ;; for one saved before drafts said when.
  (if (= ms 0) ""
      (let* ((zone (guard (e ((not (task-cancelled-condition? e)) "UTC")) (local-zone)))
             (c (instant->civil ms zone)) (today (instant->civil (current-milliseconds) zone)))
        (if (and (= (car c) (car today)) (= (cadr c) (cadr today)) (= (caddr c) (caddr today)))
            (clock-label ms)
            (string-append (list-ref '("Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec") (- (cadr c) 1))
                           " " (number->string (caddr c)))))))
(define (drafts-rows b)
  (let* ((st (listing-get b 'mail-state)) (drafts (get st 'draft-list '()))
         (columns (get st 'columns 160)) (width (max 40 (- columns 6))))
    (put! st 'draft-keys (map car drafts))
    (append
     (list (row #:key "header" (list (list (string-append "Drafts · " (grouped (length drafts)) (if (= (length drafts) 1) " draft" " drafts"))
                                           'mail.section)))
           (row #:key "header-gap" ""))
     (if (null? drafts)
         (list (row #:key "empty" (list (list "No drafts." 'mail.unread)))
               (row #:key "empty-2" "C composes a message; q goes back to the dashboard."))
         (map (lambda (d)
                (let* ((parsed (mail-parse (caddr d)))
                       (to (one-line (mail-header parsed "to"))) (subject (one-line (mail-header parsed "subject")))
                       (state (list-ref d 3))
                       (gone? (not (account-by-id (cadr d)))))
                  (listing-row b (car d) (target 'mail-draft d)
                               (list "  " (list (mail-pad (draft-label (list-ref d 4)) 10) 'mail.preview) " "
                                     (list (mail-pad (if (string=? to "") "(no recipient)" to) 24) 'mail.preview) " "
                                     (list (mail-column (if (string=? subject "") "(no subject)" subject) (max 10 (- width 60))) 'mail.unread)
                                     (list (string-append "   " (cadr d) (if gone? " (not configured)" "")
                                                          (if (string=? state "draft") "" (string-append " · " state)))
                                           (if (string=? state "draft") 'mail.preview 'warning))))))
              drafts)))))
(define (drafts-layer d)
  (let* ((b (document-buffer d)) (st (and b (listing-get b 'mail-state))) (key (and st (get st 'draft-key)))
         (span (and key (presentation-row-span d key))))
    (if span (list (list (car span) (min (document-length d) (+ 1 (cadr span))) 'mail.selected)) '())))
(define (drafts! s)
  ;; The drafts' list made again, from what the cache holds now.
  (let ((st (mail-state s)))
    (put! st 'columns (or (sget s 'viewport-columns) 160))
    (put! st 'draft-list (mail-store-drafts (database!)))
    (let ((b (make-listing-buffer! (mail-buffer-name st "*mail drafts*") 'mail-drafts-mode drafts-rows #:state (list (cons 'mail-state st)))))
      (put! st 'drafts-buffer b)
      (put! st 'drafts (length (get st 'draft-list)))
      (unless (member (get st 'draft-key) (get st 'draft-keys '()))
        (put! st 'draft-key (let ((keys (get st 'draft-keys '()))) (and (pair? keys) (car keys)))))
      b)))
(define (show-drafts! s)
  ;; The drafts' list alone in the frame, as a mailbox's list opens.
  (let ((st (mail-state s)))
    (unless (get st 'before)
      (put! st 'before (list (session-panes s) (session-tree s) (session-focus s))))
    (let* ((b (drafts! s))
           (v (or (let ((v (get st 'drafts-view))) (and v (document=? (view-document v) (buffer-document b)) v))
                  (make-view (buffer-document b) "user"))))
      (put! st 'drafts-view v)
      (set-session-panes! s (list v) 0)
      (when (get st 'draft-key) (listing-goto! s b (get st 'draft-key))))))
(define (drafts-step! s n)
  (let* ((st (mail-state s)) (b (get st 'drafts-buffer)) (keys (get st 'draft-keys '()))
         (at (or (list-index (lambda (k) (equal? k (get st 'draft-key))) keys) 0))
         (next (+ at n)))
    (cond ((null? keys) (message! s "No drafts"))
          ((or (< next 0) (>= next (length keys))) (message! s "No more drafts"))
          (else (put! st 'draft-key (list-ref keys next))
                (listing-goto! s b (list-ref keys next))))))
(define-command (mail-drafts s n)
  "List the saved drafts, as a mailbox: RET opens one, d and x delete.
An uncertain delivery is never retried automatically."
  (database!) (show-drafts! s))
(define-command (mail-drafts-next s n) "Select the next draft." (drafts-step! s n))
(define-command (mail-drafts-previous s n) "Select the previous draft." (drafts-step! s (- n)))
(define (selected-draft s)
  (let* ((st (mail-state s)) (b (get st 'drafts-buffer)) (key (get st 'draft-key))
         (r (and b key (hash-table-ref/default (listing-get b 'rows) key #f))))
    (and r (row-target r) (target-value (row-target r)))))
(define-command (mail-drafts-open s n)
  "Open the selected draft below the list, to go on writing it."
  (let ((d (or (selected-draft s) (error "No draft here"))))
    (mail-resume-draft s d)))
(define-command (mail-drafts-execute s n)
  "Delete the drafts flagged with d, after asking."
  (let* ((st (mail-state s)) (b (get st 'drafts-buffer))
         (flagged (map target-value (listing-marked b #\D))))
    (if (null? flagged) (message! s "Nothing is flagged · d flags a draft to delete")
        (completing-read s (string-append "Delete " (number->string (length flagged)) (if (= (length flagged) 1) " draft? " " drafts? "))
                         '("no" "yes")
                         #:accept (lambda (s c)
                                    (if (not (string=? (candidate-text c) "yes")) (message! s "Nothing deleted")
                                        (let ((done (filter (lambda (d) (guard (e ((not (task-cancelled-condition? e)) #f))
                                                                          (delete-draft! s d) #t))
                                                            flagged)))
                                          (show-drafts! s)
                                          (message! s (string-append (number->string (length done)) " deleted"
                                                                     (if (< (length done) (length flagged))
                                                                         " · one whose delivery is not settled stays" ""))))))))))
(add-hook! 'operation-ended 'mail-drafts-selection
  (lambda (s op)
    (let ((b (current-buffer s)) (st (sget s 'mail)))
      (when (and st b (eq? (buffer-mode b) 'mail-drafts-mode) (not (sget s 'transient)))
        (let ((at (listing-key-at b (point s))))
          (cond ((and at (member at (get st 'draft-keys '()))) (put! st 'draft-key at))
                ((get st 'draft-key) (listing-goto! s b (get st 'draft-key)))))))))
(define (beside-list! s list-view b)
  ;; B opened below or beside LIST-VIEW, as a message below its list.
  (let ((v (or (find (lambda (v) (document=? (view-document v) (buffer-document b))) (session-panes s))
               (make-view (buffer-document b) "user"))))
    (unless (mail-single-pane? s)
      (set-session-panes! s (list list-view v) 1)
      (set-session-tree! s (if (eq? (option #f 'mail-reader-position) 'bottom)
                              '(split below ((0.4 . 0) (0.6 . 1)))
                              '(split right ((0.38 . 0) (0.62 . 1))))))))
(define-action mail-draft (mail-resume-draft s d)
  "Open this saved draft to go on writing it.
A draft of an account no longer configured is sent from one that is."
  (let* ((id (car d)) (db (database!))
         (current (or (mail-store-draft db id) (error "Draft is gone or already sent; refresh Drafts")))
         (old (buffer-named (string-append "*mail draft " (substring id 0 8) "*")))
         (from-drafts? (mail-mode? (current-buffer s) '(mail-drafts-mode)))
         (list-view (and from-drafts? (get (mail-state s) 'drafts-view))))
    (define (open! a)
      (if old (begin (note-origin! s) (show-buffer! s old))
          (let* ((latest (or (mail-store-draft db id) (error "Draft is gone or already sent; refresh Drafts")))
                 (text (caddr latest)) (parsed (mail-parse text)) (state (list-ref latest 3)))
            (compose! s a (if (equal? state "draft") (with-from text parsed a) text)
                      #:id id #:reply (mail-header parsed "in-reply-to") #:references (mail-header parsed "references")
                      #:delivery-state state #:resuming? #t)))
      (when list-view (beside-list! s list-view (or old (current-buffer s)))))
    (let ((a (account-by-id (cadr current))))
      (if a (open! a)
          (choose-account s (lambda (a)
                              (open! a)
                              (message! s (string-append "Its account " (one-line (cadr current)) " is not configured · sending from " (one-line (mail-ref a 'id))))))))))
(define (with-from text parsed account)
  ;; TEXT with ACCOUNT's From when its own is empty, as a draft of an
  ;; account no longer configured may have it.
  (let ((nl (string-index text #\newline)))
    (if (and (string=? (string-trim (mail-header parsed "from")) "") nl
             (string-prefix? "from:" (string-downcase (substring text 0 nl))))
        (string-append "From: " (default-from account) (substring text nl (string-length text)))
        text)))
(define (delete-draft! s d)
  (when (member (list-ref d 3) '("sending" "uncertain"))
    (error "Its delivery is not settled; open it and resolve it with C-c C-r first"))
  (let ((old (buffer-named (string-append "*mail draft " (substring (car d) 0 8) "*"))))
    (if old (discard-draft! s old) (mail-store-delete-draft! (database!) (car d)))))
(define-action mail-draft (mail-delete-draft s d)
  "Delete this saved draft, and close it if it is open."
  (delete-draft! s d)
  (when (mail-mode? (current-buffer s) '(mail-drafts-mode)) (show-drafts! s))
  (message! s "Draft deleted"))
(define-command (mail-resolve-delivery s n)
  "Resolve an uncertain delivery after checking the server.
Inspect the saved message read-only first. Explicitly confirm delivered or not
delivered; returning to draft never sends anything automatically."
   (let* ((b (draft-buffer s)) (st (buffer-state b)) (db (get st 'db)) (id (get st 'draft-id))
          (attempt (mail-store-ambiguous-attempt db id)))
     (unless attempt (error "This draft has no ambiguous delivery to resolve"))
    (when (get st 'sending?) (error "The live submission is still running"))
    (completing-read s "After checking server delivery: "
                     (list (candidate "Keep uncertain" #:annotation "Safest if outcome is unknown; no retry")
                           (candidate "Confirmed delivered — mark sent" #:annotation "Positive delivery evidence; keep it sent")
                           (candidate "Confirmed NOT delivered — edit draft" #:annotation "Missing Sent copy alone is NOT proof of non-delivery"))
                     #:accept (lambda (s c)
                                (let ((choice (candidate-text c)))
                                  (cond ((string-prefix? "Confirmed delivered" choice)
                                          (unless (mail-store-resolve-draft! db id attempt "sent") (error "Delivery state has changed; reopen the draft"))
                                          (put! st 'uncertain? #f) (put! st 'sent? #t)
                                         (set-option! 'read-only #t #:buffer b) (message! s "Delivery recorded as sent; it will not be retried"))
                                        ((string-prefix? "Confirmed NOT delivered" choice)
                                          (unless (mail-store-resolve-draft! db id attempt "draft") (error "Delivery state has changed; reopen the draft"))
                                          (put! st 'uncertain? #f) (put! st 'sent? #f)
                                         (put! st 'saved-revision (document-revision (buffer-document b)))
                                         (set-option! 'read-only #f #:buffer b) (message! s "Draft editable again · review and confirm sending separately"))
                                        (else (message! s "Uncertainty retained · no mail sent"))))))))

(define-command (mail-send s n)
  "Confirm and submit this draft with native SMTP over verified TLS.
The draft is saved first. An ambiguous failure is marked uncertain and never
automatically retried; check the server's Sent mail before sending again."
  (let* ((b (draft-buffer s)) (st (buffer-state b)) (a (get st 'account))
         (db (database!)) (text (document-string (buffer-document b))) (saved-text (draft-text b))
         (parsed (mail-parse text))
         ;; Keep mailbox syntax intact until the shared address tokenizer runs.
         (from (mail-header-raw parsed "from")) (to (mail-header-raw parsed "to")) (cc (mail-header-raw parsed "cc"))
         (recipients (delete-duplicates (append (mail-addresses to) (mail-addresses cc) (mail-addresses (mail-header-raw parsed "bcc")))))
         (subject (mail-header parsed "subject")) (id (get st 'draft-id)))
    (when (get st 'sending?) (error "This draft is already being sent"))
    (when (get st 'sent?) (error "This message was already sent"))
    (when (get st 'uncertain?) (error "Delivery is uncertain; inspect it and use C-c C-r after checking server delivery"))
    (unless (equal? (mail-store-draft-state db id) "draft") (error "Durable delivery state blocks another send; inspect saved drafts"))
    (unless (and (pair? recipients) (not (string=? subject ""))) (error "Provide recipients and a subject first"))
    (unless (mail-ref a 'smtp-host) (error "Set smtp-host for this account in mail-accounts"))
    (let ((raw (mail-compose-message from to subject (or (mail-text parsed) "") #:cc cc
                                     #:reply-to (get st 'reply (mail-header parsed "in-reply-to"))
                                     #:references (get st 'references (mail-header parsed "references")))))
      (mail-save-draft s 1)
      (completing-read s (string-append "Send to " (string-join recipients ", ") "? ") '("no" "yes")
                       #:accept
                       (lambda (s choice)
                         (if (not (string=? (candidate-text choice) "yes")) (message! s "Not sent · draft saved")
                             (begin
                               (unless (string=? text (document-string (buffer-document b))) (error "Draft changed; review and confirm it again"))
                               (when (or (get st 'sending?) (get st 'sent?) (get st 'uncertain?)) (error "This draft has already been submitted"))
                               (put! st 'sending? #t) (set! %deliveries (+ %deliveries 1))
                               (set-option! 'read-only #t #:buffer b)
                               (spawn
                                (lambda ()
                                   (let ((token (uuid-v4)) (claimed? #f) (data-started? #f) (accepted? #f))
                                     (dynamic-wind
                                       (lambda () #f)
                                       (lambda ()
                                         (guard (e ((not (task-cancelled-condition? e))
                                                    (let* ((state (mail-store-draft-state db id))
                                                           (uncertain? (member state '("sending" "uncertain")))
                                                           (sent? (equal? state "sent")))
                                                      (put! st 'uncertain? (and uncertain? #t)) (put! st 'sent? sent?)
                                                      (set-option! 'read-only (or sent? (and uncertain? #t)) #:buffer b)
                                                      (message! s (cond (accepted? "SMTP accepted the message, but recording delivery failed · do not retry")
                                                                        (uncertain? "Delivery unsettled · inspect the draft and check the server before resolving")
                                                                        (sent? "Delivery was already recorded as sent")
                                                                        (else "Not submitted · draft kept · check SMTP host/credentials or another running send"))))))
                                           (call-with-mail-store-lease db
                                             (lambda ()
                                               (guard (e ((not (task-cancelled-condition? e))
                                                          (when (and claimed? (not accepted?))
                                                            (mail-store-finish-draft! db id token (if data-started? "uncertain" "draft")))
                                                          (raise e)))
                                                 (let* ((password (secret a 'smtp))
                                                        (security (mail-ref a 'smtp-security 'implicit-tls))
                                                        (port (mail-ref a 'smtp-port (if (eq? security 'starttls) 587 465))))
                                                   (unless (mail-store-claim-draft! db id saved-text token) (error "Draft was already claimed or changed"))
                                                   (set! claimed? #t)
                                                   (mail-submit! (mail-ref a 'smtp-host) port (mail-ref a 'smtp-user (mail-ref a 'user ""))
                                                                 password from recipients raw #:security security #:on-data (lambda () (set! data-started? #t))))
                                                 (set! accepted? #t)
                                                 (unless (mail-store-finish-draft! db id token "sent") (error "Delivery claim changed")))))
                                           (forget-contacts!)
                                           (put! st 'sent? #t)
                                           (message! s "Message accepted by your SMTP server · no automatic retry")))
                                       (lambda ()
                                         (put! st 'sending? #f) (set! %deliveries (- %deliveries 1))))))))))))))

;;; Clickable reader controls share exactly the keyboard commands.
(define-action mail-control (mail-use-control s control)
  "Use this mail reader or workspace control."
  (let ((action (car control)) (args (cdr control)))
    (when (and (pair? args) (number? (car args)))
      (put! (mail-state s) 'selected (car args)) (put! (mail-state s) 'reader-id (car args)))
    (case action
      ((reply) (mail-reply s 1)) ((star) (mail-star s 1)) ((archive) (mail-archive s 1))
      ((delete) (dispose-now! s 'delete))
      ((thread) (remember-state! (list (car args)) 'unread #f) (refresh! s)
                (move! s (lambda (p) 0)) (view-set-scroll! (session-view s) 0))
      ((source) (mail-source s 1)) ((back) (mail-back s 1)) ((groups) (mail-groups s 1))
      ((all) (open-view! s '(all #f #f))) ((dashboard) (mail-dashboard s 1))
      ((sync-status) (mail-sync-status s 1)) ((cancel-sync) (mail-cancel-sync s 1))
      ((details) (mail-toggle-details s 1)) ((quotes) (mail-toggle-quotes s 1))
      ((search) (mail-search s 1)) ((compose) (mail-compose s 1)) ((drafts) (mail-drafts s 1))
      ((sync) (mail-sync s 1)) ((quit) (mail-quit s 1))
      ((attachment)
       (let* ((m (selected-message s)) (attachments (mail-attachments (mail-parse (mail-ref m 'raw))))
              (a (list-ref attachments (cadr args)))
              (name (file-name (mail-ref a 'name "attachment"))))
         (read-file-name s "Save attachment (never executed): " (string-append (default-directory s) name)
                         (lambda (s path)
                           (when (file-exists? path) (error "Refusing to overwrite an existing file"))
                           (call-with-port (open-binary-output-file path) (lambda (p) (write-bytevector (mail-ref a 'bytes) p)))
                           (message! s (string-append "Saved attachment: " path)))))))))
