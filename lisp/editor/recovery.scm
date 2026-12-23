;;; Recovery and pending decisions (doc/operations.md, "Recovery"): an
;;; operation that failed offering recovery choices is a decision, pending
;;; until one of them settles it, it is dismissed, or none applies any
;;; more. Choosing one invokes its command with its arguments, as a child
;;; of the operation that failed, checked as any invocation is then: a
;;; choice expecting a document as it was is refused once it has changed.
;;; \\[decisions] lists them; \\[recover] chooses for the latest, which
;;; the echo area offers when it fails.
;;;
;;; A save refused, the file changed on disk, offers to overwrite the
;;; file (\\[overwrite-file]), to revert the buffer to it
;;; (\\[revert-buffer]), and to compare the two
;;; (\\[diff-buffer-with-file]).

(require "session.scm")
(require "keymaps.scm")
(require "dispatch.scm")
(require "modes.scm")
(require "commands.scm")
(require "targets.scm")
(require "files.scm")
(require "buffers.scm")
(require "minibuffer.scm")
(require "views.scm")
(require "diff.scm")
(require "operations.scm")
(require "operation-views.scm")
(require "requests.scm")
(require "remote.scm")

(provide decisions recover recovery-note pending-decisions choice-applicable choose-recovery! dismiss-decision!
         overwrite-file revert-buffer diff-buffer-with-file
         open-file-discarding-journal open-file-recovering-journal diff-journal-with-file
         journals prune-empty-journals)

(define (serial r) (operation-serial (record-operation r)))

;; The choices of R that settle it.
(define (settling r) (filter choice-settles? (record-choices r)))

