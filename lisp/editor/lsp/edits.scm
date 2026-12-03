;;; Edits a server sends: a workspace edit, a document's text edits.

;; TEXT-EDITS of document D, their positions those of D's text at
;; REVISION (as LS counts them), as offsets of that text: (from to text),
;; in order, two inserted at one place as the server gave them.
(define (text-edit-offsets ls d revision text-edits)
  (let* ((points (append-map (lambda (e) (let ((r (dict-ref e "range")))
                                           (list (point-of (dict-ref r "start")) (point-of (dict-ref r "end")))))
                             text-edits))
         (offsets (or (document-lsp-offsets d revision (lsp-session-encoding ls) points)
                      (error "lsp: the text the edits were made against is gone"))))
    (let loop ((es text-edits) (os offsets) (out '()))
      (if (null? es)
          (sort (reverse out) (lambda (a b) (< (car a) (car b))))
          (loop (cdr es) (cddr os) (cons (list (car os) (cadr os) (dict-ref (car es) "newText" "")) out))))))

;; The view a server's edits of D are made through: the user's through
;; their view of its buffer, their own undo; another principal's (an
;; agent's) through a view of its own.
(define (edit-view d)
  (let ((b (document-buffer d)) (principal (current-principal)))
    (if (and b (equal? principal "user"))
        (or (buffer-view b) (make-view d principal))
        (make-view d principal))))

;; Apply TEXT-EDITS to document D, of its text at REVISION, as the user's
;; one undoable change.
(define (apply-text-edits! ls d revision text-edits)
  (unless (null? text-edits)
    (let ((v (edit-view d)))
      (check-editable! v)
      (view-edit-at! v revision (text-edit-offsets ls d revision text-edits) "new"))))

;; EDIT, a WorkspaceEdit, as its changes in order: each (index uri
;; version text-edits), INDEX its place (in documentChanges, for the
;; server's failedChange), VERSION a number or null; or (index #f kind)
;; for creating, renaming or deleting a file.
(define (workspace-changes edit)
  (let ((document-changes (as-list (dict-ref edit "documentChanges" #())))
        (changes (let ((c (dict-ref edit "changes" #f))) (if (dict? c) (dict->alist c) '()))))
    (if (pair? document-changes)
        (let loop ((cs document-changes) (i 0) (out '()))
          (if (null? cs)
              (reverse out)
              (let ((c (car cs)))
                (loop (cdr cs) (+ i 1)
                      (cons (if (dict-contains? c "textDocument")
                                (list i (dict-ref (dict-ref c "textDocument") "uri")
                                      (dict-ref (dict-ref c "textDocument") "version" 'null) (as-list (dict-ref c "edits" #())))
                                (list i #f (dict-ref c "kind" "?")))
                            out)))))
        (let loop ((cs changes) (i 0) (out '()))
          (if (null? cs)
              (reverse out)
              (loop (cdr cs) (+ i 1) (cons (list i (car (car cs)) 'null (as-list (cdr (car cs)))) out)))))))

;; A file's part of a planned workspace edit: the first change naming
;; it, its document, the view to edit it through, the revision its edits
;; are of, and the edits, offsets of that revision's text.
(define-record-type planned
  (make-planned index path document view revision edits)
  planned?
  (index planned-index)
  (path planned-path)
  (document planned-document)
  (view planned-view)
  (revision planned-revision)
  (edits planned-edits set-planned-edits!))

;; Plan EDIT from session LS's server, changing nothing: two values, the
;; plan (a planned per file) and what is wrong with it, each (index
;; why), every problem found, not only the first. A change naming no
;; version is of the text the server had: for a file in REVISIONS
;; (path . revision), taken when it was asked, that revision's; else
;; the one last sent it; else, the file being none of the server's, the
;; file as it is — refused if the buffer has changes it has not seen.
(define (plan-workspace-edit ls edit revisions)
  (let loop ((changes (workspace-changes edit)) (plan '()) (problems '()))
    (if (null? changes)
        (values (reverse plan) (reverse problems))
        (let* ((change (car changes)) (index (car change)))
          (guard (e (#t (loop (cdr changes) plan (cons (list index (error-text e)) problems))))
            (unless (cadr change)
              (error (string-append "lsp: " (let ((kind (caddr change)))
                                              (cond ((equal? kind "create") "creating")
                                                    ((equal? kind "rename") "renaming")
                                                    ((equal? kind "delete") "deleting")
                                                    (else "changing")))
                                    " files is not supported")))
            (let* ((path (or (uri-file-path (cadr change)) (error "lsp: not a file:" (cadr change))))
                   (open (find (lambda (b) (equal? (document-path (buffer-document b)) path)) (buffer-list)))
                   (_ (unless (or open (remote-path? path) (file-exists? path)) (error "lsp: no such file:" path)))
                   (d (file-document path))
                   (version (caddr change))
                   (t (tracked-in ls d))
                   (revision (cond ((number? version) version)
                                   ((assoc path revisions) => cdr)
                                   ((and t (tracked-sent t)))
                                   ((document-dirty? d)
                                    (error "lsp: the server edited the saved file, not the buffer's changes:" (abbreviate-path path)))
                                   (else (document-revision d))))
                   (b (document-buffer d))
                   (edits (text-edit-offsets ls d revision (cadddr change)))
                   (same (find (lambda (p) (equal? (planned-path p) path)) plan)))
              (when (and b (option b 'read-only)) (error "lsp: read-only:" (abbreviate-path path)))
              (cond ((null? edits) (loop (cdr changes) plan problems))
                    (same
                     (unless (= (planned-revision same) revision)
                       (error "lsp: two versions of one file:" (abbreviate-path path)))
                     (set-planned-edits! same (sort (append (planned-edits same) edits) (lambda (a b) (< (car a) (car b)))))
                     (view-rebase-at (planned-view same) revision (planned-edits same))
                     (loop (cdr changes) plan problems))
                    (else
                     (let ((v (edit-view d)))
                       ;; Refused now as it would be when made: edits
                       ;; overlapping, or text changed under them since.
                       (view-rebase-at v revision edits)
                       (loop (cdr changes) (cons (make-planned index path d v revision edits) plan) problems))))))))))

;; Apply EDIT, all or none: (ok . files changed), or (failed index why),
;; INDEX the change that failed.
(define (apply-workspace-edit ls edit revisions)
  (let-values (((plan problems) (plan-workspace-edit ls edit revisions)))
    (if (pair? problems)
        (begin
          (for-each (lambda (p) (log-message! (string-append "lsp: not applied: " (cadr p)))) problems)
          (cons 'failed (car problems)))
        (guard (e (#t (let* ((why (error-text e))
                             ;; "views-edit-at!: K: why": the K-th planned.
                             (rest (and (string-prefix? "views-edit-at!: " why) (substring why 16 (string-length why))))
                             (colon (and rest (string-contains rest ": ")))
                             (k (and colon (string->number (substring rest 0 colon))))
                             (p (and k (< k (length plan)) (list-ref plan k))))
                        (log-message! (string-append "lsp: not applied: " why))
                        (list 'failed (if p (planned-index p) 0)
                              (if p (string-append (abbreviate-path (planned-path p)) ": " (substring rest (+ colon 2) (string-length rest))) why)))))
          (views-edit-at! (map (lambda (p) (list (planned-view p) (planned-revision p) (planned-edits p))) plan) "new")
          ;; A file changed is a buffer to see and save.
          (for-each (lambda (p) (add-buffer! (planned-document p))) plan)
          (cons 'ok (length plan))))))

(define (run-lsp-apply-workspace-edit! ls edit revisions)
  (let ((r (apply-workspace-edit ls edit revisions)))
    (if (eq? (car r) 'ok) (cdr r) (error (caddr r)))))

;;; Rename, format, code actions

;; The name around POS in D: letters, digits and underscores, as most
;; languages a server serves spell one.
(define (name-span d pos)
  (let ((name? (lambda (p) (let ((c (string-ref (document-substring d p (next-grapheme d p)) 0)))
                             (or (char-alphabetic? c) (char-numeric? c) (char=? c #\_))))))
    (list (let back ((p pos)) (if (and (> p 0) (name? (prev-grapheme d p))) (back (prev-grapheme d p)) p))
          (let on ((p pos)) (if (and (< p (document-length d)) (name? p)) (on (next-grapheme d p)) p)))))

;; Run (PRODUCE) in a task; give (DELIVER result) in S, a failure said.
(define (asking s what produce deliver)
  (message! s what)
  (request! (or (sget s 'lsp-slot) (let ((slot (make-request-slot))) (sset! s 'lsp-slot slot) slot))
            produce (lambda (r) (message! s #f) (deliver r)) #:fail (lambda (e) (message! s (error-text e)))))

;; What the server has of each of LS's documents: (path . revision).
(define (sent-revisions ls)
  (filter-map (lambda (t) (and (tracked-sent t) (cons (tracked-path t) (tracked-sent t)))) (hash-table-values (session-documents ls))))

;; The name at L now, as the text spells it there ("" for none).
(define (name-at-location l)
  (let* ((d (location-document l)) (span (name-span d (location-position l))))
    (document-substring d (car span) (cadr span))))

;; The session renaming in D: the first of its buffer's that can.
(define (rename-session d)
  (let* ((b (document-buffer d)) (all (if b (sessions-with b "renameProvider") '())))
    (if (pair? all) (car all) (error "No language server here renames"))))

;; Read the new name: the server is asked first what is renamed at AT,
;; and says where (prepareRename) — or that nothing is, and nothing is
;; asked; its placeholder is the name to edit.
(define (read-new-name s args k)
  (let* ((at (dict-ref args 'at)) (d (location-document at)) (ls (rename-session d)))
    (asking s "Renaming…"
            (lambda () (rename-target ls d (location-position at) (document-revision d)))
            (lambda (target)
              (let ((old (list-ref target 3)))
                (completing-read s (string-append "Rename " old " to: ") '()
                                 #:initial old #:require-match #f
                                 #:accept (lambda (s c) (k (candidate-text c)))))))))

(define (run-lsp-rename! s at new-name name)
  (let ((d (location-document at)) (old (name-at-location at)))
    (unless (or (string=? name "") (string=? name old))
      (error "The name changed while the new one was read; rename again"))
    (let ((ls (rename-session d)))
      (asking s "Renaming…"
              (lambda () (rename! ls d (rename-target ls d (location-position at) (document-revision d)) new-name))
              (lambda (files)
                (message! s (string-append (if (and (current-operation) (operation-staged? (current-operation))) "Staged rename of " "Renamed ")
                                           old " to " new-name " in " (number->string files)
                                           (if (= files 1) " file" " files"))))))
    #t))

;; What is renamed at POS of D as of REVISION, as session LS's server says
;; (prepareRename), or the name there where it says nothing of it:
;; (from to revision old was), FROM and TO of D's text at REVISION, OLD
;; the name to edit, WAS the text from FROM to TO then. An error where
;; the server says nothing is renamed there.
(define (rename-target ls d pos revision)
  (let* ((asked (and (await-ready ls) (lsp-session-capability ls "renameProvider" "prepareProvider")
                     (lsp-document-request ls d "textDocument/prepareRename"
                                           (lambda (r) (lsp-text-document-position ls d (or (document-map-position d pos revision)
                                                                                            (error "lsp: the text renamed in is gone"))))
                                           #:on-error (lambda (code message)
                                                        (if (= code -32601) 'unsupported (error message))))))
         (answer (and asked (cdr asked)))
         (now (document-revision d))
         (here (lambda ()
                 (let* ((at (or (document-map-position d pos revision) (error "lsp: the text renamed in is gone")))
                        (span (name-span d at)))
                   (when (= (car span) (cadr span)) (error "No name here to rename"))
                   (let ((text (document-substring d (car span) (cadr span))))
                     (list (car span) (cadr span) now text text))))))
    (cond ((or (not asked) (eq? answer 'unsupported) (and (dict? answer) (dict-contains? answer "defaultBehavior"))) (here))
          ((not (dict? answer)) (error "Nothing here can be renamed"))
          (else
           (let* ((range (if (dict-contains? answer "range") (dict-ref answer "range") answer))
                  (span (or (lsp-range-positions ls d range #:revision (car asked)) (error "lsp: the text renamed in is gone")))
                  (text (document-substring d (car span) (cadr span))))
             (list (car span) (cadr span) now (let ((p (dict-ref answer "placeholder" #f))) (if (string? p) p text)) text))))))

;; Rename TARGET, from `rename-target`, of D to NEW, by session LS's
;; server: refused if its text changed since. Return the files changed.
(define (rename! ls d target new)
  (let* ((revision (list-ref target 2))
         (from (document-map-position d (car target) revision))
         (to (document-map-position d (cadr target) revision))
         (was (list-ref target 4)))
    (unless (and from to (equal? (document-substring d from to) was))
      (error "The name changed while the new one was read; rename again"))
    (let* ((revisions '())
           (asked (lsp-document-request ls d "textDocument/rename"
                                        (lambda (r)
                                          ;; The revisions of every document as the server
                                          ;; has them as it is asked: its edit is of those.
                                          (set! revisions (sent-revisions ls))
                                          (dict-set (lsp-text-document-position ls d from) "newName" new)))))
      (unless asked (error "The language server ended"))
      (if (eq? (cdr asked) 'null)
          (error "The language server renamed nothing")
          (run-lsp-apply-workspace-edit! ls (cdr asked) revisions)))))

;; What a server is told to format with, of buffer B's options.
(define (formatting-options b)
  (let ((tab-size (or (option b 'lsp-format-tab-size) (option b 'indent-width)))
        (insert-spaces (let ((v (option b 'lsp-format-insert-spaces)))
                         (if (eq? v 'inherit) (not (option b 'indent-tabs)) v))))
    (dict "tabSize" tab-size "insertSpaces" insert-spaces)))

;; Format document D, or its text from FROM to TO, by the first server
;; of its buffer doing so, in session S.
(define (format! s d from to)
  (let ((b (document-buffer d)))
    (asking s "Formatting…"
            (lambda ()
              (let ((found (if from
                               (ask-first d "documentRangeFormattingProvider" "textDocument/rangeFormatting"
                                          (lambda (ls)
                                            (dict "textDocument" (lsp-text-document d)
                                                  "range" (dict "start" (lsp-position ls d from) "end" (lsp-position ls d to))
                                                  "options" (formatting-options b))))
                               (ask-first d "documentFormattingProvider" "textDocument/formatting"
                                          (lambda (ls)
                                            (dict "textDocument" (lsp-text-document d) "options" (formatting-options b)))))))
                (unless found (error "No language server here formats"))
                ;; As the server gives them, those outside the region too.
                (apply-text-edits! (found-session found) d (found-revision found) (as-list (found-answer found)))))
            (lambda (r) (message! s "Formatted")))))

(define (formats? b capability)
  (any (lambda (ls) (lsp-session-capability ls capability)) (lsp-buffer-sessions b)))

(define (run-lsp-format-buffer! s n)
  (format! s (doc s) #f #f))

(define (run-lsp-format! s n)
  (let* ((d (doc s)) (b (or (current-buffer s) (error "No buffer")))
         (regions (if (sget s 'extend)
                      (filter-map (lambda (r) (and (not (= (car r) (cadr r))) (list (min (car r) (cadr r)) (max (car r) (cadr r)))))
                                  (ranges s))
                      '())))
    (cond ((null? regions) (format! s d #f #f))
          ((pair? (cdr regions)) (error "Formatting more than one region is not done yet"))
          (else
           ;; What the servers do is known once they are ready.
           (asking s "Formatting…"
                   (lambda () (for-each await-ready (lsp-buffer-sessions b)) #t)
                   (lambda (ready)
                     (cond ((formats? b "documentRangeFormattingProvider")
                            (sset! s 'extend #f)
                            (format! s d (car (car regions)) (cadr (car regions))))
                           ((formats? b "documentFormattingProvider")
                            (completing-read s "The server formats only whole buffers. Format the whole buffer? " '("yes" "no")
                                             #:accept (lambda (s c)
                                                        (when (equal? (candidate-text c) "yes")
                                                          (sset! s 'extend #f)
                                                          (format! s d #f #f)))))
                           (else (message! s "No language server here formats")))))))))

;; The diagnostics from FROM to TO as their server said them, for the
;; code actions on them.
(define (code-action-context d from to)
  (dict "diagnostics" (filter-map (lambda (x) (and (<= (car x) to) (>= (cadr x) from) (list-ref x 5)))
                                  (document-diagnostics d))
        "triggerKind" 1))

(define (run-lsp-code-actions! s n)
  (let* ((d (doc s)) (r (list-ref (ranges s) (view-primary (session-view s))))
         (from (min (car r) (cadr r))) (to (max (car r) (cadr r))))
    (asking s "Asking for actions…"
            (lambda ()
              (let* ((revisions '())
                     (found (ask-first d "codeActionProvider" "textDocument/codeAction"
                                      (lambda (ls)
                                        ;; Their edits are of the text the server has.
                                        (set! revisions (sent-revisions ls))
                                        (dict "textDocument" (lsp-text-document d)
                                              "range" (dict "start" (lsp-position ls d from) "end" (lsp-position ls d to))
                                              "context" (code-action-context d from to))))))
                (and found (list (found-session found) revisions (as-list (found-answer found))))))
            (lambda (found)
              (if (or (not found) (null? (caddr found)))
                  (message! s "No actions here")
                  (let ((ls (car found)) (revisions (cadr found)))
                    (completing-read s "Action: "
                                     ;; Each candidate holds its action: two of one
                                     ;; title are two actions.
                                     (map (lambda (a) (candidate (dict-ref a "title" "?")
                                                                 #:annotation (let ((k (dict-ref a "kind" #f))) (if (string? k) k ""))
                                                                 #:target (target 'code-action a)))
                                          (caddr found))
                                     #:accept (lambda (s c)
                                                (let ((action (target-value (candidate-target c))))
                                                  (asking s "Acting…"
                                                          (lambda () (do-code-action! ls action revisions))
                                                          (lambda (r) (message! s (candidate-text c)))))))))))))

;; Do ACTION, a CodeAction or a Command: its edit (resolved first if it
;; comes without), then its command. REVISIONS are what the server had
;; when it gave the action, (path . revision): its edit is of those,
;; unless resolved, then of what it had then.
(define (do-code-action! ls action revisions)
  (let* ((resolve (and (not (dict-contains? action "edit")) (dict-contains? action "data")
                       (lsp-session-capability ls "codeActionProvider" "resolveProvider")))
         (action (if resolve
                     (lsp-request ls "codeAction/resolve" action #:sent (lambda () (set! revisions (sent-revisions ls))))
                     action))
         (edit (dict-ref action "edit" #f))
         (command (dict-ref action "command" #f)))
    (when (dict? edit) (run-lsp-apply-workspace-edit! ls edit revisions))
    (when (or (dict? command) (string? command)) (note-effect! 'external))
    (cond ((dict? command)
           (lsp-request ls "workspace/executeCommand"
                        (dict "command" (dict-ref command "command") "arguments" (dict-ref command "arguments" #()))))
          ((string? command)
           (lsp-request ls "workspace/executeCommand" (dict "command" command "arguments" (dict-ref action "arguments" #())))))))


;;; Following buffers

(define (unique-strings xs)
  (let loop ((xs xs) (acc '()))
    (cond ((null? xs) (reverse acc))
          ((member (car xs) acc) (loop (cdr xs) acc))
          (else (loop (cdr xs) (cons (car xs) acc))))))

(define (on-file-buffer-added s b)
  (when (and (option b 'lsp-auto) (not (document-private? (buffer-document b))))
    (let* ((path (document-path (buffer-document b)))
           (local? (and path (not (remote-path? path))))
           (dir (and local? (directory-of path)))
           (roots (if local?
                      (unique-strings
                       (cons dir (map (lambda (srv) (car (server-root srv path)))
                                      (servers-for b))))
                      '()))
           (need-warm (filter execution-site-needs-eval? roots)))
      (if (pair? need-warm)
          (spawn (lambda ()
                   (guard (e ((task-cancelled-condition? e) (raise e))
                             (#t #f))
                     (for-each (lambda (r)
                                 (execution-site-env-snapshot (execution-site-for r #:policy 'project)))
                               need-warm)
                     (when (and (memq b (buffer-list))
                                (option b 'lsp-auto)
                                (not (document-private? (buffer-document b))))
                       (lsp-attach! b #:quiet #t)))))
          (lsp-attach! b #:quiet #t)))))

(define (on-buffer-killed s b)
  (let ((path (document-path (buffer-document b))))
    (when path
      (for-each (lambda (ls)
                  (let ((t (hash-table-ref/default (session-documents ls) path #f)))
                    (when t (close-tracked! ls t))))
                (hash-table-values %sessions)))))

(define (on-document-saved s d)
  (let ((path (document-path d)) (text (document-string d)))
    (for-each (lambda (ls)
                (let ((t (and (eq? (session-state ls) 'ready) (hash-table-ref/default (session-documents ls) path #f)))
                      (save (wants-save? ls)))
                  (when (and t save (tracked-sent t))
                    (with-lock t
                      (lambda ()
                        (sync-now! ls t)
                        (lsp-notify ls "textDocument/didSave"
                                    (if (and (dict? save) (eq? (dict-ref save "includeText" #f) #t))
                                        (dict "textDocument" (dict "uri" (file-uri path)) "text" text)
                                        (dict "textDocument" (dict "uri" (file-uri path))))))))))
              (hash-table-values %sessions))))

(define (on-document-moved s d)
  (for-each (lambda (ls)
              (for-each (lambda (t)
                          (when (and (eq? (tracked-document t) d) (not (equal? (tracked-path t) (document-path d))))
                            (close-tracked! ls t)))
                        (hash-table-values (session-documents ls))))
            (hash-table-values %sessions))
  (let ((b (document-buffer d)))
    (when (and b (option b 'lsp-mode) (not (document-private? d)))
      (lsp-attach! b #:quiet #t))))

(define (lsp-runtime-init! hooks)
  (when %initialized
    (error "lsp-runtime-init!: already initialized"))
  (set! %initialized #t)
  (set! lsp-server-name (dict-ref hooks 'lsp-server-name))
  (set! lsp-server-command (dict-ref hooks 'lsp-server-command))
  (set! lsp-server-modes (dict-ref hooks 'lsp-server-modes))
  (set! lsp-server-languages (dict-ref hooks 'lsp-server-languages))
  (set! lsp-server-roots (dict-ref hooks 'lsp-server-roots))
  (set! lsp-server-settings (dict-ref hooks 'lsp-server-settings))
  (set! lsp-server-initialization (dict-ref hooks 'lsp-server-initialization))
  (set! servers-for (dict-ref hooks 'servers-for))
  (dict 'file-uri file-uri
        'uri-file-path uri-file-path
        'lsp-session? lsp-session?
        'lsp-session-server-name lsp-session-server-name
        'lsp-session-env-id lsp-session-env-id
        'lsp-session-capability lsp-session-capability
        'lsp-session-encoding lsp-session-encoding
        'lsp-effective-settings lsp-effective-settings
        'lsp-refresh-configuration! lsp-refresh-configuration!
        'lsp-attach! lsp-attach!
        'lsp-buffer-sessions lsp-buffer-sessions
        'lsp-sync! lsp-sync!
        'lsp-request lsp-request
        'lsp-notify lsp-notify
        'lsp-text-document lsp-text-document
        'lsp-position lsp-position
        'lsp-range-positions lsp-range-positions
        'lsp-location lsp-location
        'lsp-diagnostics-at lsp-diagnostics-at
        'diagnostic-layer diagnostic-layer
        'document-inlays document-inlays
        'lsp-mode-line-text lsp-mode-line-text
        'xref-find xref-find
        'eldoc-diagnostics-say eldoc-diagnostics-say
        'eldoc-signature-say eldoc-signature-say
        'eldoc-hover-say eldoc-hover-say
        'lsp-apply-workspace-edit! run-lsp-apply-workspace-edit!
        'name-at-location name-at-location
        'read-new-name read-new-name
        'run-lsp! run-lsp!
        'run-lsp-events! run-lsp-events!
        'run-lsp-shutdown! run-lsp-shutdown!
        'run-lsp-restart! run-lsp-restart!
        'run-lsp-next-diagnostic! run-lsp-next-diagnostic!
        'run-lsp-previous-diagnostic! run-lsp-previous-diagnostic!
        'run-lsp-diagnostics! run-lsp-diagnostics!
        'run-lsp-rename! run-lsp-rename!
        'run-lsp-format-buffer! run-lsp-format-buffer!
        'run-lsp-format! run-lsp-format!
        'run-lsp-code-actions! run-lsp-code-actions!
        'on-file-buffer-added on-file-buffer-added
        'on-buffer-killed on-buffer-killed
        'on-document-saved on-document-saved
        'on-document-moved on-document-moved))
