;;; Implementation of `(techne nrepl)`.

(define nrepl-ops
  '("clone"
    "close"
    "ls-sessions"
    "describe"
    "eval"
    "load-file"
    "interrupt"
    "completions"
    "lookup"
    "info"
    "eldoc"
    "techne-debug-restart"
    "techne-debug-abort"
    "techne-inspect"
    "techne-inspect-part"
    "techne-inspect-pop"
    "techne-debug-inspect"
    "techne-debug-subscribe")
  "List of nREPL operation names advertised by `describe`.")

(define nrepl-max-sessions 16
  "Maximum number of live sessions an authenticated principal may hold.")

(define nrepl-max-line 1000000
  "Maximum line number accepted for `eval` source padding.")

(define nrepl-max-column 10000
  "Maximum column number accepted for `eval` source padding.")

(define nrepl-max-message-bytes 33554432
  "Maximum size in bytes of a single bencode message (32 MiB).")

(define-record-type nrepl-server
  (%make-nrepl-server backend sessions buffers)
  nrepl-server?
  (backend %server-backend)
  (sessions %server-sessions)
  (buffers %server-buffers))

(define (make-nrepl-server backend)
  "Create an nREPL protocol server backed by procedure dict BACKEND.
BACKEND provides `'send`, `'next-session-id`, `'eval`, `'interrupt`,
`'complete`, `'info`, `'inspect-code`, `'inspect-part`, `'inspect-pop`,
`'inspect-condition`, `'debug-subscribe`, `'debugger-restarts`,
`'debug-choose`, `'close-session`, and `'disconnect`. Optional entry
`'register-session` mirrors session ownership into a host guard.
`'inspect-condition` and `'debug-choose` return #t when accepted or #f
when the debugger is no longer waiting or unauthorized; `'debug-choose`
takes `(conn id-wire session debug-id restart args)` and leaves emitting
`done` to the host once the choice is applied."
  (%make-nrepl-server backend (make-hash-table) (make-hash-table)))