(define (settled-text r)
  (let ((by (record-settled r)))
    (cond ((eq? by 'dismissed) "it was dismissed")
          ((pair? by) "a choice of it is being checked")
          ((find-operation-record by)
           => (lambda (c)
                (string-append "operation " (number->string by) " "
                               (if (record-pending? c) "is settling it" "settled it"))))
          (else (string-append "operation " (number->string by) " settled it")))))

(define (choice-applicable s r c)
  "Return #t if the choice C of R's failure can be chosen in session S.
Else why not: R is settled, or invoking C's command with its arguments
would be refused now (what it expects changed since)."
  (cond ((and (choice-settles? c) (record-settled r)) (settled-text r))
        (else (guard (e (#t (error-text e)))
                (invoke s (choice-command c) (choice-arguments c) #:mode 'check)
                #t))))

(define (pending-decisions s)
  "Return the records of the operations whose failure is undecided.
Newest first: those that failed offering choices that settle them, not
settled or dismissed, of which one at least applies in session S now."
  (filter (lambda (r)
            (and (pair? (settling r))
                 (not (record-settled r))
                 (any (lambda (c) (eq? #t (choice-applicable s r c))) (settling r))))
          (kept-operation-records)))

(define (choose-recovery! s r c)
  "Choose C, a recovery choice of R's failure, in session S.
Its command is invoked with its arguments, as a child of R's operation,
run for the current principal, who must be the user or the principal R
ran for. A choice that settles R does so once: it takes R before its
invocation is checked, which may wait, so that another chosen meanwhile,
or the same again, is refused; if it is refused or fails, R is open
again. Return what the command returns."
  (let ((who (current-principal)))
    (unless (or (equal? who "user") (equal? who (record-principal r)))
      (error "Only the user, or who it ran for, chooses how an operation recovers" (serial r)))
    (when (and (choice-settles? c) (record-settled r))
      (error (string-append "Operation " (number->string (serial r)) " is settled: " (settled-text r))))
    ;; This choosing's claim on R, until its operation starts.
    (let* ((claim (list 'choosing)) (held claim))
      (when (choice-settles? c) (set-record-settled! r claim))
      (guard (e (#t
                 ;; Refused or failed: the decision is open again, unless
                 ;; something else settled it meanwhile.
                 (when (and (choice-settles? c) (eqv? (record-settled r) held)) (set-record-settled! r #f))
                 (raise e)))
        (invoke s (choice-command c) (choice-arguments c)
                #:principal who #:parent (record-operation r)
                #:started (lambda (cr)
                            (when (choice-settles? c)
                              (set! held (serial cr))
                              (set-record-settled! r held))))))))

(define (dismiss-decision! r)
  "Leave R's failure undecided for good: it is no longer pending."
  (unless (record-settled r) (set-record-settled! r 'dismissed)))

;; Ask in session S which of R's choices to take, then take it.
(define (choose-from! s r)
  (let ((cs (record-choices r)))
    (if (null? cs)
        (message! s "It offers no choices")
        (completing-read
         s (string-append "Recover " (number->string (serial r)) " " (symbol->string (record-command r)) ": ")
         (map (lambda (c)
                (let ((why (choice-applicable s r c)))
                  (candidate (choice-label c)
                             #:annotation (if (eq? why #t) (choice-doc c) (string-append "(not now: " why ")")))))
              cs)
         #:accept (lambda (s cand)
                    (let ((c (find (lambda (c) (string=? (choice-label c) (candidate-text cand))) cs)))
                      (if c
                          (guard (e (#t (failed! s 'recover e)))
                            (choose-recovery! s r c))
                          (message! s "Not one of its choices"))))))))

;;; Commands

(define-command (recover s n)
  "Choose how the latest failure offering choices goes on.
A save refused, say, offers to overwrite the file, to revert the
buffer, or to compare them. \\[decisions] lists every failure
undecided."
  (let ((ds (pending-decisions s)))
    (if (null? ds)
        (message! s "Nothing to recover: no failure is undecided")
        (choose-from! s (car ds)))))

(define (decision-row s r)
  (row (string-append (number->string (serial r)) " ")
       (list (list (symbol->string (record-command r)) 'function))
       (if (record-condition r) (list "  " (list (record-condition r) 'error)) "")
       (string-append "  " (string-join (map choice-label (record-choices r)) ", "))
       #:key (serial r)
       #:target (target 'decision r)))

(define-command (decisions s n)
  "List the failures undecided, newest first: what each offers.
RET chooses for one; \\[act-at-point] offers dismissing it or
inspecting its operation too."
  (show-view! s "*decisions*" (lambda (s) (map (lambda (r) (decision-row s r)) (pending-decisions s)))))

(define-action decision (choose-decision s r)
  "Choose one of what the failure offers."
  (choose-from! s r))

(define-action decision (dismiss-decision s r)
  "Leave the failure undecided: it is no longer listed."
  (dismiss-decision! r)
  (message! s (string-append "Dismissed operation " (number->string (serial r)))))

(define-action decision (inspect-decision s r)
  "Show the operation that failed."
  (inspect-operation s r))

(define-action operation (recover-operation s r)
  "Choose one of what the operation's failure offers."
  (choose-from! s r))

(define (recovery-note e key)
  "Return what a failure's message adds: the choices of E, on KEY.
E is the condition; \"\" when it offers none that settle it. The
application adds it to failures' messages (main.scm)."
  (if (null? (filter choice-settles? (condition-choices e)))
      ""
      (string-append " (" key ": " (string-join (map choice-label (condition-choices e)) ", ") ")")))

;;; What a refused save offers

(define (async-recovery-document? document)
  (let ((path (document-path document)))
    (and path (or (document-codec document) (remote-path? path)) #t)))

(define-command (overwrite-file s document)
  "Write DOCUMENT to its file, replacing what the file has now.
What changed in the file since it was read is lost. Chosen after a
save was refused, it writes the text the buffer had then; refused
once the buffer has changed since."
  #:arguments '((document document #:doc "The document to write; with a revision, as it was then."))
  #:effects '(external)
  (save-document-in-session! s document 'overwrite-file #:overwrite #t))

(define-command (revert-buffer s document)
  "Replace DOCUMENT's text with its file's, unsaved edits too.
It is one edit, which undo takes back. Chosen after a save was refused,
it is refused once the buffer has changed since."
  #:arguments '((document document #:doc "The document to revert; with a revision, as it was then."))
  #:effects '(edit)
  (if (not (async-recovery-document? document))
      (message! s (if (revert-document! document)
                      (string-append "Reverted to " (document-path document) " (undo takes it back)")
                      "The buffer has the file's text already"))
      (let* ((op (current-operation))
             (attached-at-start? (and (memq s (attached-sessions)) #t))
             (valid? (lambda () (or (not attached-at-start?) (and (memq s (attached-sessions)) #t)))))
        (when (valid?)
          (message! s (string-append (if (document-private? document) "Decrypting " "Reading ")
                                     (abbreviate-path (document-path document)) "...")))
        (spawn-held
         (lambda ()
           (guard (e ((cancelled-condition? e)
                      (when (valid?) (message! s "Revert cancelled"))
                      (raise e))
                     (#t
                      (when op (operation-failed! op e))
                      (when (valid?) (failed! s 'revert-buffer e))))
             (let ((changed (revert-document! document)))
               (when (valid?)
                 (message! s (if changed
                                 (string-append "Reverted to " (document-path document) " (undo takes it back)")
                                 "The buffer has the file's text already"))))))))))

(define (show-diff-against-file! s document file-contents)
  (let* ((path (document-path document))
         (priv? (document-private? document))
         (text (unified-diff file-contents (document-string document)
                             #:from (string-append path " (file)") #:to (string-append path " (buffer)")))
         (existing (buffer-named "*diff*"))
         (b (cond (priv?
                   (let ((doc (make-document "")))
                     (mark-document-private! doc)
                     (make-generated-buffer! "*diff*" doc 'diff-mode)))
                  ((and existing (not (document-private? (buffer-document existing))))
                   existing)
                  (else
                   (make-generated-buffer! "*diff*" (make-document "") 'diff-mode))))
         (d (buffer-document b)))
    ;; The editor's own text, as *Messages*: changed in no operation.
    (without-operation
     (lambda () (view-edit! (make-view d "diff") (list (list 0 (document-length d) (if (string=? text "") "No differences.\n" text))) "new")))
    (display-buffer! s d)))

(define-command (diff-buffer-with-file s document)
  "Show what differs between DOCUMENT's text and its file's.
In *diff* beside the focused pane: lines with - are the file's, with +
the buffer's."
  #:arguments '((document document #:doc "The document to compare with its file."))
  #:effects '(read)
  (if (not (async-recovery-document? document))
      (show-diff-against-file! s document (file-text document))
      (let* ((op (current-operation))
             (attached-at-start? (and (memq s (attached-sessions)) #t))
             (valid? (lambda () (or (not attached-at-start?) (and (memq s (attached-sessions)) #t)))))
        (when (valid?)
          (message! s (string-append (if (document-private? document) "Decrypting " "Reading ")
                                     (abbreviate-path (document-path document)) "...")))
        (spawn-held
         (lambda ()
           (guard (e ((cancelled-condition? e)
                      (when (valid?) (message! s "Compare cancelled"))
                      (raise e))
                     (#t
                      (when op (operation-failed! op e))
                      (when (valid?) (failed! s 'diff-buffer-with-file e))))
             (let ((contents (file-text document)))
               (when (valid?)
                 (show-diff-against-file! s document contents)
                 (message! s (string-append "Compared " (abbreviate-path (document-path document))))))))))))

;;; What a journal mismatch offers

(define-command (open-file-discarding-journal s file journal alias digest)
  "Drop FILE's stale edit journal and open FILE as it is on disk."
  #:arguments '((file file #:doc "The file whose stale journal to discard.")
                (journal (or (one-of #f) (string #:min 1)) #:default #f #:doc "Optional explicit journal path.")
                (alias (or (one-of #f) (string #:min 1)) #:default #f #:doc "Optional legacy alias path.")
                (digest (or (one-of #f) (string #:min 1)) #:default #f #:doc "Optional expected journal digest."))
  #:effects '(external)
  (let ((d (open-file-discarding-journal! file #:journal-path journal #:alias alias #:digest digest)))
    (show-document! s d)
    (message! s (string-append "Discarded stale journal and opened " (abbreviate-path (document-path d))))))

(define-command (open-file-recovering-journal s file journal alias digest)
  "Open FILE with its stale journal's edits as unsaved changes.
The buffer is marked modified against the file on disk: save to write
the recovered text, or undo to return to the file on disk."
  #:arguments '((file file #:doc "The file whose journaled edits to recover.")
                (journal (or (one-of #f) (string #:min 1)) #:default #f #:doc "Optional explicit journal path.")
                (alias (or (one-of #f) (string #:min 1)) #:default #f #:doc "Optional legacy alias path.")
                (digest (or (one-of #f) (string #:min 1)) #:default #f #:doc "Optional expected journal digest."))
  #:effects '(edit)
  (let ((d (open-file-recovering-journal! file #:journal-path journal #:alias alias #:digest digest)))
    (show-document! s d)
    (message! s (string-append "Recovered unsaved edits for " (abbreviate-path (document-path d))
                               " (save to write, undo to revert to disk)"))))

(define-command (diff-journal-with-file s file journal alias)
  "Show what differs between FILE on disk and its stale edit journal.
In *diff* beside the focused pane: lines with - are the file on disk,
with + the recovered journal edits."
  #:arguments '((file file #:doc "The file to compare with its journal.")
                (journal (or (one-of #f) (string #:min 1)) #:default #f #:doc "Optional explicit journal path.")
                (alias (or (one-of #f) (string #:min 1)) #:default #f #:doc "Optional legacy alias path."))
  #:effects '(read)
  (let* ((pair (classify-plain-local-for-recovery file #:alias alias))
         (canon (car pair))
         (effective-alias (cdr pair))
         (recovered (or (journal-recovered-text canon #:journal-path journal #:alias effective-alias)
                        (error (string-append (abbreviate-path canon) ": journal has no base snapshot to compare"))))
         (raw (%read-file-bytes canon #f))
         (disk-text (if raw (utf8->string raw) ""))
         (text (unified-diff disk-text recovered
                             #:from (string-append canon " (file)")
                             #:to (string-append canon " (journal)")))
         (existing (buffer-named "*diff*"))
         (b (if (and existing (not (document-private? (buffer-document existing))))
                existing
                (make-generated-buffer! "*diff*" (make-document "") 'diff-mode)))
         (d (buffer-document b)))
    (without-operation
     (lambda ()
       (view-edit! (make-view d "diff")
                   (list (list 0 (document-length d) (if (string=? text "") "No differences.\n" text)))
                   "new")))
    (display-buffer! s d)))

;;; Listing and pruning edit journals

(define (journal-status entry)
  (let ((ds (dict-ref entry "disk-status" "unknown")))
    (cond ((dict-ref entry "unreadable" #f) (list "unreadable" 'error))
          ((dict-ref entry "locked" #f) (list "active" 'keyword))
          ((= (dict-ref entry "tx-count" 0) 0) (list "empty" 'comment))
          ((equal? ds "conflict") (list "conflict" 'error))
          ((equal? ds "matches") (list "unsaved" 'warning))
          ((not (dict-ref entry "path" #f)) (list "legacy" 'comment))
          (else (list "unknown" 'comment)))))

(define (journal-rank entry)
  (let ((ds (dict-ref entry "disk-status" "unknown")))
    (cond ((and (not (dict-ref entry "locked" #f))
                (> (dict-ref entry "tx-count" 0) 0)
                (equal? ds "conflict")) 0)
          ((dict-ref entry "unreadable" #f) 1)
          ((> (dict-ref entry "tx-count" 0) 0) 2)
          ((dict-ref entry "locked" #f) 3)
          (else 4))))

(define (journal-row entry)
  (let* ((jpath (dict-ref entry "journal" ""))
         (fpath (dict-ref entry "path" #f))
         (tx (dict-ref entry "tx-count" 0))
         (status (journal-status entry))
         (label (if fpath (abbreviate-path fpath) (string-append "<legacy: " (file-name jpath) ">"))))
    (row (list status "  ")
         (list (list label (if fpath 'string 'comment)))
         (string-append "  " (number->string tx) " tx"
                        (if (dict-ref entry "has-base-text" #f) "" " (no snapshot)"))
         #:key jpath
         #:target (target 'journal entry))))

(define-command (journals s n)
  "List edit journals in the state directory, conflicts first.
RET opens the file; \\[act-at-point] offers comparing or deleting an
unlocked journal. \\[prune-empty-journals] removes empty unlocked ones."
  (show-view! s "*journals*"
              (lambda (s)
                (let ((entries (sort (list-journals)
                                     (lambda (a b)
                                       (let ((ra (journal-rank a)) (rb (journal-rank b)))
                                         (if (= ra rb)
                                             (> (or (dict-ref a "timestamp" #f) 0)
                                                (or (dict-ref b "timestamp" #f) 0))
                                             (< ra rb)))))))
                  (if (null? entries)
                      (list (row "No edit journals on disk." #:key "empty"))
                      (map journal-row entries))))))

(define-action journal (open-journal-file s entry)
  "Open the file this journal belongs to."
  (let ((path (dict-ref entry "path" #f)))
    (if path
        (file-visit! s path)
        (message! s (string-append "Legacy journal has no recorded file path: " (dict-ref entry "journal" ""))))))

(define-action journal (compare-journal-entry s entry)
  #:key "c"
  "Compare this journal's recovered edits with the file on disk."
  (let ((path (dict-ref entry "path" #f))
        (jpath (dict-ref entry "journal" #f)))
    (if (and path (dict-ref entry "has-base-text" #f))
        (invoke s 'diff-journal-with-file
                (if (string? jpath) (dict "file" path "journal" jpath) (dict "file" path)))
        (message! s "This journal has no base snapshot to compare"))))

(define-action journal (delete-journal-entry s entry)
  #:key "d"
  "Delete this journal if it is not locked by a running editor."
  (let ((jpath (dict-ref entry "journal" "")))
    (if (dict-ref entry "locked" #f)
        (message! s "Cannot delete an active locked journal")
        (begin
          (delete-journal! jpath)
          (refresh-view! s "*journals*")
          (message! s (string-append "Deleted journal " (file-name jpath)))))))

(define-command (prune-empty-journals s n)
  "Delete all unlocked edit journals with no unsaved transactions."
  (let ((removed (prune-empty-journals!)))
    (refresh-view! s "*journals*")
    (message! s (string-append "Pruned " (number->string removed) " empty journal(s)"))))
