;;; Documents: each followed by a task of its own while it is open.

(define-record-type tracked
  (%make-tracked document path language sent lock task diagnostics hints asking)
  tracked?
  (document tracked-document)
  (path tracked-path)
  (language tracked-language)
  ;; The revision the server has, #f before it is opened there.
  (sent tracked-sent set-tracked-sent!)
  ;; A channel holding one token: who sends to the server holds it, so
  ;; the follower and a request syncing first never send the same edit.
  (lock tracked-lock)
  (task tracked-task set-tracked-task!)
  ;; What the server last said is wrong: (revision diagnostic ...), each
  ;; diagnostic (from to severity message source raw), positions of that
  ;; revision's text, mapped to newer ones where they are shown.
  (diagnostics tracked-diagnostics set-tracked-diagnostics!)
  ;; Its inlay hints, a few windows of them (`ask-hints!`), and what is
  ;; being asked for.
  (hints tracked-hints set-tracked-hints!)
  (asking tracked-asking set-tracked-asking!))

(define (with-lock t thunk)
  (dynamic-wind (lambda () (channel-recv (tracked-lock t)))
                thunk
                (lambda () (channel-send (tracked-lock t) 'token))))

;; Under T's lock, as `with-lock`, THUNK given a procedure that lets the
;; lock go early, once: a request's frame queued, the edits after it may
;; follow it while it waits for its answer.
(define (with-lock-released-by t thunk)
  (let ((held #f))
    (define (release!) (when held (set! held #f) (channel-send (tracked-lock t) 'token)))
    (dynamic-wind (lambda () (channel-recv (tracked-lock t)) (set! held #t))
                  (lambda () (thunk release!))
                  release!)))

(define (lsp-text-document d)
  "Return the TextDocumentIdentifier of document D."
  (dict "uri" (file-uri (document-path d))))

;; The document's revision and text, read as one: an edit between the
;; two readings is read again.
(define (snapshot d)
  (let loop ()
    (let* ((revision (document-revision d)) (text (document-string d)))
      (if (= revision (document-revision d)) (cons revision text) (loop)))))

(define (open-tracked! ls t)
  (with-lock t
    (lambda ()
      (unless (tracked-sent t)
        (let ((now (snapshot (tracked-document t))))
          (when (open-close? ls)
            (lsp-notify ls "textDocument/didOpen"
                        (dict "textDocument" (dict "uri" (file-uri (tracked-path t)) "languageId" (tracked-language t)
                                                   "version" (car now) "text" (cdr now)))))
          (set-tracked-sent! t (car now))))))
  ;; A server that takes no changes has nothing to follow.
  (unless (or (tracked-task t) (= (sync-kind ls) 0))
    (set-tracked-task! t (spawn (lambda () (follow! ls t))))))

;; Bring the server to the document as it is now. A request at a
;; position syncs first: the position is in the text as it is.
(define (sync-tracked! ls t)
  (with-lock t (lambda () (sync-now! ls t))))

;; As `sync-tracked!`, its lock held by the caller.
(define (sync-now! ls t)
      (let* ((d (tracked-document t)) (sent (tracked-sent t)) (kind (sync-kind ls)))
        (when (and sent (not (= sent (document-revision d))) (> kind 0))
          (let* ((changes (let loop ()
                            (let* ((revision (document-revision d))
                                   (changes (and (= kind 2) (document-lsp-changes d sent (lsp-session-encoding ls)))))
                              (if (= revision (document-revision d)) (cons revision changes) (loop)))))
                 (revision (car changes))
                 (content (if (cdr changes)
                              (map (lambda (c)
                                     (dict "range" (dict "start" (dict "line" (car c) "character" (cadr c))
                                                         "end" (dict "line" (caddr c) "character" (cadddr c)))
                                           "text" (list-ref c 4)))
                                   (cdr changes))
                              (let ((now (snapshot d)))
                                (set! revision (car now))
                                (list (dict "text" (cdr now)))))))
            (lsp-notify ls "textDocument/didChange"
                        (dict "textDocument" (dict "uri" (file-uri (tracked-path t)) "version" revision)
                              "contentChanges" content))
            (set-tracked-sent! t revision)))))

;; The follower: wakes at each edit, sends what changed. Ends when the
;; document goes or the session does.
(define (follow! ls t)
  (let loop ()
    (let ((now (document-await-change (tracked-document t) (tracked-sent t))))
      (when (and now (eq? (session-state ls) 'ready) (eq? (hash-table-ref/default (session-documents ls) (tracked-path t) #f) t))
        (guard (e (#t #f)) (sync-tracked! ls t))
        (loop)))))

(define (forget-tracked! t)
  (let ((task (tracked-task t)))
    (set-tracked-task! t #f)
    (set-tracked-diagnostics! t '())
    (set-tracked-hints! t '())
    (set-tracked-asking! t '())
    (when (and task (not (task-done? task))) (task-cancel task))))

(define (close-tracked! ls t)
  (hash-table-delete! (session-documents ls) (tracked-path t))
  (forget-tracked! t)
  ;; Under the lock: after whatever was being sent of it, never before.
  (when (and (eq? (session-state ls) 'ready) (tracked-sent t) (open-close? ls))
    (with-lock t
      (lambda ()
        (guard (e (#t #f))
          (lsp-notify ls "textDocument/didClose" (dict "textDocument" (dict "uri" (file-uri (tracked-path t))))))))))

;; The languageId of a buffer: its syntax language's name, in LSP's own
;; words where they differ.
(define (language-id b)
  (let ((l (buffer-language b)))
    (case l
      ((bash) "shellscript")
      ((tsx) "typescriptreact")
      ((#f) (let ((m (symbol->string (buffer-mode b))))
              (if (string-suffix? "-mode" m) (substring m 0 (- (string-length m) 5)) m)))
      (else (symbol->string l)))))

;;; Attaching

;; Have session LS follow buffer B's document, opened there now if it is
;; ready, else once it is.
(define (track! ls b)
  (let* ((d (buffer-document b)) (path (document-path d)))
    (unless (hash-table-contains? (session-documents ls) path)
      (let ((t (%make-tracked d path (language-id b) #f (make-channel 1) #f '() '() '())))
        (channel-send (tracked-lock t) 'token)
        (hash-table-set! (session-documents ls) path t)
        (when (eq? (session-state ls) 'ready) (open-tracked! ls t))))))

(define (lsp-attach! b #:quiet [quiet #f])
  "Attach buffer B to the language servers serving it.
Return their sessions. A server starts where none runs for the buffer's
project. Unless QUIET, a buffer no installed server serves is an error
saying so; QUIET passes it over, as opening a file does, and leaves out
servers whose project files (#:roots) are not there."
  (let* ((d (buffer-document b)) (path (document-path d)))
    (cond ((not path) (if quiet '() (error "lsp: the buffer has no file")))
          ((document-private? d) (if quiet '() (error "lsp: refused for private buffers")))
          ((remote-path? path) (if quiet '() (error "lsp: not for files on other machines yet")))
          (else
           (let* ((servers (servers-for b))
                  (candidates (map (lambda (s)
                                     (let ((sr (server-root s path)))
                                       (list s (car sr) (cdr sr))))
                                   servers))
                  (runnable (filter (lambda (entry)
                                      (let ((s (car entry)) (root (cadr entry)) (found? (caddr entry)))
                                        (and (or (not quiet) found?)
                                             (installed? (car (lsp-server-command s))
                                                         #:site (execution-site-for root #:policy 'project)))))
                                    candidates)))
             (when (and (not quiet) (null? runnable))
               (error (if (null? servers)
                          "No language server serves this buffer"
                          (string-append "Not installed: "
                                         (string-join (map (lambda (s) (car (lsp-server-command s))) servers) ", ")))))
             (if (not (memq b (buffer-list)))
                 '()
                 (begin
                   (unless (null? runnable) (set-option! 'lsp-mode #t #:buffer b))
                   (filter-map (lambda (entry)
                                 (and (memq b (buffer-list))
                                      (let* ((server (car entry))
                                             (root (cadr entry))
                                             (ls (start-session! server root)))
                                        (when (memq b (buffer-list))
                                          (track! ls b))
                                        ls)))
                               runnable))))))))

(define (lsp-buffer-sessions b)
  "Return the live sessions buffer B's document is open in."
  (let ((path (document-path (buffer-document b))))
    (filter (lambda (ls) (and (not (eq? (session-state ls) 'dead)) (hash-table-contains? (session-documents ls) path)))
            (hash-table-values %sessions))))

(define (tracked-in ls d) (hash-table-ref/default (session-documents ls) (document-path d) #f))

(define (lsp-sync! ls d)
  "Wait in this task for session LS to be ready, with document D as it is.
Return #f if it died first."
  (and (await-ready ls)
       (let ((t (tracked-in ls d)))
         (and t (begin (unless (tracked-sent t) (open-tracked! ls t)) (sync-tracked! ls t) #t)))))

(define (lsp-document-request ls d method make #:timeout [patience rpc-timeout] #:on-error [on-error #f])
  "Ask METHOD of session LS's server about document D as it is.
MAKE is called with the revision the server has, with nothing sent of D
meanwhile, and gives the params (positions in that revision's text). Its
frame is queued before any edit after it is sent. Return (revision .
answer), or #f if the session died first or D is not open in it.
ON-ERROR is as `rpc-request!` takes it."
  (and (await-ready ls)
       (let ((t (tracked-in ls d)))
         (and t
              (begin
                (unless (tracked-sent t) (open-tracked! ls t))
                (sync-tracked! ls t)
                (with-lock-released-by t
                  (lambda (release!)
                    ;; Brought up to date again under the lock: an edit
                    ;; between the sync and the lock is sent first.
                    (sync-now! ls t)
                    (let* ((revision (tracked-sent t)) (params (make revision)))
                      (cons revision (rpc-request! (session-conn ls) method params #:timeout patience #:sent release!
                                                   #:on-error on-error))))))))))

(define (lsp-position ls d pos)
  "Return position POS of document D as session LS's server counts it."
  (let ((at (document-lsp-position d pos (lsp-session-encoding ls))))
    (dict "line" (car at) "character" (cadr at))))

(define (lsp-text-document-position ls d pos)
  (dict "textDocument" (dict "uri" (file-uri (document-path d))) "position" (lsp-position ls d pos)))

(define (point-of p) (list (dict-ref p "line" 0) (dict-ref p "character" 0)))

(define (lsp-range-positions ls d range #:revision [revision (document-revision d)])
  "Return RANGE of document D as of REVISION as (from to), mapped to now.
RANGE is an LSP range as session LS's server counts; #f when that
revision's text is no longer known."
  (let ((both (document-lsp-offsets d revision (lsp-session-encoding ls)
                                    (list (point-of (dict-ref range "start")) (point-of (dict-ref range "end"))))))
    (and both
         (let ((from (document-map-position d (car both) revision)) (to (document-map-position d (cadr both) revision)))
           (and from to (list from to))))))

(define (lsp-location ls loc)
  "Return the `location' an LSP Location or LocationLink LOC names, or #f.
Its file is opened (as a document) to read the position in, counted as
session LS's server counts."
  (let* ((uri (dict-ref loc "targetUri" (dict-ref loc "uri" #f)))
         (range (dict-ref loc "targetSelectionRange" (dict-ref loc "range" #f)))
         (path (uri-file-path uri)))
    (and path range (file-exists? path)
         (let* ((d (file-document path))
                (at (document-lsp-offsets d (document-revision d) (lsp-session-encoding ls) (list (point-of (dict-ref range "start"))))))
           (and at (location d (car at)))))))

;;; Diagnostics

(define (severity-face n)
  (case n ((2) 'diagnostic.warning) ((3) 'diagnostic.info) ((4) 'diagnostic.hint) (else 'diagnostic.error)))

(define (note-diagnostics! ls params)
  (let* ((path (uri-file-path (dict-ref params "uri" "")))
         (t (and path (hash-table-ref/default (session-documents ls) path #f))))
    (when (and t (tracked-sent t))
      (let* ((d (tracked-document t))
             (version (dict-ref params "version" 'null))
             ;; Of the version it names, else of what it was last sent.
             (revision (if (number? version) version (tracked-sent t)))
             (found (vector->list (dict-ref params "diagnostics" #())))
             (points (append-map (lambda (x) (let ((r (dict-ref x "range"))) (list (point-of (dict-ref r "start")) (point-of (dict-ref r "end")))))
                                 found))
             (offsets (document-lsp-offsets d revision (lsp-session-encoding ls) points)))
        (when offsets
          (set-tracked-diagnostics!
           t (cons revision
                   (let loop ((found found) (offsets offsets) (out '()))
                     (if (null? found)
                         (reverse out)
                         (let* ((x (car found)) (source (dict-ref x "source" #f)) (code (dict-ref x "code" #f)))
                           (loop (cdr found) (cddr offsets)
                                 (cons (list (car offsets) (cadr offsets) (dict-ref x "severity" 1)
                                             (dict-ref x "message" "")
                                             (string-append (if (string? source) source (symbol->string (lsp-server-name (session-server ls))))
                                                            (cond ((string? code) (string-append " " code))
                                                                  ((number? code) (string-append " " (number->string code)))
                                                                  (else "")))
                                             ;; As the server said it, for
                                             ;; the code actions on it.
                                             x)
                                       out)))))))
          ;; Mapped to the text now at once, while that is cheap, and
          ;; again as it changes.
          (current-diagnostics t))))))

;; T's diagnostics in its document's text now: mapped from the revision
;; they were stored at, and stored again at this one.
(define (current-diagnostics t)
  (let* ((stored (tracked-diagnostics t)) (d (tracked-document t)) (now (document-revision d)))
    (cond ((null? stored) '())
          ((= (car stored) now) (cdr stored))
          (else
           (let ((moved (filter-map (lambda (x)
                                      (let ((from (document-map-position d (car x) (car stored)))
                                            (to (document-map-position d (cadr x) (car stored))))
                                        (and from to (cons from (cons to (cddr x))))))
                                    (cdr stored))))
             ;; Stored as of NOW only if every endpoint was mapped to
             ;; it: an edit landing partway (this may be preempted) would
             ;; leave some of another revision's under its name.
             (if (= now (document-revision d))
                 (begin (set-tracked-diagnostics! t (cons now moved)) moved)
                 (current-diagnostics t)))))))

;; Every session's diagnostics of document D now, by position.
(define (document-diagnostics d)
  (let ((path (document-path d)))
    (if (not path)
        '()
        (sort (append-map (lambda (ls) (let ((t (hash-table-ref/default (session-documents ls) path #f)))
                                         (if t (current-diagnostics t) '())))
                          (hash-table-values %sessions))
              (lambda (a b) (< (car a) (car b)))))))

(define (lsp-diagnostics-at d pos)
  "Return the diagnostics of document D around POS.
Each is (from to severity message source raw), positions as of now,
RAW the diagnostic as the server said it."
  (filter (lambda (x) (and (<= (car x) pos) (or (< pos (cadr x)) (= (car x) (cadr x) pos)))) (document-diagnostics d)))

(define (diagnostic-layer d from to)
  (filter-map (lambda (x)
                (let* ((a (car x))
                       ;; One that covers nothing (a missing semicolon)
                       ;; is drawn under the character there.
                       (b (if (< a (cadr x)) (cadr x) (min (document-length d) (next-grapheme d a)))))
                  (and (< a b) (< a to) (> b from) (list a b (severity-face (caddr x))))))
              (document-diagnostics d)))


;; The mode line: the servers' work in progress, else the diagnostics'
;; count by severity, as Flymake's lighter.
(define (lsp-mode-line-text b)
  (and (option b 'lsp-mode)
       (let ((sessions (lsp-buffer-sessions b)))
         (if (null? sessions)
             (case (reconnect-state-of b)
               ((pending) "lsp:reconnecting")
               ((gave-up) "lsp:offline")
               (else #f))
             (let ((busy (append-map (lambda (ls) (map cadr (hash-table-values (session-progress ls)))) sessions)))
               (cond ((any (lambda (ls) (eq? (session-state ls) 'starting)) sessions) "lsp:starting")
                     ((pair? busy) (string-append "lsp:" (car busy)))
                     (else
                      (let* ((found (document-diagnostics (buffer-document b)))
                             (count (lambda (n) (length (filter (lambda (x) (= (caddr x) n)) found)))))
                        (string-append "lsp:" (number->string (count 1)) "E " (number->string (count 2)) "W")))))))))

;;; Inlay hints: asked for the part of a document shown, as it is drawn
;;; and after a pause in its edits; kept with the revision they were
;;; computed for and mapped through the edits since, as diagnostics are.

(define lsp-inlay-hint-delay 200
  "The milliseconds a document holds still before its inlay hints are asked for.")

(define (hint-text h)
  (let ((label (dict-ref h "label" "")))
    (string-append (if (eq? (dict-ref h "paddingLeft" #f) #t) " " "")
                   (if (string? label) label (apply string-append (map (lambda (part) (dict-ref part "value" "")) (as-list label))))
                   (if (eq? (dict-ref h "paddingRight" #f) #t) " " ""))))

;; T's hints are kept as a few windows, the latest first, each (revision
;; from to (position text kind) ...): panes showing different parts of a
;; document each keep theirs. What is being asked is a list of (revision
;; from to), each answer stored only if it is still asked for.
(define hint-windows 4)

;; Ask LS for T's hints from FROM to TO, unless a window has them for
;; this revision or they are being asked for: in a task, after the
;; document holds still.
(define (ask-hints! ls t from to)
  (let* ((d (tracked-document t)) (now (document-revision d)) (here (list now from to)))
    (unless (or (member here (tracked-asking t))
                (any (lambda (w) (and (= (car w) now) (<= (cadr w) from) (>= (caddr w) to))) (tracked-hints t)))
      (set-tracked-asking! t (cons here (tracked-asking t)))
      (spawn (lambda ()
               (dynamic-wind
                 (lambda () #f)
                 (lambda ()
                   (sleep lsp-inlay-hint-delay)
                   (when (= (document-revision d) now)
                     (let ((found (guard (e (#t #f))
                                    (lsp-document-request ls d "textDocument/inlayHint"
                                                          (lambda (revision)
                                                            (dict "textDocument" (lsp-text-document d)
                                                                  "range" (dict "start" (lsp-position ls d from) "end" (lsp-position ls d to))))))))
                       ;; Stored only while it is still asked for: a
                       ;; refresh, or the session going, drops it.
                       (when (and found (member here (tracked-asking t)))
                         (let* ((revision (car found)) (hints (as-list (cdr found)))
                                (at (document-lsp-offsets d revision (lsp-session-encoding ls) (map (lambda (h) (point-of (dict-ref h "position"))) hints))))
                           (when at
                             (let ((window (cons revision (cons from (cons to (map (lambda (h p) (list p (hint-text h) (dict-ref h "kind" 0))) hints at))))))
                               (set-tracked-hints! t (cons window
                                                           (let keep ((ws (tracked-hints t)) (n 1))
                                                             (cond ((or (null? ws) (>= n hint-windows)) '())
                                                                   ;; One it covers is replaced by it.
                                                                   ((and (<= from (cadr (car ws))) (>= to (caddr (car ws))))
                                                                    (keep (cdr ws) n))
                                                                   (else (cons (car ws) (keep (cdr ws) (+ n 1)))))))))))))))
                 (lambda () (set-tracked-asking! t (remove (lambda (a) (equal? a here)) (tracked-asking t))))))))))

;; T's hints from FROM to TO in the text now: from the latest window
;; overlapping them, mapped through the edits since its revision.
(define (current-hints t from to)
  (let* ((d (tracked-document t)) (now (document-revision d))
         (window (find (lambda (w) (and (< (cadr w) to) (> (caddr w) from))) (tracked-hints t))))
    (if (not window)
        '()
        (filter-map (lambda (h)
                      (let ((p (if (= (car window) now) (car h) (document-map-position d (car h) (car window)))))
                        (and p (<= from p to)
                             (list p (cadr h) (case (caddr h) ((1) 'lsp-inlay-hint.type) ((2) 'lsp-inlay-hint.parameter) (else 'lsp-inlay-hint))))))
                    (cdddr window)))))

(define (document-inlays d from to)
  (let ((b (document-buffer d)))
    (if (not (and b (option b 'lsp-inlay-hints) (document-path d)))
        '()
        (append-map (lambda (ls)
                      (let ((t (tracked-in ls d)))
                        (if (and t (eq? (session-state ls) 'ready) (lsp-session-capability ls "inlayHintProvider"))
                            (begin (ask-hints! ls t from to) (current-hints t from to))
                            '())))
                    (lsp-buffer-sessions b)))))