(define (%backend srv key [default #f])
  (dict-ref (%server-backend srv) key default))

;;; --- Wire and formatting helpers ---

(define (%set-fields d fields)
  (let loop ((rest fields) (acc d))
    (cond ((null? rest) acc)
          ((null? (cdr rest)) (error "nrepl: odd field list"))
          (else (loop (cddr rest)
                      (dict-set acc (string->utf8 (car rest)) (cadr rest)))))))

(define (%encode-reply id-wire session fields)
  (let* ((d (%set-fields (bencode-dict) fields))
         (d (if (bytevector? id-wire)
                (let-values (((id-val _next) (bencode-parse id-wire #:max-length nrepl-max-message-bytes)))
                  (dict-set d (bencode-string "id") id-val))
                d))
         (d (if (string? session)
                (dict-set d (bencode-string "session") (bencode-string session))
                d)))
    (bencode-encode d)))

(define (%send-raw! srv conn id-wire session fields)
  (let ((send-fn (%backend srv 'send)))
    (send-fn conn (%encode-reply id-wire session fields))))

(define (%status-list statuses)
  (map bencode-string statuses))

;; A one-field reply needs an encoded value, not raw Scheme text. This
;; local signature for list describes only that two-argument use.
(define-types replies (Server Connection WireId Session Statuses BValue Fields Sent)
  (bencode-string (String -> BValue))
  (%status-list (Statuses -> BValue))
  (list (String BValue -> Fields))
  (%send-raw! (Server Connection WireId Session Fields -> Sent)))

(define-checked replies (nrepl-emit-status! srv conn id-wire session statuses)
  (Server Connection WireId Session Statuses -> Sent)
  "Send status list STATUSES to CONN on SRV with ID-WIRE and SESSION."
  (%send-raw! srv conn id-wire session
              (list "status" (%status-list statuses))))

(define (nrepl-emit-error! srv conn id-wire session message statuses)
  "Send error MESSAGE and STATUSES to CONN on SRV with ID-WIRE and SESSION.
Appends a newline to MESSAGE and wraps STATUSES with `error` and `done`."
  (%send-raw! srv conn id-wire session
              (list "err" (bencode-string (string-append message "\n"))))
  (nrepl-emit-status! srv conn id-wire session
                      (append (cons "error" statuses) '("done"))))

(define-checked replies (nrepl-emit-output! srv conn id-wire session text)
  (Server Connection WireId Session String -> Sent)
  "Send output chunk TEXT to CONN on SRV with ID-WIRE and SESSION."
  (%send-raw! srv conn id-wire session
              (list "out" (bencode-string text))))

(define (nrepl-emit-eval-value! srv conn id-wire session value ns)
  "Send eval VALUE in NS to CONN on SRV with ID-WIRE and SESSION.
Finishes with `done`. When VALUE is #f (void), only `done` is sent."
  (when value
    (%send-raw! srv conn id-wire session
                (list "value" (bencode-string value)
                      "ns" (bencode-string ns))))
  (nrepl-emit-status! srv conn id-wire session '("done")))

(define (nrepl-emit-eval-error! srv conn id-wire session message trace interrupted?)
  "Send eval failure MESSAGE to CONN on SRV with ID-WIRE and SESSION.
When INTERRUPTED? is true, emits `interrupted` and `done`. Otherwise
formats MESSAGE and backtrace string list TRACE into `err`, followed by
`eval-error` and `done`."
  (if interrupted?
      (begin
        (nrepl-emit-status! srv conn id-wire session '("interrupted"))
        (nrepl-emit-status! srv conn id-wire session '("done")))
      (let ((err (apply string-append
                        (cons (string-append "error: " message "\n")
                              (map (lambda (frame)
                                     (string-append "  in " frame "\n"))
                                   trace)))))
        (%send-raw! srv conn id-wire session
                    (list "err" (bencode-string err)))
        (%send-raw! srv conn id-wire session
                    (list "ex" (bencode-string "error")
                          "root-ex" (bencode-string "error")
                          "status" (%status-list '("eval-error"))))
        (nrepl-emit-status! srv conn id-wire session '("done")))))

(define (nrepl-emit-completions! srv conn id-wire session candidates)
  "Send completion CANDIDATES to CONN on SRV with ID-WIRE and SESSION.
Each entry in CANDIDATES is `(candidate type ns)`."
  (let ((items (map (lambda (entry)
                      (bencode-dict "candidate" (bencode-string (car entry))
                                    "type" (bencode-string (cadr entry))
                                    "ns" (bencode-string (caddr entry))))
                    candidates)))
    (%send-raw! srv conn id-wire session
                (list "completions" items))
    (nrepl-emit-status! srv conn id-wire session '("done"))))

(define (nrepl-emit-info! srv conn id-wire session kind sym ns found? arglists doc file line column params type-name)
  "Send a KIND lookup reply for SYM in NS to CONN on SRV.
Tags the reply with ID-WIRE and SESSION. KIND is `lookup`, `info`, or
`eldoc`. When FOUND? is false, emits `done` and `no-info`; otherwise
formats ARGLISTS, DOC, FILE, LINE, COLUMN, PARAMS, and TYPE-NAME."
  (if (not found?)
      (nrepl-emit-status! srv conn id-wire session '("done" "no-info"))
      (let* ((fields (list "name" (bencode-string sym)
                           "ns" (bencode-string ns)))
             (fields (if arglists
                         (append fields (list "arglists-str" (bencode-string arglists)))
                         fields))
             (fields (append fields (list "doc" (bencode-string doc))))
             (fields (if file
                         (append fields (list "file" (bencode-string file)
                                              "line" line
                                              "column" column))
                         fields)))
        (cond ((equal? kind "lookup")
               (%send-raw! srv conn id-wire session
                           (list "info" (%set-fields (bencode-dict) fields))))
              ((equal? kind "eldoc")
               (%send-raw! srv conn id-wire session
                           (list "eldoc" (list (map bencode-string params))
                                 "name" (bencode-string sym)
                                 "ns" (bencode-string ns)
                                 "type" (bencode-string type-name)
                                 "docstring" (bencode-string doc))))
              (else
               (%send-raw! srv conn id-wire session fields)))
        (nrepl-emit-status! srv conn id-wire session '("done")))))

(define (nrepl-truncate s max-bytes)
  "Truncate string S to at most MAX-BYTES of UTF-8 on a char boundary.
Appends `...` when truncated."
  (let* ((bv (string->utf8 s))
         (len (bytevector-length bv)))
    (if (<= len max-bytes)
        s
        (let loop ((cut max-bytes))
          (if (and (> cut 0)
                   (let ((b (bytevector-u8-ref bv cut)))
                     (and (>= b #x80) (<= b #xbf))))
              (loop (- cut 1))
              (string-append (utf8->string (bytevector-copy bv 0 cut)) "..."))))))

(define (nrepl-emit-inspect-view! srv conn id-wire session title value parts depth)
  "Send an inspector view for TITLE and VALUE to CONN on SRV.
Tags the reply with ID-WIRE and SESSION. Truncates VALUE to 2000 UTF-8
bytes and each entry in PARTS to 200 UTF-8 bytes, reporting DEPTH. When
TITLE is #f, emits `nothing is being inspected`."
  (if (not title)
      (nrepl-emit-error! srv conn id-wire session "nothing is being inspected" '())
      (let ((encoded-parts
             (map (lambda (p)
                    (list (bencode-string (car p))
                          (bencode-string (nrepl-truncate (cadr p) 200))))
                  parts)))
        (%send-raw! srv conn id-wire session
                    (list "title" (bencode-string title)
                          "value" (bencode-string (nrepl-truncate value 2000))
                          "parts" encoded-parts
                          "depth" depth))
        (nrepl-emit-status! srv conn id-wire session '("done")))))

(define (%find-substring s needle)
  (let ((slen (string-length s))
        (nlen (string-length needle)))
    (let loop ((i 0))
      (cond ((> (+ i nlen) slen) #f)
            ((string=? (substring s i (+ i nlen)) needle) i)
            (else (loop (+ i 1)))))))

(define (%parse-positive-int s)
  (let ((n (string-length s)))
    (and (> n 0)
         (let loop ((i 0) (acc 0))
           (if (= i n)
               acc
               (let ((b (char->integer (string-ref s i))))
                 (and (>= b 48) (<= b 57)
                      (loop (+ i 1) (+ (* acc 10) (- b 48))))))))))

(define (%last-char-index s ch)
  (let loop ((i (- (string-length s) 1)))
    (cond ((< i 0) #f)
          ((char=? (string-ref s i) ch) i)
          (else (loop (- i 1))))))

(define (nrepl-parse-frame frame)
  "Parse backtrace string FRAME into a bencode frame dict.
Includes `text` and, when present, `name`, `file`, `line`, and `column`."
  (let ((base (bencode-dict "text" (bencode-string frame)))
        (split (%find-substring frame " (")))
    (if (and split (string-suffix? ")" frame))
        (let* ((name (substring frame 0 split))
               (at (substring frame (+ split 2) (- (string-length frame) 1)))
               (with-name (dict-set base (bencode-string "name") (bencode-string name)))
               (c1 (%last-char-index at #\:)))
          (if c1
              (let* ((col-str (substring at (+ c1 1) (string-length at)))
                     (before-col (substring at 0 c1))
                     (c2 (%last-char-index before-col #\:))
                     (col (%parse-positive-int col-str)))
                (if (and c2 col)
                    (let* ((line-str (substring before-col (+ c2 1) (string-length before-col)))
                           (file (substring before-col 0 c2))
                           (line (%parse-positive-int line-str)))
                      (if line
                          (%set-fields with-name
                                       (list "file" (bencode-string file)
                                             "line" line
                                             "column" col))
                          (dict-set with-name (bencode-string "file") (bencode-string at))))
                    (dict-set with-name (bencode-string "file") (bencode-string at))))
              (dict-set with-name (bencode-string "file") (bencode-string at))))
        base)))

(define (nrepl-format-restart name written-formals)
  "Format restart NAME and WRITTEN-FORMALS into a bencode dict.
Returns a dict with `name` and `params`."
  (let ((params (if (and (string-prefix? "(" written-formals)
                         (string-suffix? ")" written-formals))
                    (substring written-formals 1 (- (string-length written-formals) 1))
                    (string-append ". " written-formals))))
    (bencode-dict "name" (bencode-string name)
                  "params" (bencode-string params))))

(define (nrepl-emit-debug-open! srv conn id-wire session debug-id condition condition-type restarts trace)
  "Send a `techne-debug` pause for DEBUG-ID to CONN on SRV.
Tags the reply with ID-WIRE and SESSION, carrying CONDITION,
CONDITION-TYPE, RESTARTS, and backtrace TRACE."
  (let ((encoded-restarts (map (lambda (r) (nrepl-format-restart (car r) (cadr r))) restarts)))
    (%send-raw! srv conn id-wire session
                (list "status" (%status-list '("techne-debug"))
                      "debug-id" debug-id
                      "condition" (bencode-string condition)
                      "condition-type" (bencode-string condition-type)
                      "restarts" encoded-restarts
                      "frames" (map bencode-string trace)
                      "frame-list" (map nrepl-parse-frame trace)))))

(define (nrepl-emit-debug-end! srv conn id-wire session debug-id)
  "Send `techne-debug-end` for DEBUG-ID to CONN on SRV.
Tags the reply with ID-WIRE and SESSION."
  (%send-raw! srv conn id-wire session
              (list "status" (%status-list '("techne-debug-end"))
                    "debug-id" debug-id)))

(define (nrepl-describe-response)
  "Return the `describe` response payload fields as a key-value list."
  (let ((ops (let loop ((rest nrepl-ops) (acc (bencode-dict)))
               (if (null? rest)
                   acc
                   (loop (cdr rest)
                         (dict-set acc (bencode-string (car rest)) (bencode-dict))))))
        (version (lambda (major minor)
                   (bencode-dict "major" major "minor" minor "incremental" 0))))
    (list "ops" ops
          "versions" (bencode-dict "nrepl" (version 1 0)
                                   "techne" (version 0 1))
          "aux" (bencode-dict "current-ns" (bencode-string "user"))
          "status" (%status-list '("done")))))

;;; --- Request dispatch ---

(define (%msg-string msg key [default #f])
  (let ((v (bencode-ref msg key #f)))
    (or (and v (bencode->string v)) default)))

(define (%msg-int msg key [default #f])
  (let ((v (bencode-ref msg key #f)))
    (or (and v (bencode->integer v)) default)))

(define (%clamp n lo hi)
  (cond ((< n lo) lo)
        ((> n hi) hi)
        (else n)))

(define (%parse-debug-level msg)
  (let* ((d (bencode-ref msg "techne-debug" #f))
         (n (and d (bencode->integer d)))
         (s (and d (bencode->string d))))
    (cond ((or (equal? n 2) (equal? s "always")) 2)
          ((or (equal? n 1) (equal? s "true")) 1)
          (else 0))))

(define (%sessions-owned-by srv principal)
  (let loop ((entries (hash-table->alist (%server-sessions srv))) (acc '()))
    (if (null? entries)
        acc
        (let ((entry (car entries)))
          (loop (cdr entries)
                (if (equal? (cdr entry) principal)
                    (cons (car entry) acc)
                    acc))))))

(define (%session-owned? srv session principal)
  (let ((owner (hash-table-ref/default (%server-sessions srv) session 'missing)))
    (and (not (eq? owner 'missing))
         (equal? owner principal))))

(define (%handle-eval srv conn id-wire session op msg)
  (let* ((is-eval (equal? op "eval"))
         (source (if is-eval (%msg-string msg "code" #f) (%msg-string msg "file" #f)))
         (name (if is-eval
                   (%msg-string msg "file" "<nrepl>")
                   (or (%msg-string msg "file-path" #f)
                       (%msg-string msg "file-name" #f)
                       "<nrepl>")))
         (line (if is-eval (%clamp (or (%msg-int msg "line" #f) 1) 1 nrepl-max-line) 1))
         (column (if is-eval (%clamp (or (%msg-int msg "column" #f) 1) 1 nrepl-max-column) 1)))
    (if (not source)
        (nrepl-emit-error! srv conn id-wire session "eval needs code" '("no-code"))
        (let ((padded (string-append (make-string (- line 1) #\newline)
                                     (make-string (- column 1) #\space)
                                     source))
              (ns (%msg-string msg "ns" #f))
              (debug (%parse-debug-level msg)))
          ((%backend srv 'eval) conn id-wire session name padded ns debug)))))

(define (nrepl-handle-message! srv conn principal msg)
  "Dispatch decoded bencode dict MSG on SRV for CONN and PRINCIPAL.
PRINCIPAL is a string or #f for unauthenticated local connections."
  (let* ((id-val (bencode-ref msg "id" #f))
         (id-wire (and id-val (bencode-encode id-val)))
         (session (%msg-string msg "session" #f))
         (op (%msg-string msg "op" "")))
    (cond
     ;; Another principal's session is as unknown as a nonexistent one.
     ((and session (not (%session-owned? srv session principal)))
      (nrepl-emit-error! srv conn id-wire session
                         (string-append "unknown session " session)
                         '("unknown-session")))
     ;; Principals must operate inside a cloned session for stateful ops.
     ((and principal (not session)
           (not (member op '("clone" "describe" "ls-sessions"))))
      (nrepl-emit-error! srv conn id-wire session
                         "a session is needed: clone one"
                         '("no-session")))
     ((equal? op "clone")
      (if (and principal (>= (length (%sessions-owned-by srv principal)) nrepl-max-sessions))
          (nrepl-emit-error! srv conn id-wire session
                             (string-append (number->string nrepl-max-sessions) " sessions at most")
                             '("too-many-sessions"))
          (let ((new-id ((%backend srv 'next-session-id)))
                (register (%backend srv 'register-session #f)))
            (if (and register (not (register conn new-id)))
                (nrepl-emit-error! srv conn id-wire session
                                   (string-append (number->string nrepl-max-sessions) " sessions at most")
                                   '("too-many-sessions"))
                (begin
                  (hash-table-set! (%server-sessions srv) new-id principal)
                  (%send-raw! srv conn id-wire session
                              (list "new-session" (bencode-string new-id)
                                    "status" (%status-list '("done")))))))))
     ((equal? op "close")
      (when session
        (hash-table-delete! (%server-sessions srv) session)
        ((%backend srv 'close-session) conn session))
      (nrepl-emit-status! srv conn id-wire session '("done" "session-closed")))
     ((equal? op "ls-sessions")
      (let ((owned (map bencode-string (%sessions-owned-by srv principal))))
        (%send-raw! srv conn id-wire session (list "sessions" owned))
        (nrepl-emit-status! srv conn id-wire session '("done"))))
     ((equal? op "describe")
      (%send-raw! srv conn id-wire session (nrepl-describe-response)))
     ((or (equal? op "eval") (equal? op "load-file"))
      (%handle-eval srv conn id-wire session op msg))
     ((equal? op "interrupt")
      (let* ((iid-val (bencode-ref msg "interrupt-id" #f))
             (iid-wire (and iid-val (bencode-encode iid-val)))
             (outcome ((%backend srv 'interrupt) conn session iid-wire)))
        (cond ((eq? outcome 'ok)
               (nrepl-emit-status! srv conn id-wire session '("done")))
              ((eq? outcome 'session-idle)
               (nrepl-emit-status! srv conn id-wire session '("done" "session-idle")))
              (else
               (nrepl-emit-status! srv conn id-wire session
                                   (list "error" (symbol->string outcome) "done"))))))
     ((equal? op "completions")
      ((%backend srv 'complete) conn id-wire session
       (%msg-string msg "prefix" "")
       (%msg-string msg "ns" #f)))
     ((or (equal? op "lookup") (equal? op "info") (equal? op "eldoc"))
      (let ((sym (or (%msg-string msg "sym" #f) (%msg-string msg "symbol" #f))))
        (if (not sym)
            (nrepl-emit-error! srv conn id-wire session "no symbol" '("no-symbol"))
            ((%backend srv 'info) conn id-wire session op sym (%msg-string msg "ns" #f)))))
     ((or (equal? op "techne-debug-restart") (equal? op "techne-debug-abort"))
      (let* ((id (%msg-int msg "debug-id" -1))
             (restarts (and (>= id 0) ((%backend srv 'debugger-restarts) conn id))))
        (cond ((not restarts)
               (nrepl-emit-error! srv conn id-wire session
                                  (string-append "no debugger " (number->string id) " is waiting")
                                  '("no-debugger")))
              ((equal? op "techne-debug-abort")
               (unless ((%backend srv 'debug-choose) conn id-wire session id #f "")
                 (nrepl-emit-error! srv conn id-wire session
                                    (string-append "no debugger " (number->string id) " is waiting")
                                    '("no-debugger"))))
              (else
               (let ((index (%msg-int msg "restart" -1)))
                 (if (and (>= index 0) (< index restarts))
                     (unless ((%backend srv 'debug-choose) conn id-wire session id index (%msg-string msg "args" ""))
                       (nrepl-emit-error! srv conn id-wire session
                                          (string-append "no debugger " (number->string id) " is waiting")
                                          '("no-debugger")))
                     (nrepl-emit-error! srv conn id-wire session
                                        (string-append "no restart " (number->string index))
                                        '("no-restart"))))))))
     ((equal? op "techne-inspect")
      (let ((code (%msg-string msg "code" #f)))
        (if code
            ((%backend srv 'inspect-code) conn id-wire session code)
            (nrepl-emit-error! srv conn id-wire session "techne-inspect needs code" '()))))
     ((equal? op "techne-inspect-part")
      (let ((index (%msg-int msg "index" #f)))
        (if (and index (>= index 0))
            ((%backend srv 'inspect-part) conn id-wire session index)
            (nrepl-emit-error! srv conn id-wire session "techne-inspect-part needs an index" '()))))
     ((equal? op "techne-inspect-pop")
      ((%backend srv 'inspect-pop) conn id-wire session))
     ((equal? op "techne-debug-subscribe")
      ((%backend srv 'debug-subscribe) conn id-wire session)
      (nrepl-emit-status! srv conn id-wire session '("techne-debug-subscribed")))
     ((equal? op "techne-debug-inspect")
      (let ((id (%msg-int msg "debug-id" #f)))
        (cond ((or (not id) (< id 0))
               (nrepl-emit-error! srv conn id-wire session
                                  "techne-debug-inspect needs a debug-id" '()))
              ((not (and ((%backend srv 'debugger-restarts) conn id)
                         ((%backend srv 'inspect-condition) conn id-wire session id)))
               (nrepl-emit-error! srv conn id-wire session
                                  (string-append "no debugger " (number->string id) " is waiting")
                                  '("no-debugger"))))))
     (else
      (nrepl-emit-status! srv conn id-wire session '("error" "unknown-op" "done"))))))

;;; --- Streaming wire framing ---

(define %max-number-bytes 20)

(define-record-type nrepl-frame-buf
  (%make-frame-buf chunks total mode depth num-len num-val)
  nrepl-frame-buf?
  (chunks %fb-chunks)
  (total %fb-total)
  (mode %fb-mode)
  (depth %fb-depth)
  (num-len %fb-num-len)
  (num-val %fb-num-val))

(define (%empty-frame-buf)
  (%make-frame-buf '() 0 'start 0 0 0))

(define (%flatten-chunks prev-chunks total tail)
  (if (null? prev-chunks)
      tail
      (let ((out (make-bytevector total)))
        (let loop ((rest (reverse prev-chunks)) (at 0))
          (if (null? rest)
              (begin
                (bytevector-copy! out at tail)
                out)
              (let ((c (car rest)))
                (bytevector-copy! out at c)
                (loop (cdr rest) (+ at (bytevector-length c)))))))))

(define (%scan-frame chunk start total mode depth num-len num-val)
  (let ((len (bytevector-length chunk)))
    (let loop ((pos start) (total total) (mode mode) (depth depth) (num-len num-len) (num-val num-val))
      (if (= pos len)
          (if (>= total nrepl-max-message-bytes)
              (values 'error #f #f #f #f #f)
              (values 'incomplete total mode depth num-len num-val))
          (cond
           ((eq? mode 'str)
            (let ((avail (- len pos)))
              (if (>= avail num-val)
                  (loop (+ pos num-val) (+ total num-val) 'value depth 0 0)
                  (let ((next-total (+ total avail)))
                    (if (>= next-total nrepl-max-message-bytes)
                        (values 'error #f #f #f #f #f)
                        (values 'incomplete next-total 'str depth 0 (- num-val avail)))))))
           (else
            (let ((b (bytevector-u8-ref chunk pos))
                  (next-total (+ total 1)))
              (cond
               ((eq? mode 'start)
                (if (= b 100) ; #\d
                    (loop (+ pos 1) next-total 'value 1 0 0)
                    (values 'error #f #f #f #f #f)))
               ((eq? mode 'value)
                (cond ((or (= b 100) (= b 108)) ; #\d or #\l
                       (let ((next-depth (+ depth 1)))
                         (if (> next-depth bencode-max-depth)
                             (values 'error #f #f #f #f #f)
                             (loop (+ pos 1) next-total 'value next-depth 0 0))))
                      ((= b 101) ; #\e
                       (let ((next-depth (- depth 1)))
                         (cond ((> next-total nrepl-max-message-bytes)
                                (values 'error #f #f #f #f #f))
                               ((= next-depth 0)
                                (values 'complete (+ pos 1) next-total #f #f #f))
                               (else
                                (loop (+ pos 1) next-total 'value next-depth 0 0)))))
                      ((= b 105) ; #\i
                       (loop (+ pos 1) next-total 'int depth 0 0))
                      ((and (>= b 48) (<= b 57))
                       (loop (+ pos 1) next-total 'len depth 1 (- b 48)))
                      (else
                       (values 'error #f #f #f #f #f))))
               ((eq? mode 'int)
                (cond ((= b 101) ; #\e
                       (if (= num-len 0)
                           (values 'error #f #f #f #f #f)
                           (loop (+ pos 1) next-total 'value depth 0 0)))
                      ((>= num-len %max-number-bytes)
                       (values 'error #f #f #f #f #f))
                      ((or (and (>= b 48) (<= b 57))
                           (and (= b 45) (= num-len 0))) ; #\-
                       (loop (+ pos 1) next-total 'int depth (+ num-len 1) 0))
                      (else
                       (values 'error #f #f #f #f #f))))
               ((eq? mode 'len)
                (cond ((= b 58) ; #\:
                       (cond ((> num-val nrepl-max-message-bytes)
                              (values 'error #f #f #f #f #f))
                             ((> (+ next-total num-val) nrepl-max-message-bytes)
                              (values 'error #f #f #f #f #f))
                             ((= num-val 0)
                              (loop (+ pos 1) next-total 'value depth 0 0))
                             (else
                              (loop (+ pos 1) next-total 'str depth 0 num-val))))
                      ((and (>= b 48) (<= b 57))
                       (let ((next-val (+ (* num-val 10) (- b 48))))
                         (if (or (>= num-len %max-number-bytes)
                                 (> next-val nrepl-max-message-bytes))
                             (values 'error #f #f #f #f #f)
                             (loop (+ pos 1) next-total 'len depth (+ num-len 1) next-val))))
                      (else
                       (values 'error #f #f #f #f #f))))
               (else
                (values 'error #f #f #f #f #f))))))))))

(define (%dispatch-frame! srv conn principal frame)
  (guard (e ((bencode-error? e) #f))
    (let-values (((msg next) (bencode-parse frame 0 #:max-length nrepl-max-message-bytes)))
      (and next
           (= next (bytevector-length frame))
           (dict? msg)
           (begin
             (nrepl-handle-message! srv conn principal msg)
             #t)))))

(define (nrepl-handle-bytes! srv conn principal chunk)
  "Feed raw bytevector CHUNK for CONN and PRINCIPAL into SRV.
Parses complete bencode messages with `(techne bencode)` and dispatches
each one. Returns #t on success, or #f if the wire stream is malformed
or exceeds `nrepl-max-message-bytes` (caller should close CONN)."
  (let ((buffers (%server-buffers srv))
        (chunk-len (bytevector-length chunk)))
    (if (= chunk-len 0)
        #t
        (let loop ((start 0)
                   (fb (hash-table-ref/default buffers conn (%empty-frame-buf))))
          (let-values (((status a b c d e)
                        (%scan-frame chunk start
                                     (%fb-total fb) (%fb-mode fb)
                                     (%fb-depth fb) (%fb-num-len fb) (%fb-num-val fb))))
            (cond ((eq? status 'error)
                   (hash-table-delete! buffers conn)
                   #f)
                  ((eq? status 'incomplete)
                   (let ((piece (if (= start 0)
                                    chunk
                                    (bytevector-copy chunk start chunk-len))))
                     (hash-table-set! buffers conn
                                      (%make-frame-buf (cons piece (%fb-chunks fb))
                                                       a b c d e))
                     #t))
                  (else
                   (let* ((end a)
                          (frame-total b)
                          (tail (if (and (= start 0) (= end chunk-len))
                                    chunk
                                    (bytevector-copy chunk start end)))
                          (frame (%flatten-chunks (%fb-chunks fb) frame-total tail)))
                     (hash-table-delete! buffers conn)
                     (if (not (%dispatch-frame! srv conn principal frame))
                         #f
                         (if (= end chunk-len)
                             #t
                             (loop end (%empty-frame-buf))))))))))))

(define (nrepl-close-input! srv conn)
  "Discard framing state for CONN on SRV without closing its reply path."
  (hash-table-delete! (%server-buffers srv) conn))

(define (nrepl-disconnect! srv conn)
  "Clean up framing state for CONN on SRV and notify the backend."
  (nrepl-close-input! srv conn)
  ((%backend srv 'disconnect) conn))
