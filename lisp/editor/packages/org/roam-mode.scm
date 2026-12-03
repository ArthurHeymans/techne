;; ----- Knowledge graph (org-mem / org-node), auto todo-filetag & capture -----

(define (org-visit-node! s nd)
  (let* ((path (org-mem-node-path nd))
         (pos (org-mem-node-pos nd))
         (d (file-document (absolute-path path))))
    (show-document! s d)
    (move! s (lambda (_) (min pos (document-length (doc s)))))))

(define (unique-node-path dir title)
  ;; Allocate a non-existent filename so a same-second collision never drops the new ID.
  (let ((base (org-node-filename dir title)))
    (if (not (path-exists? base))
        base
        (let ((stem (if (string-suffix? ".org" base)
                        (substring base 0 (- (string-length base) 4))
                        base)))
          (let loop ((n 2))
            (let ((cand (string-append stem "-" (number->string n) ".org")))
              (if (not (path-exists? cand)) cand (loop (+ n 1)))))))))

(define (org-create-node! title)
  (let* ((dir (org-resolved-directory))
         (_ (make-directory dir))
         (path (unique-node-path dir title))
         (nid (org-new-id))
         (content (org-new-node-content title #:id nid))
         (d (file-document (absolute-path path)))
         (v (make-view d "user")))
    (view-edit-at! v (document-revision d) (list (list 0 0 content)) "new")
    (save-document! d)
    (let ((pair (org-doc-outline d)))
      (when %org-mem
        (org-mem-update-file! %org-mem (absolute-path path) (car pair) (cdr pair) #:live #f)))
    (values d nid path)))

(define (node-choice-candidates idx)
  ;; Build disambiguated (display-label . org-mem-node) alist including aliases.
  (let* ((raw '())
         (counts (make-hash-table))
         (add! (lambda (lbl nd)
                 (hash-table-set! counts lbl (+ 1 (hash-table-ref/default counts lbl 0)))
                 (set! raw (cons (cons lbl nd) raw)))))
    (for-each
     (lambda (nd)
       (let* ((title (org-mem-node-title nd))
              (opath (org-mem-node-outline-path nd))
              (suffix (if (pair? opath)
                          (string-append "  (" (string-join opath " / ") ")")
                          ""))
              (lbl (string-append title suffix)))
         (add! lbl nd)
         (for-each (lambda (al) (add! (string-append al "  → " title) nd))
                   (org-mem-node-aliases nd))))
     (org-mem-all-nodes idx))
    (let* ((pass1
            (map (lambda (p)
                   (let ((lbl (car p))
                         (nd (cdr p)))
                     (if (> (hash-table-ref/default counts lbl 0) 1)
                         (cons (string-append lbl "  [" (abbreviate-path (org-mem-node-path nd)) "]") nd)
                         p)))
                 (reverse raw)))
           (counts2 (make-hash-table)))
      (for-each (lambda (p)
                  (hash-table-set! counts2 (car p) (+ 1 (hash-table-ref/default counts2 (car p) 0))))
                pass1)
      (map (lambda (p)
             (let ((lbl (car p))
                   (nd (cdr p)))
               (if (> (hash-table-ref/default counts2 lbl 0) 1)
                   (cons (string-append lbl " @" (number->string (org-mem-node-pos nd))) nd)
                   p)))
           pass1))))

(define-command (org-mem-refresh s n)
  "Resync the in-memory `org-mem` index across watched directories."
  (set! %org-mem #f)
  (let* ((idx (org-mem-current-index))
         (st (org-mem-stats idx)))
    (message! s (string-append "org-mem indexed " (number->string (car st))
                               " files, " (number->string (cdr st)) " nodes"))))

(define-command (org-update-todo-tag s n)
  "Sync `todo` in `#+filetags:` with open TODOs in this buffer."
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (edits (org-edit-update-todo-filetag (car pair) (cdr pair))))
    (if (null? edits)
        (message! s "Filetags already up to date")
        (begin
          (org-apply-session-edits! s edits)
          (message! s "Updated #+filetags: todo")))))

(add-hook! 'before-save 'org-auto-todo-filetag
           (lambda (s d)
             (let ((b (document-buffer d))
                   (p (document-path d)))
               (when (and b p
                          (eq? (buffer-mode b) 'org-mode)
                          (option b 'org-auto-todo-filetag)
                          (path-in-dir? p (org-resolved-directory)))
                 (let* ((pair (org-doc-outline d))
                        (edits (org-edit-update-todo-filetag (car pair) (cdr pair))))
                   (when (pair? edits)
                     (let ((v (make-view d "user")))
                       (view-edit-at! v (document-revision d) edits "new"))))))))

(add-hook! 'document-saved 'org-mem-on-save
           (lambda (s d)
             (let ((b (document-buffer d))
                   (p (document-path d)))
               (when (and b p %org-mem (eq? (buffer-mode b) 'org-mode))
                 (let ((pair (org-doc-outline d)))
                   (org-mem-update-file! %org-mem (absolute-path p) (car pair) (cdr pair) #:live #f))))))

(define (cand->string cand)
  (if (string? cand) cand (candidate-text cand)))

(define-command (org-node-find s n)
  "Find an Org ID-node by title or alias, or create a new timestamped node."
  (let* ((idx (org-mem-current-index))
         (cands (node-choice-candidates idx))
         (labels (map car cands)))
    (completing-read s "Node: " labels
                     #:require-match #f
                     #:accept
                     (lambda (s cand)
                       (let* ((choice (cand->string cand))
                              (trimmed (string-trim choice)))
                         (unless (string=? trimmed "")
                           (let ((hit (assoc choice cands)))
                             (if hit
                                 (org-visit-node! s (cdr hit))
                                 (let-values (((d _nid _path) (org-create-node! trimmed)))
                                   (show-document! s d)
                                   (move! s (lambda (_) (document-length (doc s))))
                                   (message! s (string-append "Created node: " trimmed)))))))))))

(define-command (org-node-insert-link s n)
  "Insert an `[[id:...][...]]` link to an Org node at point."
  (let* ((orig-v (session-view s))
         (orig-d (view-document orig-v))
         (orig-rev (document-revision orig-d))
         (orig-pos (view-pos orig-v))
         (idx (org-mem-current-index))
         (cands (node-choice-candidates idx))
         (labels (map car cands)))
    (completing-read s "Link to node: " labels
                     #:require-match #f
                     #:accept
                     (lambda (s cand)
                       (let* ((choice (cand->string cand))
                              (trimmed (string-trim choice)))
                         (unless (string=? trimmed "")
                           (check-editable! orig-v)
                           (if (not (= (document-revision orig-d) orig-rev))
                               (message! s "Buffer changed; link insertion cancelled")
                               (let* ((hit (assoc choice cands))
                                      (created-path #f)
                                      (id+title
                                       (if hit
                                           (cons (org-mem-node-id (cdr hit))
                                                 (org-mem-node-title (cdr hit)))
                                           (let-values (((_d nid npath) (org-create-node! trimmed)))
                                             (set! created-path npath)
                                             (cons nid trimmed))))
                                      (link-text (string-append "[[id:" (car id+title) "][" (cdr id+title) "]]")))
                                 (guard (e (#t
                                            (when created-path
                                              (guard (_ (#t #f)) (delete-file created-path)))
                                            (raise e)))
                                   (view-edit-at! orig-v orig-rev (list (list orig-pos orig-pos link-text)) "new"))))))))))

(define-command (org-node-visit-random s n)
  "Jump to a random Org ID-node in the `org-mem` index."
  (let* ((idx (org-mem-current-index))
         (all (org-mem-all-nodes idx))
         (len (length all)))
    (if (= len 0)
        (message! s "No Org nodes indexed")
        (let ((nd (list-ref all (modulo (current-milliseconds) len))))
          (org-visit-node! s nd)
          (message! s (string-append "Random node: " (org-mem-node-title nd)))))))

(define (current-node-id-at s)
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (text (car pair))
         (ol (cdr pair))
         (h (org-heading-at ol (point s)))
         (hid (and h (org-heading-property text ol h "ID"))))
    (or hid (org-file-prop ol "ID"))))

(define (backlink-at s)
  (let* ((b (current-buffer s))
         (st (and b (buffer-state b)))
         (table (and (hash-table? st) (hash-table-ref/default st 'table #f)))
         (r (and table (row-at (buffer-document b) table (point s))))
         (t (and r (row-target r))))
    (and t (eq? (target-kind t) 'org-backlink) (target-value t))))

(define-command (org-backlinks-goto s n)
  "Jump to the source location of the Org backlink at point."
  (let ((lk (backlink-at s)))
    (if (not lk)
        (message! s "No backlink on this line")
        (let ((d (file-document (absolute-path (org-mem-link-source-path lk)))))
          (show-document! s d)
          (move! s (lambda (_) (min (org-mem-link-pos lk) (document-length (doc s)))))))))

(define-mode org-backlinks-mode
  "Interactive lens of backlinks targeting an Org ID-node.
\\[org-backlinks-goto] jumps to the citing node."
  #:parent 'special-mode
  #:keys '(("RET" org-backlinks-goto))
  #:normal '(("RET" org-backlinks-goto)))

(define-command (org-node-backlinks s n)
  "Show all Org backlinks pointing to the current heading or file `:ID:`."
  (if (not (eq? (buffer-mode (session-buffer s)) 'org-mode))
      (message! s "Not in an Org buffer")
      (let ((nid (current-node-id-at s)))
    (if (not nid)
        (message! s "Current heading/file has no :ID: property")
        (let* ((idx (org-mem-current-index))
               (nd (org-mem-find-node idx nid))
               (title (if nd (org-mem-node-title nd) nid))
               (links (org-mem-backlinks idx nid))
               (rows
                (append
                 (list (row #:key "header:bl"
                            (list (list (string-append "Backlinks to " title " (" (number->string (length links)) ")")
                                        'org.agenda.header)))
                       (row #:key "sep:bl" ""))
                 (if (null? links)
                     (list (row #:key "empty:bl" (list (list "  (no backlinks)" 'org.keyword))))
                     (let loop ((ls links) (i 0) (acc '()))
                       (if (null? ls)
                           (reverse acc)
                           (let ((lk (car ls)))
                             (loop (cdr ls) (+ i 1)
                                   (cons (row #:key (string-append "bl:" (number->string i))
                                              #:target (target 'org-backlink lk)
                                              (list (list (string-append "  " (org-mem-link-source-title lk) "  ") 'org.heading.2)
                                                    (list (org-mem-link-context lk) 'org.keyword)))
                                         acc))))))))
               (st (make-hash-table))
               (d (make-presentation))
               (table (present! d rows))
               (buf (make-generated-buffer! "*Org Backlinks*" d 'org-backlinks-mode #:state st)))
          (hash-table-set! st 'table table)
          (pop-to-buffer! s buf))))))

(define (org-mem-grep-hits idx query)
  ;; Return list of org-mem-link records for every line matching QUERY (case-insensitive).
  (let* ((qlow (string-downcase query))
         (files-tbl (org-mem-index-files idx))
         (hits '()))
    (for-each
     (lambda (path)
       (let* ((f (hash-table-ref files-tbl path))
              (txt (org-mem-file-text f))
              (title (org-mem-file-title f))
              (len (string-length txt)))
         (let loop ((pos 0) (byte-pos 0))
           (when (< pos len)
             (let* ((nl (let scan ((i pos))
                          (cond ((>= i len) len)
                                ((char=? (string-ref txt i) #\newline) i)
                                (else (scan (+ i 1))))))
                    (line (substring txt pos nl))
                    (next-pos (if (< nl len) (+ nl 1) len))
                    (line-bytes (bytevector-length (string->utf8 (substring txt pos next-pos)))))
               (when (string-contains (string-downcase line) qlow)
                 (set! hits (cons (make-org-mem-link path #f title query byte-pos (string-trim line))
                                  hits)))
               (loop next-pos (+ byte-pos line-bytes)))))))
     (sort (hash-table-keys files-tbl) string<?))
    (reverse hits)))

(define-command (org-node-grep s n)
  "Search text across all Org files indexed by `org-mem`."
  (completing-read
   s "Grep Org nodes: " '()
   #:require-match #f
   #:accept
   (lambda (s cand)
     (let ((q (string-trim (cand->string cand))))
       (unless (string=? q "")
         (let* ((idx (org-mem-current-index))
                (hits (org-mem-grep-hits idx q))
                (rows
                 (append
                  (list (row #:key "header:grep"
                             (list (list (string-append "Org Grep: \"" q "\" (" (number->string (length hits)) " matches)")
                                         'org.agenda.header)))
                        (row #:key "sep:grep" ""))
                  (if (null? hits)
                      (list (row #:key "empty:grep" (list (list "  (no matches)" 'org.keyword))))
                      (let loop ((hs hits) (i 0) (acc '()))
                        (if (null? hs)
                            (reverse acc)
                            (let ((lk (car hs)))
                              (loop (cdr hs) (+ i 1)
                                    (cons (row #:key (string-append "grep:" (number->string i))
                                               #:target (target 'org-backlink lk)
                                               (list (list (string-append "  " (org-mem-link-source-title lk) "  ") 'org.heading.2)
                                                     (list (org-mem-link-context lk) 'org.keyword)))
                                          acc))))))))
                (st (make-hash-table))
                (d (make-presentation))
                (table (present! d rows))
                (buf (make-generated-buffer! "*Org Grep*" d 'org-backlinks-mode #:state st)))
           (hash-table-set! st 'table table)
           (pop-to-buffer! s buf)))))))

(define %capture-draft-prefix "# Org Capture (C-c C-c to commit, C-c C-k to cancel)\n")

(define (strip-capture-header txt)
  (if (string-prefix? "# Org Capture " txt)
      (let ((nl (string-index txt #\newline)))
        (if nl (substring txt (+ nl 1)) ""))
      txt))

(define-command (org-capture-finalize s n)
  "Commit the active `*Org Capture*` draft to its target and return."
  (let* ((b (current-buffer s))
         (st (and b (buffer-state b)))
         (commit (and (hash-table? st) (hash-table-ref/default st 'capture-commit #f)))
         (ret (and (hash-table? st) (hash-table-ref/default st 'capture-return #f))))
    (if (not commit)
        (message! s "Not in an Org capture draft buffer")
        (let ((body (strip-capture-header (document-string (doc s)))))
          (unless (eq? (commit s body) #f)
            (when (and ret (buffer-document ret))
              (show-buffer! s ret))
            (when b (drop-buffer! s b)))))))

(define-command (org-capture-kill s n)
  "Discard the active `*Org Capture*` draft without modifying the target."
  (let* ((b (current-buffer s))
         (st (and b (buffer-state b)))
         (ret (and (hash-table? st) (hash-table-ref/default st 'capture-return #f))))
    (when (and ret (buffer-document ret))
      (show-buffer! s ret))
    (when b (drop-buffer! s b))
    (message! s "Capture cancelled")))

(define-minor-mode org-capture-mode
  "Minor mode for editing an `*Org Capture*` draft buffer."
  #:keys '(("C-c C-c" org-capture-finalize)
           ("C-c C-k" org-capture-kill))
  #:normal '(("SPC m c" org-capture-finalize)
             ("SPC m k" org-capture-kill)))

(define (open-capture-draft! s label initial-body commit-fn)
  (let* ((ret (current-buffer s))
         (hdr (string-append "# Org Capture: " label " — C-c C-c to commit, C-c C-k to cancel\n"))
         (d (make-document (string-append hdr initial-body)))
         (st (make-hash-table))
         (buf (make-generated-buffer! "*Org Capture*" d 'org-mode #:state st)))
    (hash-table-set! st 'capture-commit commit-fn)
    (hash-table-set! st 'capture-return ret)
    (show-buffer! s buf)
    (unless (option buf 'org-capture-mode)
      (toggle-mode! s 'org-capture-mode))
    (move! s (lambda (_) (document-length (doc s))))
    (message! s "Edit capture draft: C-c C-c to commit, C-c C-k to cancel")))

(define (capture-into-file! s path header-thunk body-text #:heading [h #f] #:save [save? #f])
  (let* ((abs (absolute-path path))
         (parent (let loop ((i (- (string-length abs) 1)))
                   (cond ((< i 0) #f)
                         ((char=? (string-ref abs i) #\/) (substring abs 0 i))
                         (else (loop (- i 1)))))))
    (when (and parent (> (string-length parent) 0))
      (make-directory parent))
    (let* ((d (file-document abs))
           (v (make-view d "user")))
      (when (= (document-length d) 0)
        (let ((hdr (header-thunk)))
          (when (and hdr (> (string-length hdr) 0))
            (view-edit-at! v (document-revision d) (list (list 0 0 hdr)) "new"))))
      (let* ((txt (document-string d))
             (edits (org-capture-append-edits txt body-text #:heading h))
             (insert-pos (car (car edits))))
        (view-edit-at! v (document-revision d) edits "new")
        (when save? (save-document! d))
        (let ((pair (org-doc-outline d)))
          (when %org-mem
            (org-mem-update-file! %org-mem abs (car pair) (cdr pair) #:live (not save?))))
        (show-document! s d)
        (move! s (lambda (_) (min (+ insert-pos (org-utf8-length body-text)) (document-length (doc s)))))))))

(define-command (org-capture s n)
  "Capture a daily note, meeting note, new ID-node, node entry, or TODO."
  (let ((templates '("d — Daily note"
                     "m — Meeting note"
                     "n — New node"
                     "r — Capture into node"
                     "t — Quick TODO (daily)"))
        (use-draft? (option (current-buffer s) 'org-capture-use-draft)))
    (completing-read
     s "Capture template: " templates
     #:require-match #f
     #:accept
     (lambda (s cand)
       (let ((choice (cand->string cand)))
         (cond
           ((or (string=? choice "d") (string-prefix? "d " choice))
            (completing-read
             s "Daily heading: " '()
             #:require-match #f
             #:accept
             (lambda (s tcand)
               (let* ((title (cand->string tcand))
                      (day (car (local-now)))
                      (path (org-capture-daily-path (org-resolved-daily-directory) day))
                      (body (string-append "* " (string-trim title) "\n")))
                 (if use-draft?
                     (open-capture-draft! s "Daily note" body
                                          (lambda (s final-body)
                                            (capture-into-file! s path
                                                                (lambda () (org-capture-daily-header day))
                                                                final-body)
                                            (message! s "Captured daily note")))
                     (begin
                       (capture-into-file! s path (lambda () (org-capture-daily-header day)) body)
                       (message! s "Captured daily note")))))))
           ((or (string=? choice "t") (string-prefix? "t " choice))
            (completing-read
             s "TODO: " '()
             #:require-match #f
             #:accept
             (lambda (s tcand)
               (let* ((title (cand->string tcand))
                      (day (car (local-now)))
                      (path (org-capture-daily-path (org-resolved-daily-directory) day))
                      (body (string-append "* TODO " (string-trim title) "\n")))
                 (if use-draft?
                     (open-capture-draft! s "Quick TODO" body
                                          (lambda (s final-body)
                                            (capture-into-file! s path
                                                                (lambda () (org-capture-daily-header day))
                                                                final-body)
                                            (message! s "Captured TODO")))
                     (begin
                       (capture-into-file! s path (lambda () (org-capture-daily-header day)) body)
                       (message! s "Captured TODO")))))))
           ((or (string=? choice "m") (string-prefix? "m " choice))
            (let ((def-title (option #f 'org-meeting-default-title))
                  (def-part (option #f 'org-meeting-default-participants)))
              (completing-read
               s (string-append "Meeting (" def-title "): ") (list def-title)
               #:require-match #f
               #:accept
               (lambda (s mcand)
                 (let* ((mtitle (cand->string mcand))
                        (t (if (string=? (string-trim mtitle) "") def-title (string-trim mtitle))))
                   (completing-read
                    s (string-append "Participants (" def-part "): ") (list def-part)
                    #:require-match #f
                    #:accept
                    (lambda (s pcand)
                      (let* ((part (cand->string pcand))
                             (p (if (string=? (string-trim part) "") def-part (string-trim part)))
                             (np (local-now))
                             (day (car np))
                             (path (org-capture-meeting-path (org-resolved-daily-directory) day t))
                             (body (org-capture-meeting-entry t p np)))
                        (if use-draft?
                            (open-capture-draft! s (string-append "Meeting: " t) body
                                                 (lambda (s final-body)
                                                   (capture-into-file! s path
                                                                       (lambda () (org-capture-daily-header day))
                                                                       final-body)
                                                   (message! s (string-append "Captured meeting: " t))))
                            (begin
                              (capture-into-file! s path (lambda () (org-capture-daily-header day)) body)
                              (message! s (string-append "Captured meeting: " t))))))))))))
           ((or (string=? choice "n") (string-prefix? "n " choice))
            (completing-read
             s "New node title: " '()
             #:require-match #f
             #:accept
             (lambda (s tcand)
               (let ((t (string-trim (cand->string tcand))))
                 (unless (string=? t "")
                   (let-values (((d _nid _path) (org-create-node! t)))
                     (show-document! s d)
                     (move! s (lambda (_) (document-length (doc s))))
                     (message! s (string-append "Created node: " t))))))))
           ((or (string=? choice "r") (string-prefix? "r " choice))
            (let* ((idx (org-mem-current-index))
                   (cands (node-choice-candidates idx)))
              (completing-read
               s "Target node: " (map car cands)
               #:require-match #f
               #:accept
               (lambda (s ncand)
                 (let* ((nchoice (cand->string ncand))
                        (hit (assoc nchoice cands)))
                   (if (not hit)
                       (message! s "Node not found")
                       (let ((nd (cdr hit)))
                         (completing-read
                          s "Entry heading: " '()
                          #:require-match #f
                          #:accept
                          (lambda (s tcand)
                            (let* ((title (cand->string tcand))
                                   (target-path (org-mem-node-path nd))
                                   (nid (org-mem-node-id nd))
                                   (file-node? (not (org-mem-node-heading-index nd)))
                                   (resolve-target
                                    (lambda ()
                                      (let* ((d (file-document (absolute-path target-path)))
                                             (pair (org-doc-outline d)))
                                        (if file-node?
                                            (and (equal? (org-file-prop (cdr pair) "ID") nid) 'file)
                                            (find-unique-heading-by-id (car pair) (cdr pair) nid)))))
                                   (initial-target (resolve-target)))
                              (if (not initial-target)
                                  (message! s (if file-node?
                                                  "Capture target file node is stale or missing"
                                                  "Capture target heading is missing or ambiguous"))
                                  (let* ((stars (if file-node? "*" (make-string (+ (org-heading-level initial-target) 1) #\*)))
                                         (body (string-append stars " " (string-trim title) "\n"))
                                         (commit!
                                          (lambda (s final-body)
                                            (let ((t (resolve-target)))
                                              (if (not t)
                                                  (begin
                                                    (message! s (if file-node?
                                                                    "Capture target file node is stale or missing"
                                                                    "Capture target heading is missing or ambiguous"))
                                                    #f)
                                                  (begin
                                                    (if file-node?
                                                        (capture-into-file! s target-path (lambda () "") final-body)
                                                        (capture-into-file! s target-path (lambda () "") final-body #:heading t))
                                                    (message! s (string-append "Captured into " (org-mem-node-title nd)))
                                                    #t))))))
                                    (if use-draft?
                                        (open-capture-draft! s (string-append "Node: " (org-mem-node-title nd)) body commit!)
                                        (commit! s body))))))))))))))
           (else (message! s (string-append "Unknown capture template: " choice)))))))))

;; ----- Major mode definition -----

(define-mode org-mode
  "Outline-based notes management and organizer.
\\[org-cycle] folds or unfolds headings and drawers, \\[org-shifttab]
cycles global visibility, \\[org-todo] changes the TODO state,
\\[org-ctrl-c-ctrl-c] toggles checkboxes, \\[org-meta-return] inserts a
heading, and \\[org-open-at-point] follows links."
  #:parent 'text-mode
  #:files '(".org")
  #:layer org-highlight-layer
  #:projections org-conceal-projections
  #:folds org-view-folds
  #:target-at org-target-at
  #:keys '(("TAB" org-cycle)
           ("S-TAB" org-shifttab)
           ("<backtab>" org-shifttab)
           ("C-c C-r" org-reveal)
           ("C-c C-n" org-next-visible-heading)
           ("C-c C-p" org-previous-visible-heading)
           ("C-c C-f" org-forward-heading-same-level)
           ("C-c C-b" org-backward-heading-same-level)
           ("C-c C-u" org-up-heading)
           ("C-c C-t" org-todo)
           ("C-c ," org-priority)
           ("C-c C-s" org-schedule)
           ("C-c C-d" org-deadline)
           ("C-c C-q" org-set-tags)
           ("C-c C-x" "org-extra")
           ("C-c C-x p" org-set-property)
           ("C-c C-x e" org-set-effort)
           ("C-c C-x i" org-id-get-create)
           ("C-c C-x C-a" org-archive-subtree)
           ("C-c C-z" org-add-note)
           ("C-c C-w" org-refile)
           ("C-c C-e" org-export)
           ("C-c '" org-edit-special)
           ("C-c C-v" "org-babel")
           ("C-c C-v e" org-babel-execute-src-block)
           ("C-c C-v b" org-babel-execute-buffer)
           ("C-c C-v t" org-babel-tangle)
           ("C-c C-v k" org-babel-remove-result)
           ("C-c C-c" org-ctrl-c-ctrl-c)
           ("C-c C-o" org-open-at-point)
           ("C-c j" org-open-meeting-link)
           ("C-c h" org-habit-log)
           ("C-c a" org-agenda-open)
           ("C-c n a" org-agenda)
           ("C-c n t" org-agenda-list-todos)
           ("C-c n m" org-agenda-tags)
           ("C-c n v" org-agenda-text-search)
           ("C-c c" org-capture)
           ("C-c ?" org-explain-in-agenda)
           ("C-c n" "org-node")
           ("C-c n f" org-node-find)
           ("C-c n i" org-node-insert-link)
           ("C-c n b" org-node-backlinks)
           ("C-c n r" org-node-visit-random)
           ("C-c n g" org-node-grep)
           ("C-c n s" org-search)
           ("M-RET" org-meta-return)
           ("M-S-RET" org-insert-todo-heading)
           ("C-RET" org-insert-heading-respect-content)
           ("S-<left>" org-shift-left)
           ("S-<right>" org-shift-right)
           ("S-<up>" org-shift-up)
           ("S-<down>" org-shift-down)
           ("C-S-<right>" org-shift-control-right)
           ("C-S-<left>" org-shift-control-left)
           ("M-<left>" org-do-promote)
           ("M-<right>" org-do-demote)
           ("M-S-<left>" org-promote-subtree)
           ("M-S-<right>" org-demote-subtree)
           ("M-<up>" org-move-subtree-up)
           ("M-<down>" org-move-subtree-down))
  #:normal '(("TAB" org-cycle)
             ("S-TAB" org-shifttab)
             ("<backtab>" org-shifttab)
             ("z a" org-cycle)
             ("z R" org-reveal)
             ("g j" org-forward-heading-same-level)
             ("g k" org-backward-heading-same-level)
             ("g h" org-up-heading)
             ("SPC m" "org")
             ("SPC m t" org-todo)
             ("SPC m p" org-priority)
             ("SPC m s" org-schedule)
             ("SPC m d" org-deadline)
             ("SPC m q" org-set-tags)
             ("SPC m o" org-open-at-point)
             ("SPC m j" org-open-meeting-link)
             ("SPC m h" org-habit-log)
             ("SPC m a" org-agenda)
             ("SPC m c" org-capture)
             ("SPC m ?" org-explain-in-agenda)
             ("SPC m x" org-ctrl-c-ctrl-c)
             ("SPC m b" "babel")
             ("SPC m b e" org-babel-execute-src-block)
             ("SPC m b b" org-babel-execute-buffer)
             ("SPC m b t" org-babel-tangle)
             ("SPC m b k" org-babel-remove-result)
             ("SPC m '" org-edit-special)
             ("SPC m r" org-refile)
             ("SPC m A" org-archive-subtree)
             ("SPC m e" org-export)
             ("SPC N" "org-node")
             ("SPC N f" org-node-find)
             ("SPC N i" org-node-insert-link)
             ("SPC N b" org-node-backlinks)
             ("SPC N r" org-node-visit-random)
             ("SPC N g" org-node-grep)
             ("SPC X" org-capture)
             ("M-RET" org-meta-return)
             ("C-RET" org-insert-heading-respect-content)
             ("M-<left>" org-do-promote)
             ("M-<right>" org-do-demote)
             ("M-S-<left>" org-promote-subtree)
             ("M-S-<right>" org-demote-subtree)
             ("M-<up>" org-move-subtree-up)
             ("M-<down>" org-move-subtree-down)))
