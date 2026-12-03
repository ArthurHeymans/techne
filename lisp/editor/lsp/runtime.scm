;;; Lazy LSP runtime: URIs, sessions, notifications, diagnostics, inlay
;;; hints, xref/eldoc backends, workspace edits, and interactive commands.
;;; Loaded on first use by `lisp/editor/lsp.scm` so editor startup pays
;;; nothing for LSP internals until a buffer attaches or a command runs.

(require "../session.scm")
(require "../keymaps.scm")
(require "../dispatch.scm")
(require "../modes.scm")
(require "../faces.scm")
(require "../commands.scm")
(require "../targets.scm")
(require "../minibuffer.scm")
(require "../buffers.scm")
(require "../files.scm")
(require "../markdown.scm")
(require "../projects.scm")
(require "../remote.scm")
(require "../syntax.scm")
(require "../rpc.scm")
(require "../requests.scm")
(require "../xref.scm")
(require "../eldoc.scm")
(require "../operations.scm")
(require "../project-settings-bridge.scm")
(require "../project-settings.scm")
(require "../lsp-log.scm")

(provide lsp-runtime-init!)

(define %initialized #f)
(define lsp-server-name #f)
(define lsp-server-command #f)
(define lsp-server-modes #f)
(define lsp-server-languages #f)
(define lsp-server-roots #f)
(define lsp-server-settings #f)
(define lsp-server-initialization #f)
(define servers-for #f)

;;; URIs and positions

(define (file-uri path)
  "Return PATH as a file URI.
Every byte of its UTF-8 that is not unreserved (or the path's own
separator) is percent-coded: %, #, ? and the non-ASCII alike."
  (let ((bytes (string->utf8 path)) (hex "0123456789ABCDEF"))
    (define (kept? b) (or (<= 48 b 57) (<= 65 b 90) (<= 97 b 122) (memv b '(45 46 47 95 126))))
    (apply string-append "file://"
           (let loop ((i 0) (parts '()))
             (if (>= i (bytevector-length bytes))
                 (reverse parts)
                 (let ((b (bytevector-u8-ref bytes i)))
                   (loop (+ i 1)
                         (cons (if (kept? b)
                                   (string (integer->char b))
                                   (string #\% (string-ref hex (quotient b 16)) (string-ref hex (remainder b 16))))
                               parts))))))))

(define (hex-value c)
  (let ((n (char->integer (char-downcase c))))
    (cond ((<= 48 n 57) (- n 48)) ((<= 97 n 102) (- n 87)) (else #f))))

(define (uri-file-path uri)
  "Return the path the file URI names, percent-decoded, or #f.
#f for another scheme, a host that is not this one, and percent-coding
that does not decode."
  (and (string? uri) (string-prefix? "file://" uri)
       (let* ((raw-rest (substring uri 7 (string-length uri)))
              (q (string-index raw-rest #\?))
              (h (string-index raw-rest #\#))
              (cut (cond ((and q h) (min q h))
                         (q q)
                         (h h)
                         (else (string-length raw-rest))))
              (rest (substring raw-rest 0 cut))
              (path (if (and (>= (string-length rest) 10)
                             (string=? (string-downcase (substring rest 0 10)) "localhost/"))
                        (substring rest 9 (string-length rest))
                        rest))
              (n (string-length path)))
         (and (string-prefix? "/" path)
              (let loop ((i 0) (parts '()))
                (cond ((>= i n) (guard (e (#t #f)) (utf8->string (apply bytevector-append (reverse parts)))))
                      ((char=? (string-ref path i) #\%)
                       (let ((hi (and (< (+ i 2) n) (hex-value (string-ref path (+ i 1)))))
                             (lo (and (< (+ i 2) n) (hex-value (string-ref path (+ i 2))))))
                         (and hi lo (loop (+ i 3) (cons (bytevector (+ (* 16 hi) lo)) parts)))))
                      (else (loop (+ i 1) (cons (string->utf8 (string (string-ref path i))) parts)))))))))


;; Where a server for the file at PATH runs, and whether its project's
;; files (#:roots) are there: (root . found). Up from the file to its
;; version-control root, else to /, the nearest directory with one of
;; them; the root is the version-control root, else that directory,
;; else the file's own.
(define (server-root server path)
  (let ((markers (lsp-server-roots server)))
    (let up ((dir (directory-of path)) (found #f))
      (let* ((found (or found (and (any (lambda (m) (file-exists? (string-append dir m))) markers) dir)))
             (vc (or (file-exists? (string-append dir ".git")) (file-exists? (string-append dir ".jj")))))
        (cond (vc (cons dir (or (null? markers) (and found #t))))
              ((or (string=? dir "/") (string=? dir ""))
               (cons (or found (directory-of path)) (or (null? markers) (and found #t))))
              (else (up (directory-of (substring dir 0 (- (string-length dir) 1))) found)))))))

;; Whether PROGRAM is one to run: a path to a file, or a name on PATH.
(define (installed? program #:site [site #f])
  (if site
      (and (execution-site-find-program site program) #t)
      (if (string-contains program "/")
          (file-exists? program)
          (any (lambda (dir) (and (not (string=? dir "")) (file-exists? (string-append dir "/" program))))
               (string-split (or (getenv "PATH") "") ":")))))

;;; Sessions: a server's process for a project, and the documents it has.

(define-record-type lsp-session
  (%make-session server root endpoint-id env-id conn state ready gone capabilities documents progress generation ready-at last-settings config-dirty)
  lsp-session?
  (server session-server)
  (root session-root)
  (endpoint-id session-endpoint-id)
  (env-id session-env-id)
  (conn session-conn set-session-conn!)
  ;; starting, ready, stopping (asked to shut down) or dead.
  (state session-state set-session-state!)
  ;; Closed once the server is ready, or dead: what waits for it waits
  ;; on this, not by looking every so often.
  (ready session-ready)
  ;; Closed once its process has ended.
  (gone session-gone)
  ;; What the server said it does (its `capabilities'), a dict.
  (capabilities session-capabilities set-session-capabilities!)
  ;; Path -> the document's state in this session (`tracked').
  (documents session-documents)
  ;; Work the server reports progress on: token -> its text now.
  (progress session-progress)
  ;; Which run this is: a predecessor's leavings are never its successor's.
  (generation session-generation)
  ;; When it became ready (`current-milliseconds'), #f before.
  (ready-at session-ready-at set-session-ready-at!)
  ;; Last effective settings fingerprint pushed via didChangeConfiguration.
  (last-settings session-last-settings set-session-last-settings!)
  ;; #t when settings changed while this session was still starting.
  (config-dirty session-config-dirty? set-session-config-dirty!))

(define (lsp-session-server-name ls)
  "Return the name of the language server of the session LS."
  (lsp-server-name (session-server ls)))

(define (lsp-session-env-id ls)
  "Return the environment identity hash of the language server session LS."
  (session-env-id ls))

;; Sessions keyed by (endpoint-id, server-name, root, env-id).
(define %sessions (make-hash-table))
(define %generation 0)

(define (session-endpoint-of root)
  (if (remote-path? root) (location-prefix root) "local"))

(define (env-delta-id env)
  (if (or (not env) (null? env))
      "base"
      (let* ((sorted (sort (map (lambda (kv) (cons (car kv) (cdr kv))) env)
                           (lambda (a b) (string<? (car a) (car b)))))
             (payload (call-with-output-string
                       (lambda (p)
                         (display "techne-env-v1\n" p)
                         (for-each (lambda (kv)
                                     (write (car kv) p)
                                     (display "=" p)
                                     (if (string? (cdr kv))
                                         (begin (display "S:" p) (write (cdr kv) p))
                                         (display "U" p))
                                     (newline p))
                                   sorted))))
             (digest (sha-256-hex payload)))
        (substring digest 0 (min 16 (string-length digest))))))

(define %crypto-hash #f)
(define (sha-256-hex payload)
  (unless %crypto-hash
    (let ((e (environment '(techne crypto))))
      (let ((h (eval 'sha-256 e)) (hex (eval 'hex-encode e)))
        (set! %crypto-hash (lambda (s) (hex (h s)))))))
  (%crypto-hash payload))

(define (session-key endpoint-id server root env-id)
  (string-append endpoint-id "\n" (symbol->string (lsp-server-name server)) "\n" root "\n" env-id))

(define (session-key-of ls)
  (session-key (session-endpoint-id ls) (session-server ls) (session-root ls) (session-env-id ls)))

(define (reconnect-key-of ls)
  (string-append (session-endpoint-id ls) "\n" (symbol->string (lsp-server-name (session-server ls))) "\n" (session-root ls)))

(define (say text)
  (let ((s (current-session))) (when s (message! s text))))

(define (lsp-session-capability ls . path)
  "Return what the server of session LS said of the capability at PATH.
PATH is a list of keys into its `capabilities', as \"hoverProvider\";
#f where it said nothing (or false)."
  (let loop ((v (session-capabilities ls)) (path path))
    (cond ((null? path) (and (not (eq? v 'null)) v))
          ((dict? v) (loop (dict-ref v (car path) #f) (cdr path)))
          (else #f))))

(define (lsp-session-encoding ls)
  "Return the position encoding agreed with LS's server.
That is \"utf-8\" where it takes it, else \"utf-16\"."
  (if (equal? (lsp-session-capability ls "positionEncoding") "utf-8") "utf-8" "utf-16"))

;; Whether the server is told of documents opening and closing: always
;; for a bare sync kind, else as its options say.
(define (open-close? ls)
  (let ((sync (lsp-session-capability ls "textDocumentSync")))
    (cond ((number? sync) #t)
          ((dict? sync) (eq? (dict-ref sync "openClose" #f) #t))
          (else #f))))

;; How the server takes a document's changes: 0 not at all, 1 whole, 2 incrementally.
(define (sync-kind ls)
  (let ((sync (lsp-session-capability ls "textDocumentSync")))
    (cond ((number? sync) sync)
          ((dict? sync) (dict-ref sync "change" 0))
          (else 0))))

(define (wants-save? ls)
  (let ((sync (lsp-session-capability ls "textDocumentSync")))
    (and (dict? sync) (let ((save (dict-ref sync "save" #f))) (and save (not (eq? save 'null)) save)))))

(define (lsp-request ls method params #:timeout [patience rpc-timeout] #:sent [sent #f] #:on-error [on-error #f])
  "Ask METHOD of the server of session LS with PARAMS; return its answer.
The waiting is the calling task's. An error answer, a dead server and no
answer in PATIENCE milliseconds (#:timeout) are errors. SENT and
ON-ERROR, if given, are as `rpc-request!` takes them."
  (rpc-request! (session-conn ls) method params #:timeout patience #:sent sent #:on-error on-error))

(define (lsp-notify ls method params)
  "Send the server of session LS the notification METHOD with PARAMS."
  (rpc-notify! (session-conn ls) method params))

;;; What the client says it does. The answers' handling in xref.scm and
;;; eldoc.scm extends it.

(define (client-capabilities)
  (dict "general" (dict "positionEncodings" '("utf-8" "utf-16"))
        "workspace" (dict "configuration" #t "workspaceFolders" #t "applyEdit" #t
                          "inlayHint" (dict "refreshSupport" #t)
                          ;; Text edits only, all or none: those made are
                          ;; undone if one cannot be.
                          "workspaceEdit" (dict "documentChanges" #t "failureHandling" "undo")
                          "symbol" (dict) "didChangeConfiguration" (dict))
        "textDocument" (dict "synchronization" (dict "didSave" #t "willSave" #f)
                             "publishDiagnostics" (dict "versionSupport" #t "relatedInformation" #f)
                             "definition" (dict "linkSupport" #t)
                             "declaration" (dict "linkSupport" #t)
                             "typeDefinition" (dict "linkSupport" #t)
                             "implementation" (dict "linkSupport" #t)
                             "references" (dict)
                             "documentSymbol" (dict "hierarchicalDocumentSymbolSupport" #t)
                             "hover" (dict "contentFormat" '("plaintext" "markdown"))
                             "signatureHelp" (dict "signatureInformation"
                                                   (dict "documentationFormat" '("plaintext" "markdown")
                                                         "parameterInformation" (dict "labelOffsetSupport" #t)))
                             "rename" (dict "prepareSupport" #t)
                             "formatting" (dict) "rangeFormatting" (dict)
                             "codeAction" (dict "codeActionLiteralSupport"
                                                (dict "codeActionKind"
                                                      (dict "valueSet" '("" "quickfix" "refactor" "refactor.extract" "refactor.inline"
                                                                         "refactor.rewrite" "source" "source.organizeImports")))
                                                "resolveSupport" (dict "properties" '("edit")))
                             "inlayHint" (dict))
        "window" (dict "workDoneProgress" #t "showMessage" (dict))))

;;; The server's notifications and requests.

;; The setting at SECTION ("a.b") of SETTINGS, or null.
(define (setting settings section)
  (let loop ((v settings) (keys (if (or (not section) (eq? section 'null) (equal? section "")) '() (string-split section "."))))
    (cond ((null? keys) v)
          ((and (dict? v) (dict-contains? v (car keys))) (loop (dict-ref v (car keys)) (cdr keys)))
          (else 'null))))

(define (path-is-directory? p)
  (and (string? p)
       (or (string-suffix? "/" p)
           (and (not (remote-path? p))
                (let ((attrs (guard (e (#t #f)) (file-attributes p))))
                  (and attrs (eq? (car attrs) 'directory)))))))

(define (session-modes-for ls)
  (let ((declared (lsp-server-modes (session-server ls))))
    (if (pair? declared)
        (map mode-name (mode-chain (car declared)))
        (let* ((bufs (sort (filter-map (lambda (b)
                                         (let ((p (document-path (buffer-document b))))
                                           (and p (cons p b))))
                                       (session-buffers ls))
                           (lambda (a b) (string<? (car a) (car b))))))
          (if (pair? bufs)
              (map mode-name (mode-chain (buffer-mode (cdr (car bufs)))))
              '())))))

(define (session-root-settings-context ls)
  (let ((root (session-root ls)))
    (make-settings-context root
                           #:modes (session-modes-for ls)
                           #:load? (not (remote-path? root)))))

(define (lsp-effective-settings server where)
  "Return the effective LSP settings dict for SERVER at WHERE.
Overlays `lsp-settings` at WHERE (preserving `(unset)` removals) onto
SERVER's declared defaults."
  (json-object-overlay (lsp-server-settings server)
                       (option-json-overlay where 'lsp-settings)))

(define (dir-under-root? dir root)
  (and (string? dir) (string? root)
       (not (remote-path? dir)) (not (remote-path? root))
       (guard (e (#t #f))
         (let ((d (project-settings-canonical-dir dir))
               (r (project-settings-canonical-dir root)))
           (or (string=? d r) (string-prefix? r d))))))

(define (canonical-path-under-root? path root)
  (and (string? path) (string? root)
       (not (remote-path? path)) (not (remote-path? root))
       (not (private-path? path))
       (let* ((dir (if (path-is-directory? path) path (directory-of path)))
              (exists? (guard (e (#t #f)) (file-exists? path)))
              (real (and exists? (guard (e (#t #f)) (file-truename path)))))
         (and (dir-under-root? dir root)
              (or (not exists?)
                  (and (string? real)
                       (not (private-path? real))
                       (dir-under-root? (if (path-is-directory? real) real (directory-of real))
                                        root)))))))

(define (buffer-in-session-scope? ls b)
  (let* ((d (and b (buffer-document b)))
         (bp (and d (document-path d))))
    (and d
         (not (document-private? d))
         (or (not bp) (not (private-path? bp)))
         (and (memq b (session-buffers ls)) #t)
         (or (not bp)
             (and (not (remote-path? bp))
                  (canonical-path-under-root? bp (session-root ls)))))))

(define (scope-uri->settings-where ls scope-uri)
  (let ((p (and (string? scope-uri) (not (eq? scope-uri 'null)) (uri-file-path scope-uri)))
        (root (session-root ls)))
    (if (or (not p) (remote-path? p) (private-path? p))
        (session-root-settings-context ls)
        (let* ((d (cached-open-document-at p))
               (b (and d (document-buffer d))))
          (cond
            ((and d (document-private? d))
             (session-root-settings-context ls))
            ((and b
                  (buffer-in-session-scope? ls b)
                  (canonical-path-under-root? p root))
             b)
            ((path-is-directory? p)
             (if (and (guard (e (#t #f)) (file-exists? p))
                      (canonical-path-under-root? p root))
                 (make-settings-context p #:modes (session-modes-for ls) #:load? #t)
                 (session-root-settings-context ls)))
            (else
             (let ((pdir (directory-of p)))
               (if (and (dir-under-root? pdir root)
                        (guard (e (#t #f)) (file-exists? pdir))
                        (canonical-path-under-root? p root))
                   (make-settings-context pdir
                                          #:path p
                                          #:modes (map mode-name (mode-chain (mode-for-file p)))
                                          #:load? #t)
                   (session-root-settings-context ls)))))))))

(define (session-config-snapshot ls)
  (let* ((server (session-server ls))
         (root-eff (lsp-effective-settings server (session-root-settings-context ls)))
         (buf-entries (sort (filter-map (lambda (b)
                                          (let* ((d (buffer-document b))
                                                 (p (and d (not (document-private? d)) (document-path d))))
                                            (and p (cons p (lsp-effective-settings server b)))))
                                        (session-buffers ls))
                            (lambda (a b) (string<? (car a) (car b))))))
    (cons root-eff (cons root-eff buf-entries))))

(define (dir-affects-session? ls dir)
  (guard (e (#t #f))
    (let* ((d (project-settings-canonical-dir (if (string-suffix? "/" dir) dir (string-append dir "/"))))
           (root (session-root ls))
           (r (project-settings-canonical-dir (if (string-suffix? "/" root) root (string-append root "/")))))
      (or (string=? d r)
          (string-prefix? d r)
          (string-prefix? r d)))))

(define (subdir-of-session? ls dir)
  (and (string? dir)
       (guard (e (#t #f))
         (let* ((d (project-settings-canonical-dir (if (string-suffix? "/" dir) dir (string-append dir "/"))))
                (root (session-root ls))
                (r (project-settings-canonical-dir (if (string-suffix? "/" root) root (string-append root "/")))))
           (and (string-prefix? r d) (not (string=? d r)))))))

(define (push-session-configuration! ls [force? #f])
  (guard (e (#t #f))
    (let* ((snap (session-config-snapshot ls))
           (root-eff (car snap))
           (fp (cdr snap)))
      (when (or force? (not (equal? fp (session-last-settings ls))))
        (set-session-last-settings! ls fp)
        (lsp-notify ls "workspace/didChangeConfiguration" (dict "settings" root-eff))))))

(define (lsp-refresh-configuration! [dir #f])
  "Push `workspace/didChangeConfiguration` to live sessions under DIR.
When DIR is `#f`, checks all live sessions and notifies those whose
effective settings changed without restarting them. Sessions still
initializing are marked dirty and flushed upon becoming ready."
  (for-each
   (lambda (ls)
     (when (or (not dir) (dir-affects-session? ls dir))
       (case (session-state ls)
         ((ready)
          (push-session-configuration! ls (and dir (subdir-of-session? ls dir))))
         ((starting)
          (set-session-config-dirty! ls #t)))))
   (hash-table-values %sessions)))

(define (on-ask ls method params)
  (cond ((equal? method "workspace/configuration")
         (map (lambda (item)
                (let ((where (scope-uri->settings-where ls (dict-ref item "scopeUri" #f))))
                  (setting (lsp-effective-settings (session-server ls) where)
                           (dict-ref item "section" #f))))
              (vector->list (dict-ref params "items" #()))))
        ((member method '("window/workDoneProgress/create" "client/registerCapability" "client/unregisterCapability"))
         'null)
        ((equal? method "workspace/inlayHint/refresh")
         ;; Asked again where they are next shown.
         ;; Kept meanwhile, as of no revision: asked again where shown,
         ;; and what was being asked is not wanted.
         (for-each (lambda (t)
                     (set-tracked-asking! t '())
                     (set-tracked-hints! t (map (lambda (w) (cons -1 (cdr w))) (tracked-hints t))))
                   (hash-table-values (session-documents ls)))
         'null)
        ((equal? method "workspace/workspaceFolders")
         (list (dict "uri" (file-uri (session-root ls)) "name" (session-root ls))))
        ((equal? method "workspace/applyEdit")
         (let ((r (guard (e (#t (list 'failed 0 (error-text e)))) (apply-workspace-edit ls (dict-ref params "edit") '()))))
           (if (eq? (car r) 'ok)
               (dict "applied" #t)
               (begin
                 (say (caddr r))
                 (dict "applied" #f "failureReason" (caddr r) "failedChange" (cadr r))))))
        ((equal? method "window/showMessageRequest")
         (say (dict-ref params "message" ""))
         'null)
        (else rpc-unsupported)))

(define (on-note ls method params)
  (unless (eq? (session-state ls) 'dead)
    (cond ((equal? method "textDocument/publishDiagnostics") (note-diagnostics! ls params))
          ((equal? method "$/progress") (note-progress! ls params))
          ((equal? method "window/showMessage")
           (when (<= (dict-ref params "type" 4) 2)
             (say (string-append (symbol->string (lsp-server-name (session-server ls))) ": " (dict-ref params "message" "")))))
          (else #f))))

;; Progress the server reports: shown in the mode line while it lasts.
(define (note-progress! ls params)
  (let* ((token (dict-ref params "token" #f)) (value (dict-ref params "value" (dict))) (kind (dict-ref value "kind" "")))
    (cond ((equal? kind "end") (hash-table-delete! (session-progress ls) token))
          (else
           (let* ((old (hash-table-ref/default (session-progress ls) token #f))
                  (title (dict-ref value "title" (if old (car old) "")))
                  (message (dict-ref value "message" #f))
                  (percent (dict-ref value "percentage" #f)))
             (hash-table-set! (session-progress ls) token
                              (list title
                                    (string-append title
                                                   (if (and message (not (eq? message 'null))) (string-append " " message) "")
                                                   (if (number? percent) (string-append " " (number->string (exact (round percent))) "%") "")))))))))

;;; Starting and ending

(define (start-session! server root)
  (let* ((site (execution-site-for root #:policy 'project))
         (env (execution-site-resolved-environment site))
         (ep (session-endpoint-of root))
         (eid (env-delta-id env))
         (key (session-key ep server root eid))
         (existing (hash-table-ref/default %sessions key #f)))
    (if (and existing (memq (session-state existing) '(starting ready)))
        existing
        (begin
          (set! %generation (+ %generation 1))
          (let* ((ls (%make-session server root ep eid #f 'starting (make-channel) (make-channel) (dict) (make-hash-table) (make-hash-table) %generation #f #f #f))
                 (name (symbol->string (lsp-server-name server)))
                 (log (session-log ls))
                 (stderr (lsp-log-stderr-count log)))
            ;; Reserve key synchronously after env resolution so concurrent attaches never double-start.
            (hash-table-set! %sessions key ls)
            (guard (e (#t
                       (when (eq? (hash-table-ref/default %sessions key #f) ls)
                         (hash-table-delete! %sessions key))
                       (set-session-state! ls 'dead)
                       (channel-close (session-ready ls))
                       (channel-close (session-gone ls))
                       (raise e)))
              (lsp-log-mark! log (string-append "started: " (string-join (lsp-server-command server) " ")))
              (set-session-conn! ls (rpc-connect (car (lsp-server-command server)) (cdr (lsp-server-command server))
                                                 #:directory root
                                                 #:environment env
                                                 #:on-note (lambda (m p) (on-note ls m p))
                                                 #:on-ask (lambda (m p) (on-ask ls m p))
                                                 #:on-dead (lambda () (session-ended! ls stderr))
                                                 #:on-event (lambda (direction text) (lsp-log-event! log direction text)))))
            (spawn (lambda ()
                     (guard (e (#t (say (string-append name ": " (error-text e)))
                                   (let ((buffers (session-buffers ls)))
                                     (end-session! ls)
                                     (session-lost! ls buffers))))
               (let ((answer (lsp-request ls "initialize"
                                          (dict "processId" 'null
                                                "clientInfo" (dict "name" "techne")
                                                "rootUri" (file-uri root) "rootPath" root
                                                "workspaceFolders" (list (dict "uri" (file-uri root) "name" root))
                                                "initializationOptions" (lsp-server-initialization server)
                                                "capabilities" (client-capabilities))
                                          #:timeout 60000)))
                 (set-session-capabilities! ls (dict-ref answer "capabilities" (dict)))
                 (lsp-notify ls "initialized" (dict))
                 (let* ((snap (session-config-snapshot ls))
                        (eff (car snap))
                        (fp (cdr snap))
                        (any-buf? (any (lambda (e) (pair? (dict-keys (cdr e)))) (cdr fp))))
                   (set-session-last-settings! ls fp)
                   (when (or (pair? (dict-keys eff))
                             (pair? (dict-keys (lsp-server-settings server)))
                             any-buf?)
                     (lsp-notify ls "workspace/didChangeConfiguration" (dict "settings" eff))))
                 ;; The documents waiting are opened, then it is ready:
                 ;; what waits for it finds them there.
                 (set-session-state! ls 'ready)
                 (set-session-ready-at! ls (current-milliseconds))
                 (for-each (lambda (t) (open-tracked! ls t)) (hash-table-values (session-documents ls)))
                 (when (session-config-dirty? ls)
                   (set-session-config-dirty! ls #f)
                   (push-session-configuration! ls #t))
                 (channel-close (session-ready ls))
                 (say (string-append name " ready in " (abbreviate-path root)))))))
            ls)))))

;; The process ended: by itself, said; asked to, by `end-session!'.
;; STDERR is where its run's stderr starts in its log.
(define (session-ended! ls [stderr 0])
  (guard (e (#t #f)) (channel-close (session-gone ls)))
  (lsp-log-mark! (session-log ls) "ended")
  (unless (memq (session-state ls) '(stopping dead))
    (set-session-state! ls 'dead)
    (let ((last (lsp-log-stderr-tail (session-log ls) stderr)) (buffers (session-buffers ls)))
      (forget-session! ls)
      (let ((again (session-lost! ls buffers)))
        (say (string-append (symbol->string (lsp-server-name (session-server ls))) " ended"
                            (if last (string-append ": " last) "")
                            (cond ((number? again) (string-append "; reconnecting in " (number->string (quotient again 1000)) "s"))
                                  ((eq? again 'gave-up) "; not again, after that many tries: M-x lsp-restart")
                                  (else ""))))))))

;; The buffers LS's documents are shown in.
(define (session-buffers ls)
  (filter-map (lambda (t) (document-buffer (tracked-document t))) (hash-table-values (session-documents ls))))

;;; Reconnecting: a server that ended unasked, having been ready (or
;;; starting again after that), is started again for its buffers after
;;; a while, a longer one each time; reset once it has been ready a
;;; minute. What was being asked of it is not asked again.

(define lsp-reconnect-delays '(1000 3000 10000 30000))

;; A server's and root's reconnecting: the tries made, its buffers,
;; whether one is waited for (pending), or it gave up.
(define-record-type reconnect
  (make-reconnect attempts buffers state)
  reconnect?
  (attempts reconnect-attempts)
  (buffers reconnect-buffers)
  (state reconnect-state set-reconnect-state!))

;; By (endpoint, server, root) key (excluding env-id so env shifts share backoff).
(define %reconnects (make-hash-table))

;; LS ended unasked, serving BUFFERS: start it again later, or not.
;; Return the delay in milliseconds, `gave-up', or #f.
(define (session-lost! ls buffers)
  (let* ((key (reconnect-key-of ls))
         (old (hash-table-ref/default %reconnects key #f))
         (ready-at (session-ready-at ls))
         (attempts (cond ((and ready-at (>= (- (current-milliseconds) ready-at) 60000)) 0)
                         (old (reconnect-attempts old))
                         (else 0)))
         (buffers (filter (lambda (b) (option b 'lsp-mode)) buffers)))
    (cond ((not (and (or ready-at old) (option #f 'lsp-autoreconnect) (pair? buffers)))
           (hash-table-delete! %reconnects key)
           #f)
          ((>= attempts (length lsp-reconnect-delays))
           (hash-table-set! %reconnects key (make-reconnect attempts buffers 'gave-up))
           'gave-up)
          (else
           (let ((entry (make-reconnect (+ attempts 1) buffers 'pending))
                 (delay (list-ref lsp-reconnect-delays attempts))
                 (server (session-server ls)) (root (session-root ls)))
             (hash-table-set! %reconnects key entry)
             (spawn (lambda ()
                      (sleep delay)
                      ;; Not if asked otherwise meanwhile (M-x lsp,
                      ;; lsp-restart, lsp-shutdown).
                      (when (eq? (hash-table-ref/default %reconnects key #f) entry)
                        (set-reconnect-state! entry 'started)
                        (let ((next (start-session! server root)))
                          (for-each (lambda (b) (when (and (memq b (buffer-list)) (option b 'lsp-mode)) (track! next b)))
                                    buffers)))))
             delay)))))

;; Forget the reconnecting of buffer B's servers: asked for by hand.
(define (forget-reconnects! b)
  (for-each (lambda (kv) (when (memq b (reconnect-buffers (cdr kv))) (hash-table-delete! %reconnects (car kv))))
            (hash-table->alist %reconnects)))

;; How buffer B's servers' reconnecting is, for the mode line: pending,
;; gave-up, or #f.
(define (reconnect-state-of b)
  (let ((states (filter-map (lambda (r) (and (memq b (reconnect-buffers r)) (reconnect-state r)))
                            (hash-table-values %reconnects))))
    (cond ((memq 'pending states) 'pending)
          ((memq 'gave-up states) 'gave-up)
          (else #f))))

;; LS's log: its server's and root's, across its runs.
(define (session-log ls)
  (let ((eid (session-env-id ls)))
    (lsp-log (session-key-of ls)
             (string-append (symbol->string (lsp-server-name (session-server ls))) " "
                            (abbreviate-path (session-root ls))
                            (if (string=? eid "base")
                                ""
                                (string-append " [" (substring eid 0 (min 8 (string-length eid))) "]"))))))

;; LS is no more: out of the table (its slot, unless a successor took
;; it), what waits for it let go, its documents' followers ended.
(define (forget-session! ls)
  (guard (e (#t #f)) (channel-close (session-ready ls)))
  (let ((key (session-key-of ls)))
    (when (eq? (hash-table-ref/default %sessions key #f) ls)
      (hash-table-delete! %sessions key)))
  (for-each forget-tracked! (hash-table-values (session-documents ls))))

;; End LS: a server that is up (WAS ready) is asked to shut down and
;; exit, and given a second to; then its process is killed.
(define (end-session! ls #:was [was (session-state ls)])
  (unless (eq? was 'dead)
    (set-session-state! ls 'stopping)
    (when (eq? was 'ready)
      (guard (e (#t #f))
        (lsp-request ls "shutdown" 'null #:timeout 2000)
        (lsp-notify ls "exit" 'null)
        (select (recv (session-gone ls) (v) #t) (timeout 1000 #f))))
    (rpc-close! (session-conn ls))
    (set-session-state! ls 'dead)
    (forget-session! ls)
    (say (string-append (symbol->string (lsp-server-name (session-server ls))) " shut down"))))

(define (await-ready ls)
  "Wait in this task for the session LS to be ready; return #f if it died."
  (channel-recv (session-ready ls))
  (eq? (session-state ls) 'ready))


(include "documents.scm")
(include "commands.scm")
(include "edits.scm")
