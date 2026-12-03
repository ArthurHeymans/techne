;;; Forge reads are local, even when the checkout is on another machine.
;;; A provider supplies its endpoint and normalizes its own wire format.

(define (forge-segment? s)
  (and (> (string-length s) 0) (not (member s '("." "..")))
       (every (lambda (c) (or (char<=? #\a c #\z) (char<=? #\A c #\Z) (char<=? #\0 c #\9)
                             (memv c '(#\- #\_ #\.)))) (string->list s))))

(define (github-repository remote)
  (let ((prefix (find (lambda (p) (string-prefix? p remote))
                      '("https://github.com/" "git@github.com:" "ssh://git@github.com/"))))
    (and prefix
         (let* ((name (substring remote (string-length prefix) (string-length remote)))
                (plain (if (string-suffix? ".git" name) (substring name 0 (- (string-length name) 4)) name))
                (parts (string-split plain "/")))
           (and (= (length parts) 2) (every forge-segment? parts) (string-downcase plain))))))

(define (github-get path #:query [query #f])
  ;; Fixed host; never use an API response or repository config as an API URL.
  ;; Disable curlrc, permit only HTTPS, and don't follow redirects.
  (string->json (run (or (get-environment-variable "HOME") "/") "curl"
                    (append '("-q" "--proto" "=https" "--silent" "--show-error" "--fail"
                              "--connect-timeout" "5" "--max-time" "15" "--max-filesize" "2097152"
                              "--header" "Accept: application/vnd.github+json")
                            (if query (list "--get" "--data-urlencode" query) '())
                            (list (string-append "https://api.github.com/repos/" path))))))

(define (github-topic obj)
  (let ((head (dict-ref obj "head" (dict))) (base (dict-ref obj "base" (dict)))
        (user (dict-ref obj "user" #f)))
    (list (dict-ref obj "number") (dict-ref obj "title" "") (dict-ref obj "state" "")
          (dict-ref obj "draft" #f) (dict-ref head "sha" "") (dict-ref base "sha" "")
          (if (dict? user) (forge-field user "login" "unknown author") "unknown author")
          (forge-field base "ref" "unknown base") (forge-field head "label" "unknown source"))))

(define (github-open-pulls name page source)
  (let* ((head-label (and source (string-append (car (string-split (car source) "/")) ":" (cdr source))))
         (objects (vector->list (github-get (string-append name "/pulls?state=open&per_page=30&page=" (number->string page))
                                            #:query (and head-label (string-append "head=" head-label))))))
    (map github-topic
         (if (not source) objects
             (filter (lambda (obj)
                       (let* ((head (dict-ref obj "head" (dict))) (repo (dict-ref head "repo" #f))
                              (repo-name (and (dict? repo) (dict-ref repo "full_name" #f))))
                         (and (string? repo-name) (string-ci=? repo-name (car source))
                              (equal? (dict-ref head "ref" #f) (cdr source))))) objects)))))

(define (github-published-files name base head)
  ;; A compare of object IDs cannot silently follow a force-pushed PR.
  (let ((comparison (github-get (string-append name "/compare/" base "..." head "?per_page=1"))))
    (map (lambda (file) (cons (dict-ref file "filename" "") (dict-ref file "patch" #f)))
         (vector->list (dict-ref comparison "files" #())))))

(define (github-discussion name number page)
  (let* ((suffix (string-append (number->string number) "/comments?per_page=30&page=" (number->string page)))
         (task (spawn (lambda () (vector->list (github-get (string-append name "/issues/" suffix))))))
         (line (vector->list (github-get (string-append name "/pulls/" suffix))))
         (general (task-join task)))
    (cons (or (= 30 (length general)) (= 30 (length line))) (append general line))))

(define (github-checks name head page)
  (let ((response (github-get (string-append name "/commits/" head "/check-runs?per_page=30&page=" (number->string page)))))
    (cons (dict-ref response "total_count" 0) (vector->list (dict-ref response "check_runs" #())))))

(define-record-type vc-forge-provider
  (make-forge-provider title parse list-open published-files discussion checks)
  forge-provider?
  (title forge-provider-title)
  (parse forge-provider-parse)
  (list-open forge-provider-list-open)
  (published-files forge-provider-published-files)
  (discussion forge-provider-discussion)
  (checks forge-provider-checks))

(define %github (make-forge-provider "GitHub" github-repository github-open-pulls github-published-files github-discussion github-checks))

(define (forge-remote repo remote)
  (let ((parse (forge-provider-parse %github)))
    (or (and remote (or (parse (string-append "https://github.com/" remote))
                      (error "Expected a GitHub owner/repo override")))
        (parse
         (chomp (if (eq? (car repo) 'git) (run-in repo '("remote" "get-url" "origin"))
                    (let ((origin (find (lambda (line) (string-prefix? "origin " line))
                                        (nonempty-lines (jj-read repo '("git" "remote" "list"))))))
                      (if origin (substring origin 7 (string-length origin)) "")))))
      (error "No supported GitHub origin; set vc-forge-repository to owner/repo"))))

(define %forge-slot (make-request-slot))

(define-mode vc-forge-mode
  "Browse read-only forge topics and their published revision IDs."
  #:parent 'special-mode
  #:directory (lambda (b) (normal-directory (cadr (hash-table-ref (buffer-state b) 'repo))))
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("RET" vc-forge-inspect) ("j" vc-forge-jump) ("d" vc-forge-discussion) ("C" vc-forge-checks) ("g" vc-forge) ("?" vc-forge-help)
           ("n" vc-next-item) ("p" vc-previous-item) ("]" vc-forge-next-page) ("[" vc-forge-previous-page) ("q" vc-forge-return))
  #:normal '(("RET" vc-forge-inspect) ("j" vc-forge-jump) ("d" vc-forge-discussion) ("C" vc-forge-checks) ("g r" vc-forge) ("?" vc-forge-help)
             ("n" vc-next-item) ("p" vc-previous-item) ("]" vc-forge-next-page) ("[" vc-forge-previous-page) ("q" vc-forge-return)))

(define (forge-context s)
  (let ((b (session-buffer s)))
    (unless (or (status-buffer? b) (and b (memq (buffer-mode b) '(vc-forge-mode vc-log-mode vc-refs-mode))))
      (error "Open version control status first"))
    (buffer-state b)))

(define (forge-buffer repo name source)
  (let ((buffer-name (string-append "*forge " name (if source (string-append " ← " (car source) ":" (cdr source)) "") " · " (cadr repo) "*")))
    (or (buffer-named buffer-name)
        (let ((st (make-hash-table)))
          (hash-table-set! st 'repo repo)
          (hash-table-set! st 'forge name)
          (hash-table-set! st 'source source)
          (make-generated-buffer! buffer-name (make-presentation) 'vc-forge-mode #:state st)))))

(define (render-forge! b topics failure)
  (let* ((st (buffer-state b)) (name (hash-table-ref st 'forge)))
    (hash-table-set! st 'topics topics)
    (hash-table-set! st 'rows
      (present! (buffer-document b)
        (append (list (row (list (list (string-append name " · " (forge-provider-title %github) " pull requests") 'heading)) #:key 'head)
                      (row (list (list (string-append "Read only · open PRs · page " (number->string (hash-table-ref/default st 'page 1))
                                                      " · [/] page · RET files · d discussion · C checks") 'shadow)) #:key 'keys))
                (if failure (list (row (list (list (string-append "Stale: " (label failure)) 'warning)) #:key 'stale)) '())
                (let ((source (hash-table-ref/default st 'source #f)))
                  (if source (list (row (list "Published source: " (list (label (string-append (car source) ":" (cdr source))) 'link)) #:key 'source)) '()))
                (if (and (null? topics) (not failure)) (list (row "No matching open pull requests" #:key 'empty)) '())
                (map (lambda (p)
                       (let ((number (car p)))
                         (row (list (list (string-append "#" (number->string number)) 'keyword) "  " (label (cadr p))
                                    (if (list-ref p 3) (list "  · draft" 'shadow) ""))
                              #:key number #:target (target 'vc-forge-topic (list (hash-table-ref st 'repo) name p))))) topics))))))

(define (read-forge-page! s page #:ref [ref #f])
  (let* ((st (forge-context s)) (repo (hash-table-ref st 'repo)) (name (hash-table-ref/default st 'forge #f))
         (origin (session-buffer s)) (config (option origin 'vc-forge-repository))
         (source (hash-table-ref/default st 'source #f)))
    (message! s "Reading GitHub pull requests…")
    (request! %forge-slot
              (lambda ()
                (let* ((name (or name (forge-remote repo (or config #f))))
                       (source (if ref (cons (forge-remote repo #f) ref) source)))
                  (list name source ((forge-provider-list-open %github) name page source))))
              (lambda (result)
                (guard (e (#t (message! s (error-text e))))
                  (let* ((b (forge-buffer repo (car result) (cadr result))) (contents (buffer-state b)) (topics (caddr result)))
                    (if (and (> page 1) (null? topics)) (message! s "No further open pull requests")
                        (begin
                          (hash-table-set! contents 'page page)
                          (render-forge! b topics #f)
                          (when (eq? origin (session-buffer s)) (show-buffer! s b))
                          (message! s #f))))))
              #:fail (lambda (e)
                       (when name
                         (let ((b (forge-buffer repo name source)))
                           (render-forge! b (hash-table-ref/default (buffer-state b) 'topics '()) (error-text e))))
                       (message! s (error-text e))))))

(define-command (vc-forge s n)
  "List or refresh open pull requests from the GitHub origin."
  (read-forge-page! s (hash-table-ref/default (forge-context s) 'page 1)))

(define-command (vc-forge-local-topic s n)
  "Find public PRs from this branch, or the selected bookmark, at origin."
  (let* ((origin (session-buffer s)) (repo (hash-table-ref (forge-context s) 'repo))
         (t (target-at (doc s) (point s)))
         (rev (if (and t (eq? (target-kind t) 'vc-change)) (cadr (target-value t)) "@")))
    (unless (status-buffer? origin) (error "Open status to select a branch or bookmark"))
    (request! (make-request-slot)
              (lambda ()
                (if (eq? (car repo) 'git)
                    (list (chomp (run-in repo '("symbolic-ref" "--quiet" "--short" "HEAD"))))
                    (nonempty-lines (jj-read repo (list "bookmark" "list" "-r" rev
                                                       "-T" "if(remote, \"\", name ++ \"\\n\")")))))
              (lambda (refs)
                (when (eq? origin (session-buffer s))
                  (cond ((null? refs) (message! s "No local bookmark on this recorded change"))
                        ((null? (cdr refs)) (read-forge-page! s 1 #:ref (car refs)))
                        (else (completing-read s "Find PRs from bookmark at origin: " refs
                                #:accept (lambda (s c) (read-forge-page! s 1 #:ref (candidate-text c))))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-forge-next-page s n)
  "Read the next page of open pull requests."
  (read-forge-page! s (+ 1 (hash-table-ref/default (forge-context s) 'page 1))))

(define-command (vc-forge-previous-page s n)
  "Read the preceding page of open pull requests."
  (let ((page (hash-table-ref/default (forge-context s) 'page 1)))
    (if (> page 1) (read-forge-page! s (- page 1)) (message! s "Already on the first page"))))

(define-command (vc-forge-return s n)
  "Return from the pull-request list to the repository status."
  (show-buffer! s (status-buffer (hash-table-ref (forge-context s) 'repo))))

(define (forge-at-point s)
  (let ((t (target-at (doc s) (point s))))
    (if (and t (eq? (target-kind t) 'vc-forge-topic)) (target-value t)
        (error "Move to a pull request first"))))

(define (review-sha? s)
  (and (string? s) (= (string-length s) 40)
       (every (lambda (c) (or (char<=? #\0 c #\9) (char<=? #\a c #\f))) (string->list s))))

(define-mode vc-review-mode
  "Inspect a read-only comparison pinned to published Git objects."
  #:parent 'special-mode
  #:layer vc-patch-bands
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("n" vc-next-item) ("p" vc-previous-item) ("j" vc-forge-jump) ("d" vc-forge-discussion)
           ("C" vc-forge-checks) ("[" vc-review-previous-page) ("]" vc-review-next-page) ("q" vc-review-return) ("?" vc-review-help))
  #:normal '(("n" vc-next-item) ("p" vc-previous-item) ("j" vc-forge-jump) ("d" vc-forge-discussion)
             ("C" vc-forge-checks) ("[" vc-review-previous-page) ("]" vc-review-next-page) ("q" vc-review-return) ("?" vc-review-help)))

(define-command (vc-review-return s n)
  "Return to the buffer that opened this pull request view."
  (let* ((origin (hash-table-ref (buffer-state (session-buffer s)) 'origin))
         (document (buffer-document origin)) (here (session-view s)) (popped (sget s 'popped)))
    (when (and popped (document=? (view-document popped) (view-document here)) (> (length (session-panes s)) 1))
      (run-command s 'quit-window 1))
    (let ((shown (list-index (lambda (pane) (document=? document (view-document pane))) (session-panes s))))
      (if shown (sset! s 'focus shown) (show-buffer! s origin)))))

(define-command (vc-review-help s n)
  "Show the ways to navigate a pinned comparison."
  (message! s "n/p item · j reviewed commit · d discussion · C checks · q back"))

(define (show-review-rows! s origin topic view rows #:pagination [pagination #f])
  (let* ((name (cadr topic)) (p (caddr topic)) (head (list-ref p 4)) (base (list-ref p 5))
         (name (string-append "*PR " name " #" (number->string (car p)) " " view " @ " (substring head 0 8)
                              " · " (hex-encode (sha-256 (call-with-output-string
                                                         (lambda (p) (write (list (car topic) base head) p))))) "*"))
         (b (or (buffer-named name) (make-generated-buffer! name (make-presentation) 'vc-review-mode #:state (make-hash-table))))
         (st (buffer-state b)))
    ;; Keep the opening path when revisiting a subview, so jumping back
    ;; and forth between Discussion and Checks doesn't make a return loop.
    (unless (hash-table-ref/default st 'origin #f) (hash-table-set! st 'origin origin))
    (hash-table-set! st 'topic topic)
    (hash-table-set! st 'pagination pagination)
    (hash-table-set! st 'rows
      (present! (buffer-document b)
        (append (list (row (list (list (label (cadr p)) 'heading)) #:key 'head)
                      (row (list (list (string-append "#" (number->string (car p)) " · " (list-ref p 6) " · "
                                                      (list-ref p 8) " → " (list-ref p 7)) 'shadow)) #:key 'topic)
                      (row (list (list (string-append "Published " base " → " head) 'shadow)) #:key 'pin)
                      (row (list (list (string-append "Read only · " view " · n/p item · d discussion · C checks · q back") 'shadow)) #:key 'keys))
                rows)))
    (when (eq? origin (session-buffer s)) (pop-to-buffer! s b))))

(define (show-published-files! s origin topic files)
  (show-review-rows! s origin topic "Files"
    (cons (row (string-append (number->string (length files)) " files returned · GitHub limit 300") #:key 'limit)
          (apply append
            (map (lambda (f i)
                   (let ((patch (cdr f)))
                     (cons (row (list (list (label (car f)) 'link)) #:key (list 'file (car f))
                                #:target (target 'vc-review-file (car f)))
                           (if (string? patch) (patch-display (nonempty-lines patch) #:key i)
                               (list (row "Patch unavailable" #:key (list 'unavailable i)))))))
                 files (iota (length files)))))))

(define (current-review-topic s)
  (let ((b (session-buffer s)))
    (if (and b (eq? (buffer-mode b) 'vc-review-mode))
        (hash-table-ref (buffer-state b) 'topic) (forge-at-point s))))

(define (forge-field obj key fallback)
  (let ((value (dict-ref obj key #f))) (if (string? value) (label value) fallback)))

(define (discussion-rows messages head page)
  (cons (row (string-append "Current topic discussion · page " (number->string page) " · [/] page") #:key 'limit)
        (if (null? messages) (list (row "No comments returned" #:key 'empty))
            (apply append
              (map (lambda (obj i)
                     (let* ((user (dict-ref obj "user" #f)) (path (forge-field obj "path" #f))
                            (commit (forge-field obj "commit_id" #f))
                            (lineno (or (dict-ref obj "line" #f) (dict-ref obj "original_line" #f)))
                            (author (if (dict? user) (forge-field user "login" "Unknown") "Unknown"))
                            (content (dict-ref obj "body" ""))
                            (lines (if (string? content) (string-split (substring content 0 (min (string-length content) 2000)) "\n") '())))
                       (cons (row (list (list author 'keyword)
                                        (if path (string-append " · " path (if (integer? lineno) (string-append ":" (number->string lineno)) ""))
                                            " · general comment")
                                        (if path (list (cond ((not commit) " · revision unavailable")
                                                             ((string=? commit head) " · on displayed head")
                                                             (else (string-append " · other revision " commit)))
                                                       'shadow) ""))
                                  #:key (list 'comment i) #:target (target 'vc-review-entry i))
                             (append (map (lambda (line j) (row (string-append "  " (label line)) #:key (list 'comment i j)))
                                          lines (iota (length lines)))
                                     (if (and (string? content) (> (string-length content) 2000))
                                         (list (row "  Comment truncated" #:key (list 'truncated i))) '())))))
                   messages (iota (length messages)))))))

(define (read-discussion-page! s page)
  (let* ((origin (session-buffer s)) (topic (current-review-topic s)) (name (cadr topic)) (p (caddr topic)))
    (request! %forge-slot
              (lambda () ((forge-provider-discussion %github) name (car p) page))
              (lambda (result)
                (guard (e (#t (message! s (error-text e))))
                  (if (and (> page 1) (null? (cdr result)))
                      (begin (hash-table-set! (buffer-state origin) 'pagination (list 'discussion (- page 1) #f))
                             (message! s "No further comments"))
                      (show-review-rows! s origin topic "Discussion" (discussion-rows (cdr result) (list-ref p 4) page)
                                         #:pagination (list 'discussion page (car result))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-forge-discussion s n)
  "Read general and line comments for the selected GitHub pull request."
  (read-discussion-page! s 1))

(define (read-checks-page! s page)
  (let* ((origin (session-buffer s)) (topic (current-review-topic s)) (name (cadr topic)) (head (list-ref (caddr topic) 4)))
    (unless (review-sha? head) (error "Pull request has no reviewed commit ID"))
    (request! %forge-slot
              (lambda () ((forge-provider-checks %github) name head page))
              (lambda (result)
                (guard (e (#t (message! s (error-text e))))
                  (let* ((checks (cdr result)) (offset (* (- page 1) 30)) (total (car result)))
                    (if (and (> page 1) (null? checks)) (message! s "No further checks")
                        (show-review-rows! s origin topic "Checks"
                          (cons (row (string-append "Check runs for displayed head · page " (number->string page) " · "
                                                    (number->string (length checks)) " on this page of " (number->string total) " runs · [/] page") #:key 'limit)
                                (map (lambda (obj i)
                                       (row (list (list (forge-field obj "name" "Unnamed check") 'keyword) "  "
                                                  (forge-field obj "status" "unknown")
                                                  (let ((done (forge-field obj "conclusion" #f))) (if done (string-append " · " done) "")))
                                            #:key (list 'check (+ offset i)) #:target (target 'vc-review-entry i))) checks (iota (length checks))))
                          #:pagination (list 'checks page (> total (+ offset (length checks)))))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-forge-inspect s n)
  "Inspect the published files for the pull request at point."
  (let* ((origin (session-buffer s)) (v (forge-at-point s)) (name (cadr v)) (p (caddr v)) (head (list-ref p 4)) (base (list-ref p 5)))
    (unless (and (review-sha? head) (review-sha? base)) (error "Pull request has no revision pin"))
    (request! %forge-slot
              (lambda () ((forge-provider-published-files %github) name base head))
              (lambda (files)
                (guard (e (#t (message! s (error-text e))))
                  (show-published-files! s origin v files)))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-forge-checks s n)
  "Read check runs for the exact displayed pull request head commit."
  (read-checks-page! s 1))

(define (step-review-page! s delta)
  (let* ((b (session-buffer s))
         (state (and (eq? (buffer-mode b) 'vc-review-mode) (hash-table-ref/default (buffer-state b) 'pagination #f))))
    (if (not state) (message! s "Open Discussion or Checks to browse pages")
        (let ((page (+ (cadr state) delta)) (discussion? (eq? (car state) 'discussion)))
          (cond ((and (> delta 0) (not (caddr state))) (message! s (if discussion? "No further comments" "No further check runs")))
                ((< page 1) (message! s "Already on the first page"))
                (discussion? (read-discussion-page! s page))
                (else (read-checks-page! s page)))))))

(define-command (vc-review-next-page s n)
  "Read the next page of comments or check runs."
  (step-review-page! s 1))

(define-command (vc-review-previous-page s n)
  "Read the preceding page of comments or check runs."
  (step-review-page! s -1))

(define-command (vc-forge-jump s n)
  "Inspect the exact reviewed commit if it is in this checkout."
  (let* ((v (current-review-topic s)) (repo (car v)) (sha (list-ref (caddr v) 4)))
    (unless (review-sha? sha) (error "Pull request has no reviewed commit ID"))
    (show-target-diff! s (target 'vc-reviewed (list repo sha)))))

(define-command (vc-forge-help s n)
  "Show the keys for browsing GitHub pull requests."
  (message! s "n/p topic · [/] page · RET files · d discussion · C checks · j reviewed commit · q status"))

(define-mode vc-evidence-mode
  "Review the observed state after a missing write reply."
  #:parent 'special-mode
  #:keys '(("a" vc-acknowledge-write) ("g" vc-remote-outcome) ("j" vc-evidence-jump) ("q" vc-evidence-return))
  #:normal '(("a" vc-acknowledge-write) ("g r" vc-remote-outcome) ("j" vc-evidence-jump) ("q" vc-evidence-return)))

(define (show-write-evidence! s status attempt seen pending?)
  (let* ((repo (hash-table-ref (buffer-state status) 'repo))
         (name (string-append "*VC evidence " (cadr repo) "*"))
         (b (or (buffer-named name)
                (make-generated-buffer! name (make-presentation) 'vc-evidence-mode #:state (make-hash-table))))
         (st (buffer-state b))
         (summary (vc-evidence-summary (cadr attempt) seen)))
    (hash-table-set! st 'status status)
    (hash-table-set! st 'attempt (and pending? attempt))
    (hash-table-set! st 'seen seen)
    (present! (buffer-document b)
        (append
          (list (row (list (list (if pending? "Write outcome unknown · writes blocked" "Acknowledged · outcome still unknown") 'warning)))
                (row (list (list (string-append (cond ((not pending?) "q status")
                                                     (seen "g refresh · a acknowledge · q status")
                                                     (else "g retry observation · q status"))
                                               (if (vc-evidence-observed-id seen) " · j inspect observed commit" "")) 'shadow)))
                (row (list (list "No write was replayed. These observations do not prove the outcome." 'shadow)))
                (row "")
                (row (list (list "Attempt: " 'heading) (label (car attempt)))))
          (if (null? summary) '() (list (row (list (list (string-join summary " · ") 'keyword)))))
          (append-map (lambda (group)
                        (cons (row (list (list (car group) 'heading)))
                              (map (lambda (line) (row (string-append "  " (label line))))
                                   (string-split (cdr group) "; "))))
                      (list (cons "Before dispatch" (cadr attempt))
                            (cons "Observed after reconnect" (or seen "Not available; writes remain blocked."))))))
    (pop-to-buffer! s b)))

(define-command (vc-evidence-jump s n)
  "Inspect the exact observed commit if it is already in this repository."
  (let* ((st (buffer-state (session-buffer s)))
         (repo (hash-table-ref (buffer-state (hash-table-ref st 'status)) 'repo))
         (id (vc-evidence-observed-id (hash-table-ref st 'seen))))
    (unless id (error "No observed commit ID is available"))
    (show-target-diff! s (target 'vc-reviewed (list repo id)))))

(define-command (vc-evidence-return s n)
  "Return to the status for this write."
  (let* ((status (hash-table-ref (buffer-state (session-buffer s)) 'status))
         (shown (list-index (lambda (p) (document=? (view-document p) (buffer-document status))) (session-panes s))))
    (if shown (sset! s 'focus shown) (show-buffer! s status))))

(define-command (vc-acknowledge-write s n)
  "Acknowledge an unknown outcome and permit new writes, replaying nothing."
  (let* ((st (buffer-state (session-buffer s)))
         (status (hash-table-ref st 'status)) (attempt (hash-table-ref st 'attempt)) (seen (hash-table-ref st 'seen))
         (repo (hash-table-ref (buffer-state status) 'repo)) (recovery (vc-recovery-state repo)))
    (unless (and attempt seen (eq? attempt (hash-table-ref/default recovery 'unresolved #f)))
      (error "There is no current observation to acknowledge; refresh first"))
    (completing-read s "Acknowledge uncertainty and permit new writes? " '("no" "yes")
      #:accept (lambda (s c)
                 (when (and (string=? (candidate-text c) "yes") (eq? attempt (hash-table-ref/default recovery 'unresolved #f)))
                   (vc-recovery-acknowledge! repo attempt seen)
                   (render-status! status)
                   (show-write-evidence! s status attempt seen #f)
                   (message! s "Outcome still unknown; no write replayed"))))))

(define-command (vc-remote-outcome s n)
  "Inspect an unresolved remote write without replaying it."
  (let* ((b (session-buffer s))
         (st (and b (case (if (status-buffer? b) 'vc-status-mode (buffer-mode b))
                      ((vc-status-mode) (buffer-state b))
                      ((vc-evidence-mode) (buffer-state (hash-table-ref (buffer-state b) 'status)))
                      ((vc-commit-mode) (buffer-state (caddr (buffer-state b))))
                      ((vc-operations-mode vc-forge-mode)
                       (buffer-state (status-buffer (hash-table-ref (buffer-state b) 'repo))))
                      (else #f))))
         (recovery (and st (vc-recovery-state (hash-table-ref st 'repo))))
         (attempt (and recovery (hash-table-ref/default recovery 'unresolved #f))))
    (unless st (error "Open version control status first"))
    (when (hash-table-ref/default recovery 'write-running #f) (error "Remote write awaiting reply"))
    (let ((repo (hash-table-ref st 'repo)) (status (status-buffer (hash-table-ref st 'repo))))
      (if (not attempt)
          (let ((last (hash-table-ref/default recovery 'last-unresolved #f)))
            (unless last (error "No unresolved write in this repository's status buffer"))
            (show-write-evidence! s status last (caddr last) #f))
          (begin
            (message! s "Observing repository without replaying the write…")
            (request! (make-request-slot)
                      (lambda () (write-observation repo (drop attempt 3)))
                      (lambda (seen)
                        (when (and (eq? b (session-buffer s)) (eq? attempt (hash-table-ref/default recovery 'unresolved #f)))
                          (show-write-evidence! s status attempt seen #t)
                          (message! s #f)))
                      #:fail (lambda (e)
                               (when (and (eq? b (session-buffer s)) (eq? attempt (hash-table-ref/default recovery 'unresolved #f)))
                                 (show-write-evidence! s status attempt #f #t)
                                 (message! s (error-text e))))))))))

;; A menu of COMMANDS, ("KEY  Description" . command), titled PROMPT.
(define (vc-choose-command s prompt commands)
  (vc-transient! s
    (list (let ((title (string-trim prompt)))
            (if (string-suffix? ":" title) (substring title 0 (- (string-length title) 1)) title))
          (cons "Commands"
                (map (lambda (c)
                       (let* ((text (car c)) (i (or (string-contains text "  ") (string-length text))))
                         (list 'suffix (substring text 0 i) (string-trim (substring text i (string-length text))) (cdr c))))
                     commands)))))

