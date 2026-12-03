;;; Command implementations

(define (run-lsp! s n)
  (let ((b (or (current-buffer s) (error "No buffer"))))
    (forget-reconnects! b)
    (when (null? (lsp-attach! b)) (message! s "No language server serves this buffer"))))

(define (run-lsp-events! s n)
  (let* ((b (current-buffer s))
         (here (if b (map session-log (lsp-buffer-sessions b)) '()))
         (live (map session-log (hash-table-values %sessions)))
         ;; With no server left running, the logs of those that ran.
         (logs (cond ((pair? here) here) ((pair? live) live) (else (lsp-logs)))))
    (cond ((null? logs) (error "No language server's log"))
          ((null? (cdr logs)) (show-lsp-log! s (car logs)))
          (else (completing-read s "Log of: " (map lsp-log-name logs)
                                 #:accept (lambda (s c)
                                            (let ((log (find (lambda (l) (equal? (lsp-log-name l) (candidate-text c))) logs)))
                                              (when log (show-lsp-log! s log)))))))))

(define (run-lsp-shutdown! s n)
  (let ((b (or (current-buffer s) (error "No buffer"))))
    (forget-reconnects! b)
    (set-option! 'lsp-mode #f #:buffer b)
    (for-each (lambda (ls)
                (for-each (lambda (t) (let ((tb (document-buffer (tracked-document t))))
                                        (when tb (set-option! 'lsp-mode #f #:buffer tb))))
                          (hash-table-values (session-documents ls)))
                (stop-session! ls))
              (lsp-buffer-sessions b))))

;; End LS in a task of its own, marked stopping now: its process ending
;; meanwhile is not a crash to reconnect after.
(define (stop-session! ls)
  (let ((was (session-state ls)))
    (unless (memq was '(stopping dead))
      (set-session-state! ls 'stopping)
      (spawn (lambda () (end-session! ls #:was was))))))

(define (run-lsp-restart! s n)
  (let* ((b (or (current-buffer s) (error "No buffer")))
         (existing (lsp-buffer-sessions b)))
    (forget-reconnects! b)
    (if (null? existing)
        (lsp-attach! b)
        (for-each (lambda (ls)
                    (let ((buffers (filter-map (lambda (t) (document-buffer (tracked-document t))) (hash-table-values (session-documents ls))))
                          (next (begin (hash-table-delete! %sessions (session-key-of ls))
                                       (start-session! (session-server ls) (session-root ls)))))
                      (stop-session! ls)
                      (for-each (lambda (b) (track! next b)) buffers)))
                  existing))))

(define (goto-diagnostic! s forward)
  (let* ((p (point s))
         (found (document-diagnostics (doc s)))
         (next (if forward
                   (find (lambda (x) (> (car x) p)) found)
                   (find (lambda (x) (< (car x) p)) (reverse found)))))
    (if next
        (begin (move! s (lambda (h) (car next)))
               (message! s (cadddr next)))
        (message! s (if forward "No diagnostic after point" "No diagnostic before point")))))

(define (run-lsp-next-diagnostic! s n) (goto-diagnostic! s #t))
(define (run-lsp-previous-diagnostic! s n) (goto-diagnostic! s #f))

(define (run-lsp-diagnostics! s n)
  (let* ((d (doc s)) (revision (document-revision d)))
    (when (null? (document-diagnostics d)) (error "No diagnostics"))
    (completing-read s "Diagnostic: "
                     (map (lambda (x)
                            (candidate (string-append (case (caddr x) ((1) "error") ((2) "warning") ((3) "info") (else "hint"))
                                                      ": " (car (string-split (cadddr x) "
")))
                                       #:annotation (string-append (list-ref x 4) ":" (number->string (line-number d (car x))))
                                       #:target (target 'location (location d (car x) #:revision revision))))
                          (document-diagnostics d))
                     #:preview (lambda (s c) (act-default! s (candidate-target c))))))

;;; Asking: the answers that take the editor somewhere or change the text.

;; The sessions of buffer B whose servers say they do CAPABILITY.
(define (sessions-with b capability)
  (filter (lambda (ls) (or (eq? (session-state ls) 'starting) (lsp-session-capability ls capability)))
          (lsp-buffer-sessions b)))

;; Ask the first of the sessions of D's buffer doing CAPABILITY, with the
;; params MAKE gives (session) once it has D as it is, queued before any
;; edit after it; return (session revision . answer), REVISION the one of
;; D the server answered of, or #f where none answers.
(define (ask-first d capability method make)
  (let ((b (document-buffer d)))
    (let loop ((sessions (if b (sessions-with b capability) '())))
      (and (pair? sessions)
           (let* ((ls (car sessions))
                  (answer (and (await-ready ls) (lsp-session-capability ls capability)
                               (lsp-document-request ls d method (lambda (revision) (make ls))))))
             (if (and answer (not (eq? (cdr answer) 'null))) (cons ls answer) (loop (cdr sessions))))))))

;; What an answer of `ask-first` holds: its session, the revision it was
;; of, and the answer.
(define (found-session found) (car found))
(define (found-revision found) (cadr found))
(define (found-answer found) (cddr found))

(define (as-list v) (cond ((vector? v) (vector->list v)) ((dict? v) (list v)) ((pair? v) v) (else '())))

;; Locations an answer names, as xref items.
(define (location-items ls answer)
  (filter-map (lambda (loc) (let ((l (lsp-location ls loc))) (and l (xref-item l)))) (as-list answer)))

(define symbol-kinds
  '#("" "file" "module" "namespace" "package" "class" "method" "property" "field" "constructor" "enum" "interface"
     "function" "variable" "constant" "string" "number" "boolean" "array" "object" "key" "null" "enum member"
     "struct" "event" "operator" "type parameter"))

(define (xref-find s kind d pos pattern)
  (case kind
    ((symbols)
     (let ((found (ask-first d "workspaceSymbolProvider" "workspace/symbol" (lambda (ls) (dict "query" pattern)))))
       (and found
            (filter-map (lambda (sym)
                          (let ((l (lsp-location (found-session found) (dict-ref sym "location" (dict)))))
                            (and l (xref-item l #:summary (string-append (dict-ref sym "name" "") "  "
                                                                         (let ((k (dict-ref sym "kind" 0)))
                                                                           (if (< 0 k (vector-length symbol-kinds)) (vector-ref symbol-kinds k) "")))))))
                        (as-list (found-answer found))))))
    (else
     (let* ((what (case kind
                    ((definitions) '("definitionProvider" . "textDocument/definition"))
                    ((references) '("referencesProvider" . "textDocument/references"))
                    ((implementations) '("implementationProvider" . "textDocument/implementation"))
                    (else '("typeDefinitionProvider" . "textDocument/typeDefinition"))))
            (found (ask-first d (car what) (cdr what)
                              (lambda (ls)
                                (let ((at (lsp-text-document-position ls d pos)))
                                  (if (eq? kind 'references) (dict-set at "context" (dict "includeDeclaration" #t)) at))))))
       (and found (location-items (found-session found) (found-answer found)))))))


;;; Eldoc helpers

;; Markup as markdown: MarkupContent, MarkedString, or a list of them.
;; With FENCES #f, code fences are dropped, their code kept: text for the
;; echo area. Else it is markdown to render (*eldoc*): a MarkedString's
;; code fenced in its language, plain text escaped to read as it is.
(define (markup-text v #:fences [fences #f])
  (cond ((string? v) v)
        ((dict? v) (let ((value (dict-ref v "value" "")))
                     (cond ((and fences (equal? (dict-ref v "kind" #f) "plaintext")) (markdown-escape value))
                           ((not (dict-contains? v "language")) (if fences value (strip-fences value)))
                           (fences (string-append "```" (dict-ref v "language" "") "\n" value "\n```"))
                           (else value))))
        ((or (vector? v) (pair? v)) (string-join (map (lambda (x) (markup-text x #:fences fences)) (as-list v)) "\n\n"))
        (else "")))

(define (strip-fences text)
  (string-join (filter (lambda (l) (not (string-prefix? "```" (string-trim l)))) (string-split text "\n")) "\n"))


;; The character index of TEXT at UTF-16 unit U (clamped to its end).
(define (utf16-index text u)
  (let loop ((cs (string->list text)) (units 0) (i 0))
    (if (or (null? cs) (>= units u))
        i
        (loop (cdr cs) (+ units (if (> (char->integer (car cs)) #xFFFF) 2 1)) (+ i 1)))))

(define (utf16-length text) (fold (lambda (c n) (+ n (if (> (char->integer c) #xFFFF) 2 1))) 0 (string->list text)))


(define (eldoc-diagnostics-say s d pos full)
  (let ((found (lsp-diagnostics-at d pos)))
    (and (pair? found)
         (string-join (map (lambda (x) (string-append (cadddr x) " [" (list-ref x 4) "]")) found) "
"))))

(define (eldoc-signature-say s d pos full)
  (and (not full)
       (let* ((found (ask-first d "signatureHelpProvider" "textDocument/signatureHelp"
                                (lambda (ls) (lsp-text-document-position ls d pos))))
              (help (and found (found-answer found)))
              (signatures (and help (as-list (dict-ref help "signatures" #())))))
         (and (pair? signatures)
              (let* ((n (dict-ref help "activeSignature" 0))
                     (sig (list-ref signatures (if (and (integer? n) (< -1 n (length signatures))) n 0)))
                     (label (dict-ref sig "label" ""))
                     (params (as-list (dict-ref sig "parameters" #())))
                     (k (dict-ref sig "activeParameter" (dict-ref help "activeParameter" #f)))
                     (param (and (integer? k) (< -1 k (length params)) (dict-ref (list-ref params k) "label" #f))))
                ;; The argument at point in brackets, as Eldoc bolds
                ;; it. Its offsets count UTF-16 units, whatever
                ;; the positions' encoding.
                (let ((span (cond ((and (pair? param) (= (length param) 2)) param)
                                  ((and (vector? param) (= (vector-length param) 2)) (vector->list param))
                                  ;; A parameter given by its text: where it is.
                                  ((string? param)
                                   (let ((at (string-contains label param)))
                                     (and at (list (utf16-length (substring label 0 at))
                                                   (utf16-length (substring label 0 (+ at (string-length param))))))))
                                  (else #f))))
                  (if (not span)
                      label
                      (let ((a (utf16-index label (car span))) (b (utf16-index label (cadr span))))
                        (string-append (substring label 0 a) "[" (substring label a b) "]"
                                       (substring label b (string-length label)))))))))))

(define (eldoc-hover-say s d pos full)
  (let ((found (ask-first d "hoverProvider" "textDocument/hover" (lambda (ls) (lsp-text-document-position ls d pos)))))
    (and found
         (let* ((contents (dict-ref (found-answer found) "contents" ""))
                (text (markup-text contents)))
           (and (not (string=? (string-trim text) ""))
                ;; The echo area: the signature, not the
                ;; documentation under the rule. *eldoc*: all of
                ;; it, as markdown, rendered.
                (if full (markup-text contents #:fences #t) (car (string-split text "
---"))))))))

