;;; Status rows. A section is a heading row with a `vc-section` target,
;;; (section ID), and the rows after it to the next heading at its level.

(define (hint-rows text key)
  (if (option #f 'vc-show-hints) (list (row (list (list text 'vc.hint)) #:key key)) '()))

(define (section-heading id title n closed #:face [face 'vc.section])
  (row (list (list (string-append (if (memq id closed) "▸ " "▾ ") title) face)
             (if n (list (string-append " (" (number->string n) ")") 'shadow) ""))
       #:key (list 'section id) #:target (target 'vc-section id)))

;; A section: its heading and, unless folded, its rows.
(define (section id title items closed make-rows #:count [n #f] #:face [face 'vc.section])
  (if (null? items) '()
      (cons (section-heading id title (or n (length items)) closed #:face face)
            (if (memq id closed) '() (make-rows items)))))

(define (pad text width)
  (if (>= (string-length text) width) (string-append text " ")
      (string-append text (make-string (- width (string-length text)) #\space))))

(define (status-word code)
  (case code ((#\M) #f) ((#\A) "new file") ((#\D) "deleted") ((#\R) "renamed")
        ((#\C) "copied") ((#\T) "typechange") ((#\?) "untracked") (else "changed")))

(define (conflict-word xy)
  (cond ((assoc xy '(("UU" . "both modified") ("AA" . "both added") ("DD" . "both deleted")
                     ("AU" . "added by us") ("UA" . "added by them") ("DU" . "deleted by us")
                     ("UD" . "deleted by them"))) => cdr)
        (else "unmerged")))

(define (patch-marker st f)
  (list (if (hash-table-exists? (inline-patches st) (file-key f)) "▾ " "▸ ") 'vc.section))

(define (git-file-rows repo entries side st)
  (map (lambda (e)
         (let* ((f (git-file repo e side)) (xy (car e)) (path (cadr e)) (old (list-ref (target-value f) 4))
                (word (case side
                        ((index) (status-word (string-ref xy 0)))
                        ((worktree) (status-word (string-ref xy 1)))
                        ((conflict) (conflict-word xy))
                        (else #f))))
           (row (append (list "  ")
                        (if (eq? side 'conflict) '() (list (patch-marker st f)))
                        (if word (list (list (string-append word "  ") 'vc.file-status)) '())
                        (list (if old (string-append (label old) " → " (label path)) (label path))))
                #:key (list side path) #:target f)))
       entries))

;; Refs as %D writes them with --decorate=full: each in its face.
(define (ref-runs refs)
  (if (or (not refs) (string=? refs "")) '()
      (append
       (append-map
        (lambda (ref)
          (let* ((ref (string-trim ref))
                 (head? (string-prefix? "HEAD -> " ref))
                 (name (if head? (substring ref 8 (string-length ref)) ref)))
            (cond ((string=? name "HEAD") (list (list "HEAD" 'vc.branch) " "))
                  ((string-prefix? "tag: refs/tags/" name) (list (list (substring name 15 (string-length name)) 'vc.tag) " "))
                  ((string-prefix? "tag: " name) (list (list (substring name 5 (string-length name)) 'vc.tag) " "))
                  ((string-prefix? "refs/heads/" name)
                   (list (list (substring name 11 (string-length name)) 'vc.branch) " "))
                  ((string-prefix? "refs/remotes/" name)
                   (if (string-suffix? "/HEAD" name) '()
                       (list (list (substring name 13 (string-length name)) 'vc.remote) " ")))
                  ((string-prefix? "refs/stash" name) '())
                  (else (list (list (label name) 'vc.branch) " ")))))
        (string-split refs ","))
       '())))

;; A commit, as `git-commits` gives it: (sha short refs subject author when).
(define (commit-row repo c key #:graph [graph "  "] #:author [author #f])
  (row (append (list (list graph 'vc.graph) (list (cadr c) 'vc.hash) " ")
               (ref-runs (caddr c))
               (list (label (cadddr c)))
               (if (and author (> (length c) 5))
                   (list (list (string-append "  " (label (list-ref c 4)) ", " (list-ref c 5)) 'vc.author))
                   '()))
       #:key key #:target (target 'vc-git-commit (list repo (car c)))))

(define (git-branch-parts header)
  ;; "main...origin/main [ahead 1, behind 2]", "No commits yet on main",
  ;; "HEAD (no branch)".
  (let* ((bracket (string-contains header " ["))
         (names (if bracket (substring header 0 bracket) header))
         (counts (and bracket (substring header (+ bracket 1) (string-length header))))
         (dots (string-contains names "...")))
    (list (cond (dots (substring names 0 dots))
                ((string-prefix? "No commits yet on " names) (substring names 18 (string-length names)))
                ((string-prefix? "HEAD (no branch)" names) #f)
                (else names))
          counts)))

(define (git-operation-rows repo operation summary closed)
  (if (null? operation) '()
      (let* ((kind (car operation))
             (conflicts? (any (lambda (entry) (conflicted? (car entry))) (cdr summary)))
             (abbrev (lambda (s) (if (string=? s "") "unknown" (substring s 0 (min 8 (string-length s))))))
             (step-row (lambda (line face key)
                         (let ((words (string-split line " ")))
                           (row (list "  " (list (pad (car words) 7) face)
                                      (if (pair? (cdr words)) (list (abbrev (cadr words)) 'vc.hash) "")
                                      (if (> (length words) 2) (string-append " " (label (string-join (cddr words) " "))) ""))
                                #:key key
                                #:target (and (> (length words) 1) (target 'vc-git-commit (list repo (cadr words)))))))))
        (append
         (case kind
           ((rebase)
            (let ((done (list-ref operation 3)) (todo (list-ref operation 4)))
              (cons (section-heading 'sequence
                                     (string-append "Rebasing " (label (cadr operation)) " onto " (abbrev (caddr operation))
                                                    (if (pair? done)
                                                        (string-append " (" (number->string (length done)) "/"
                                                                       (number->string (+ (length done) (length todo))) ")")
                                                        ""))
                                     #f closed #:face 'warning)
                    (if (memq 'sequence closed) '()
                        (append (map (lambda (line i) (step-row line 'shadow (list 'todo i))) (reverse todo) (iota (length todo)))
                                (map (lambda (line i) (step-row line (if (= i 0) 'warning 'success) (list 'done i)))
                                     (reverse done) (iota (length done)))
                                (list (row (list "  " (list (pad "onto" 7) 'shadow) (list (abbrev (caddr operation)) 'vc.hash))
                                           #:key 'onto #:target (target 'vc-git-commit (list repo (caddr operation))))))))))
           ((merge) (list (row (list (list "Merging " 'warning) (list (string-join (map abbrev (cdr operation)) ", ") 'vc.hash))
                               #:key 'operation)))
           ((cherry-pick) (list (row (list (list "Cherry-picking " 'warning) (list (abbrev (cadr operation)) 'vc.hash))
                                     #:key 'operation #:target (target 'vc-git-commit (list repo (cadr operation))))))
           ((revert) (list (row (list (list "Reverting " 'warning) (list (abbrev (cadr operation)) 'vc.hash))
                                #:key 'operation #:target (target 'vc-git-commit (list repo (cadr operation))))))
           (else '()))
         (hint-rows (let ((verb (case kind ((rebase) "r") ((merge) "m") ((cherry-pick) "A") (else "V"))))
                      (if conflicts?
                          (string-append "e resolve conflict at point · s stage resolution · " verb " a abort")
                          (string-append (if (eq? kind 'merge) "c c commit the merge" (string-append verb " r continue"))
                                         " · " verb " a abort"
                                         (if (eq? kind 'rebase) " · r s skip" ""))))
                    'operation-next)))))

(define (git-status-rows repo st closed)
  (let* ((summary (hash-table-ref/default st 'summary #f))
         (get (lambda (k) (hash-table-ref/default st k #f)))
         (parts (and summary (git-branch-parts (car summary))))
         (branch (and parts (car parts)))
         (counts (and parts (cadr parts)))
         (head (get 'head-commit))
         (upstream (get 'upstream))
         (operation (or (get 'operation) '()))
         (entries (if summary (cdr summary) '()))
         (side-entries (lambda (side) (filter (lambda (e) (memq side (file-sides (car e)))) entries)))
         (unpushed (or (get 'unpushed) '()))
         (commits (lambda (id items) (map (lambda (c) (commit-row repo c (list id (car c)))) items))))
    (if (not summary)
        (list (row (list (list "Reading repository…" 'shadow)) #:key 'waiting))
        (append
         (list (row (append (list (pad "Head:" 10))
                            (if branch (list (list (label branch) 'vc.branch)) (list (list "(detached)" 'warning)))
                            (if head
                                (let ((p (string-split head "\t")))
                                  (list "  " (list (car p) 'vc.hash) " " (label (string-join (cdr p) "\t"))))
                                (list (list "  (no commits yet)" 'shadow))))
                    #:key 'head-commit
                    #:target (and head (target 'vc-git-commit (list repo (car (string-split head "\t")))))))
         (if upstream
             (list (row (append (list (pad "Merge:" 10) (list (label upstream) 'vc.remote))
                                (let ((u (get 'upstream-head)))
                                  (if u (let ((p (string-split u "\t")))
                                          (list "  " (list (car p) 'vc.hash) " " (label (string-join (cdr p) "\t"))))
                                      '()))
                                (if counts (list (list (string-append "  " counts) 'warning)) '()))
                        #:key 'upstream
                        #:target (let ((u (get 'upstream-head)))
                                   (and u (target 'vc-git-commit (list repo (car (string-split u "\t"))))))))
             '())
         (let ((push (get 'push)))
           (if (and push (not (equal? push upstream)))
               (list (row (list (pad "Push:" 10) (list (label push) 'vc.remote)) #:key 'push)) '()))
         (let ((tag (get 'tag)))
           (if tag (list (row (list (pad "Tag:" 10) (list (label tag) 'vc.tag)) #:key 'tag)) '()))
         (hint-rows "? all commands · TAB expand/fold · s/u stage/unstage · c commit" 'hints)
         (git-operation-rows repo operation summary closed)
         (if (and (null? entries) (null? operation)) (list (row "No changes" #:key 'none)) '())
         (section 'conflict "Conflicts" (side-entries 'conflict) closed (lambda (es) (git-file-rows repo es 'conflict st)))
         (section 'untracked "Untracked files" (side-entries 'untracked) closed (lambda (es) (git-file-rows repo es 'untracked st)))
         (section 'worktree "Unstaged changes" (side-entries 'worktree) closed (lambda (es) (git-file-rows repo es 'worktree st)))
         (section 'index "Staged changes" (side-entries 'index) closed (lambda (es) (git-file-rows repo es 'index st)))
         (section 'stashes "Stashes" (or (get 'stashes) '()) closed
                  (lambda (items)
                    (map (lambda (item)
                           (let ((name (car item)) (oid (cadr item)))
                             (row (list "  " (list name 'vc.hash) " " (label (caddr item)))
                                  #:key (list 'stash oid name) #:target (target 'vc-stash (list repo name oid)))))
                         items)))
         (if upstream
             (section 'unpulled (string-append "Unpulled from " upstream) (or (get 'unpulled) '()) closed
                      (lambda (items) (commits 'unpulled items)))
             '())
         (if upstream
             (section 'unpushed (string-append "Unmerged into " upstream) unpushed closed
                      (lambda (items) (commits 'unpushed items)))
             '())
         (if (null? unpushed)
             (section 'recent "Recent commits" (or (get 'recent) '()) closed (lambda (items) (commits 'recent items)))
             '())))))

;; The marker of a jj change: its graph node, then its IDs and names.
(define (jj-change-runs fields #:marked [marked #f] #:fold [fold #f] #:picked [picked '()])
  (let* ((prefix (car fields)) (commit (jj-entry-commit fields)) (change (jj-entry-change fields))
         (conflict (string=? (list-ref fields 3) "!")) (empty (string=? (list-ref fields 4) "empty"))
         (wc (string=? (list-ref fields 5) "@")) (immutable (string=? (list-ref fields 6) "immutable"))
         (words (lambda (s) (filter (lambda (w) (not (string=? w ""))) (string-split s " "))))
         (description (jj-entry-description fields)))
    (append (list (list prefix (if wc 'vc.working-copy 'vc.graph)))
            (if fold (list (list (if (eq? fold 'open) "▾ " "▸ ") 'vc.section)) '())
             (if marked (list (list "*" 'vc.marked) " ") '())
             picked
            (list (list change 'vc.change-id) " " (list (substring commit 0 8) 'vc.commit-id) " ")
            (append-map (lambda (b) (list (list (label b) 'vc.branch) " ")) (words (list-ref fields 7)))
            ;; A colocated repository's @git bookmarks only echo the local ones.
            (append-map (lambda (b) (list (list (label b) 'vc.remote) " "))
                        (filter (lambda (b) (not (string-suffix? "@git" b))) (words (list-ref fields 8))))
            (append-map (lambda (b) (list (list (label b) 'vc.tag) " ")) (words (list-ref fields 9)))
            (if conflict (list (list "conflict" 'error) " ") '())
            (if empty (list (list "(empty)" 'shadow) " ") '())
            (list (if (string=? description "")
                      (list "(no description)" (if immutable 'shadow 'warning))
                      (label description)))
            (if (string=? (list-ref fields 10) "") '()
                (list (list (string-append "  " (label (list-ref fields 10)) ", " (list-ref fields 11)) 'vc.author))))))

(define (jj-file-status-word status)
  (cond ((string=? status "M") #f) ((string=? status "A") "added") ((string=? status "D") "deleted")
        ((string=? status "R") "renamed") ((string=? status "C") "copied") (else status)))

;; Rows for the changed files of the recorded change COMMIT.
(define (jj-file-rows repo commit files indent st #:change [change #f])
  (map (lambda (entry)
         (let* ((path (dict-ref entry "path")) (source (dict-ref entry "source"))
                (status (dict-ref entry "status"))
                (paired? (member status '("R" "C")))
                (paths (if (and paired? (not (string=? path source))) (list source path) (list path)))
                (word (jj-file-status-word status))
                (f (target 'vc-jj-file (list repo commit path (map exact-jj-file paths) (not paired?) change))))
           (row (list indent (patch-marker st f)
                      (if word (list (string-append word "  ") 'vc.file-status) "")
                      (if paired? (string-append (label source) " → ") "") (label path)
                      (if paired? (list "  (inspect only)" 'shadow) ""))
                #:key (list 'jj-file (or change commit) path)
                #:target f)))
       files))

(define (jj-status-rows repo st closed)
  (let* ((graph (hash-table-ref/default st 'summary #f))
         (info (or (hash-table-ref/default st 'wc-info #f) '()))
         (wc (find (lambda (f) (string=? (list-ref f 5) "@")) info))
         (parents (filter (lambda (f) (not (string=? (list-ref f 5) "@"))) info))
         (files (or (hash-table-ref/default st 'wc-files #f) '()))
         (conflicts (or (hash-table-ref/default st 'wc-conflicts #f) '()))
         (marks (or (hash-table-ref/default st 'marks #f) '()))
         (expanded (jj-expansions st))
         (lost (hash-table-ref/default st 'marks-lost 0))
         (revset (or (hash-table-ref/default st 'shown-revset #f) ""))
         (limit (hash-table-ref/default st 'limit %jj-limit))
         (seen (make-hash-table)))
    (if (not graph)
        (list (row (list (list "Reading repository…" 'shadow)) #:key 'waiting))
        (append
         (if wc
             (list (row (cons (pad "Working copy" 14) (cdr (jj-change-runs (cons "" (cdr wc)))))
                        #:key 'working-copy #:target (target 'vc-change (list repo (jj-entry-commit wc) (jj-entry-change wc)))))
             '())
         (map (lambda (p i)
                (row (cons (pad "Parent" 14) (cdr (jj-change-runs (cons "" (cdr p)))))
                     #:key (list 'parent i) #:target (target 'vc-change (list repo (jj-entry-commit p) (jj-entry-change p)))))
              parents (iota (length parents)))
         (list (row (list (pad "Revset" 14) (list (label revset) 'keyword)) #:key 'revset))
         (if (> lost 0)
             (list (row (list (list (string-append (number->string lost) (if (= lost 1) " mark" " marks")
                                                   " dropped: the change left the log or diverged · m marks again") 'warning)) #:key 'marks-lost))
             '())
         (hint-rows "? all commands · TAB expand/fold · d describe · s squash · u undo"
                    'hints)
         (if wc
             (append
              (if (null? files)
                  (list (row (list (list "Working copy clean · g records edits since the last snapshot" 'shadow)) #:key 'clean))
                  (section 'wc-files "Working copy changes" files closed
                           (lambda (fs) (jj-file-rows repo (jj-entry-commit wc) fs "  " st #:change (jj-entry-change wc)))))
              (section 'wc-conflicts "Conflicts" conflicts closed
                       (lambda (paths)
                         (map (lambda (path)
                                (row (list "  " (list (pad "conflict" 10) 'error) (label path))
                                     #:key (list 'conflict path)
                                     #:target (target 'vc-jj-conflict (list repo (jj-entry-commit wc) path))))
                              paths))))
             '())
         (cons (section-heading 'log (string-append "Log · " (label revset)) (count jj-entry? graph) closed)
               (if (memq 'log closed) '()
                   (append
                    (if (null? graph) (list (row "No changes match this revset" #:key 'empty)) '())
                    (append-map
                     (lambda (fields i)
                       (if (not (jj-entry? fields))
                           (list (row (list (list (car fields) 'vc.graph)) #:key (list 'connector i)))
                           (let* ((commit (jj-entry-commit fields))
                                  (entry (hash-table-ref/default expanded (jj-entry-change fields) #f))
                                  ;; Files of another commit of the change: being read again.
                                  (open (and entry (if (and (string=? (car entry) commit) (not (eq? (cdr entry) 'loading)))
                                                       (cdr entry) 'loading)))
                                  ;; Keyed by change, so point stays on a change a
                                  ;; snapshot or rewrite gives a new commit; a
                                  ;; divergent change's other commits by commit.
                                  (change (jj-entry-change fields))
                                  (key (if (hash-table-ref/default seen change #f) (list 'jj change commit) (list 'jj change))))
                             (hash-table-set! seen change #t)
                             (cons (row (jj-change-runs fields #:marked (assoc commit marks) #:fold (if open 'open 'closed)
                                                        #:picked (pick-runs (hash-table-ref/default st 'picks #f) commit))
                                        #:key key
                                        #:target (target 'vc-change (list repo commit change)))
                                   (cond ((not open) '())
                                         ((eq? open 'loading) (list (row (list (list "      Reading files…" 'shadow)) #:key (list 'loading commit))))
                                         ((null? open) (list (row (list (list "      No changed files" 'shadow)) #:key (list 'nofiles commit))))
                                         (else (jj-file-rows repo commit open "      " st #:change change)))))))
                     graph (iota (length graph)))
                    (if (>= (count jj-entry? graph) limit)
                        (hint-rows (string-append "Up to " (number->string limit) " changes shown · + more · / revset") 'limit)
                        '()))))))))

(define (jj-expansions st)
  (or (hash-table-ref/default st 'expanded #f)
      (let ((table (make-hash-table))) (hash-table-set! st 'expanded table) table)))

(define (status-rows repo st)
  (let ((closed (hash-table-ref/default st 'closed '())) (failure (hash-table-ref/default st 'failure #f)))
    (append (list (row (list (list (if (eq? (car repo) 'git) "Git status" "Jujutsu workspace") 'heading)) #:key 'head)
                  (row (list (list (cadr repo) 'shadow)) #:key 'directory))
            (if failure (list (row (list (list (string-append "Stale: " (label failure)) 'warning)) #:key 'stale)) '())
            (if (eq? (car repo) 'git) (git-status-rows repo st closed) (jj-status-rows repo st closed)))))

;; The key an inline patch is kept under: a Git file's side and path, a
;; jj file's commit and path.
(define (file-key t)
  (let ((v (target-value t)))
    (if (eq? (target-kind t) 'vc-jj-file)
        (list 'jj (if (and (> (length v) 5) (list-ref v 5)) (list-ref v 5) (cadr v)) (caddr v))
        (list (cadddr v) (cadr v)))))

(define (inline-patches st)
  (or (hash-table-ref/default st 'inline #f)
      (let ((table (make-hash-table))) (hash-table-set! st 'inline table) table)))

(define (with-inline-patches rows cached)
  (append-map (lambda (r)
                (let* ((t (row-target r))
                       (key (and t (memq (target-kind t) '(vc-file vc-jj-file)) (file-key t)))
                       (text (and key (hash-table-ref/default cached key #f)))
                       (patch (and (string? text) (split-index-patch text))))
                  (cons r (cond ((and (pair? text) (eq? (car text) 'loading))
                                 (list (row (list (list "Reading patch…" 'shadow)) #:key (list key 'loading))))
                                (patch (append (hint-rows (hunk-hint t) (list key 'hunk-hint))
                                               (hunk-rows t text patch key "")))
                                ;; Only the hunks: the row says which file.
                                ((string? text)
                                 (let* ((lines (string-split (chomp text) "\n"))
                                        (hunks (let loop ((ls lines)) (cond ((null? ls) lines) ((string-prefix? "@@" (car ls)) ls) (else (loop (cdr ls)))))))
                                   (patch-display hunks #:key key #:path (patch-path t))))
                                (else '()))))) rows))

(define (hunk-hint t)
  (if (eq? (target-kind t) 'vc-jj-file)
      "n/p hunk · s squash · S split · R restore · C-SPC selects lines · RET visit"
      (case (cadddr (target-value t))
        ((index) "n/p hunk · u unstage · k discard · C-SPC selects lines · RET visit")
        (else "n/p hunk · s stage · k discard · C-SPC selects lines · RET visit"))))

(define (render-status! b)
  (let* ((st (buffer-state b)) (recovery (vc-recovery-state (hash-table-ref st 'repo))))
    (hash-table-set! st 'rows
      (present! (buffer-document b)
        (with-inline-patches
         (append (cond ((hash-table-ref/default recovery 'unresolved #f)
                        (list (row (list (list (if (hash-table-ref/default recovery 'write-running #f)
                                                 "Remote write awaiting reply"
                                                 "Remote write outcome unknown · C-x v ! inspect") 'warning)) #:key 'unresolved)))
                       ((hash-table-ref/default recovery 'last-unresolved #f)
                        (list (row (list (list "Previous remote write unresolved, acknowledged · C-x v ! evidence" 'shadow)) #:key 'unresolved)))
                       (else '()))
                 (status-rows (hash-table-ref st 'repo) st))
         (inline-patches st))))))

(define (show-changes! b workspace)
  (let ((st (buffer-state b)))
    (for-each (lambda (kv) (hash-table-set! st (car kv) (cdr kv))) workspace)
    (hash-table-set! st 'failure #f)
    (when (eq? (car (hash-table-ref st 'repo)) 'jj) (follow-items! st))
    (render-status! b)))

;; Marks and picks name commits; a rewrite gave them new IDs. One is
;; followed to the only commit its change has now, never to one side of a
;; divergence. A command must not act on what is not seen: a mark that
;; cannot be followed goes, and the view says so; a pick stays, as lost,
;; and holds its menu's command back.
(define (follow-items! st)
  (let* ((graph (filter jj-entry? (or (hash-table-ref/default st 'summary #f) '())))
         (follow (lambda (item)
                   (let ((f (or (find (lambda (f) (string=? (jj-entry-commit f) (car item))) graph)
                                (find (lambda (f) (and (equal? (jj-entry-change-id f) (cadr item)) (not (jj-entry-divergent? f)))) graph))))
                     (and f (entry-item f)))))
         (marks (or (hash-table-ref/default st 'marks #f) '())) (kept (filter-map follow marks))
         (picks (hash-table-ref/default st 'picks #f)))
    (hash-table-set! st 'marks kept)
    (hash-table-set! st 'marks-lost (+ (hash-table-ref/default st 'marks-lost 0) (- (length marks) (length kept))))
    (when picks
      (for-each (lambda (flag)
                  (hash-table-set! picks flag
                                   (map (lambda (item) (cond ((string? item) item) ((follow item) => values) (else (append (take item 3) '(lost)))))
                                        (hash-table-ref picks flag))))
                (hash-table-keys picks)))))

;; NEW-REVSET is a revset to show from now on, or `default`: jj log's, as
;; it is configured at each refresh.
(define (refresh! b #:snapshot [snapshot #f] #:revset [new-revset #f])
  (let* ((st (buffer-state b)) (repo (hash-table-ref st 'repo))
         (revset (if (eq? new-revset 'default) #f (or new-revset (hash-table-ref/default st 'revset #f))))
         (limit (hash-table-ref/default st 'limit %jj-limit))
         ;; Open patches and changes are read again with the rest, so they
         ;; stay open; a jj change rewritten since is followed to its new
         ;; commit by its change ID.
         (open (filter (lambda (kv) (target? (cdr kv))) (hash-table->alist (inline-targets st))))
         (expanded (hash-table->alist (jj-expansions st))))
    (request! (hash-table-ref st 'slot)
              (lambda ()
                (when snapshot (run-write! repo '("status") "Snapshot Jujutsu working copy"))
                (if (eq? (car repo) 'git)
                    (let* ((patches (map (lambda (kv) (cons (car kv) (spawn (lambda () (optional (lambda () (target-diff (cdr kv))))))))
                                         open))
                           (found (git-workspace repo)))
                      (list found (map (lambda (p) (list (car p) #f (task-join (cdr p)))) patches) '()))
                    (let* ((found (jj-workspace repo revset #:limit limit))
                           (commits (make-hash-table)))
                      (for-each (lambda (f) (when (jj-entry? f) (hash-table-set! commits (jj-entry-change f) (jj-entry-commit f))))
                                (append (cdr (assq 'summary found)) (cdr (assq 'wc-info found))))
                      (let* ((now (lambda (change) (and change (hash-table-ref/default commits change #f))))
                             (patches
                              (map (lambda (kv)
                                     (let* ((t (cdr kv)) (v (target-value t))
                                            (change (and (eq? (target-kind t) 'vc-jj-file) (> (length v) 5) (list-ref v 5)))
                                            (commit (now change))
                                            (t (if (and commit (not (string=? commit (cadr v))))
                                                   (target 'vc-jj-file (append (list (car v) commit) (cddr v)))
                                                   t)))
                                       (cons (car kv) (cons t (spawn (lambda () (optional (lambda () (target-diff t)))))))))
                                   open))
                             (files
                              (filter-map (lambda (kv)
                                            (let ((commit (now (car kv))))
                                              (and commit
                                                   (cons (car kv) (cons commit (spawn (lambda () (optional (lambda () (jj-file-entries repo commit))))))))))
                                          expanded)))
                        (list found
                              (map (lambda (p) (list (car p) (cadr p) (task-join (cddr p)))) patches)
                              (map (lambda (f) (list (car f) (cadr f) (task-join (cddr f)))) files))))))
              (lambda (result)
                (when new-revset (hash-table-set! st 'revset revset))
                (let ((table (inline-patches st)) (targets (inline-targets st)))
                  (for-each (lambda (p)
                              (if (string? (caddr p))
                                  (begin (hash-table-set! table (car p) (caddr p))
                                         (when (cadr p) (hash-table-set! targets (car p) (cadr p))))
                                  (begin (hash-table-delete! table (car p)) (hash-table-delete! targets (car p)))))
                            (cadr result)))
                (let ((table (jj-expansions st)))
                  (for-each (lambda (kv) (hash-table-delete! table (car kv))) expanded)
                  (for-each (lambda (f) (when (list? (caddr f)) (hash-table-set! table (car f) (cons (cadr f) (caddr f)))))
                            (caddr result)))
                (show-changes! b (car result)))
              #:fail (lambda (e)
                       (hash-table-set! st 'failure (error-text e))
                       (render-status! b)))))

(define (inline-targets st)
  (or (hash-table-ref/default st 'inline-targets #f)
      (let ((table (make-hash-table))) (hash-table-set! st 'inline-targets table) table)))

(define (refresh-repository! repo)
  (for-each refresh! (filter (lambda (b) (equal? (hash-table-ref (buffer-state b) 'repo) repo)) (status-buffers)))
  ;; Logs and lists of refs read again too, where they are.
  (for-each (lambda (b)
              (let ((st (buffer-state b)))
                (when (and (hash-table? st) (not (status-buffer? b)) (equal? (hash-table-ref/default st 'repo #f) repo))
                  (let ((again (hash-table-ref/default st 'refresh #f)))
                    (when (procedure? again) (again))))))
            (buffer-list)))

(define %open-slot (make-request-slot))

(define-command (vc-status s n)
  "Show the state of the repository of this buffer's file.
It is Magit's or Majutsu's status. Its rows come in the background:
the editor never
waits for the tool."
  (let ((dir (default-directory s)))
    (message! s "Looking for the repository…")
    (request! %open-slot
              (lambda () (let* ((repo (repository dir)) (b (buffer-named (string-append "*vc " (cadr repo) "*")))
                               (revset (and b (hash-table-ref/default (buffer-state b) 'revset #f))))
                          (cons repo (workspace repo #:revset revset))))
              (lambda (found)
                (let ((b (status-buffer (car found))))
                  (show-buffer! s b)
                  (show-changes! b (cdr found))
                  (message! s #f)))
              #:fail (lambda (e) (message! s (error-text e))))))

;; REPO's status buffer, made the first time.
(define (status-buffer repo)
  (let ((name (string-append "*vc " (cadr repo) "*")))
    (or (buffer-named name)
        (let ((st (make-hash-table)) (p (make-presentation)))
          (hash-table-set! st 'repo repo)
          (hash-table-set! st 'slot (make-request-slot))
          (hash-table-set! st 'rows (present! p (status-rows repo st)))
          (make-generated-buffer! name p (if (eq? (car repo) 'jj) 'vc-jj-status-mode 'vc-git-status-mode) #:state st)))))

(define (current-status s)
  (let ((b (session-buffer s)))
    (unless (status-buffer? b) (error "Not a version control status buffer"))
    b))

(define-command (vc-status-refresh s n)
  "Read the repository again, keeping open sections and patches open.
In a Jujutsu workspace, record the working copy first, as jj does."
  (let* ((b (current-status s)) (st (buffer-state b)) (repo (hash-table-ref st 'repo)))
    (refresh! b #:snapshot (and (eq? (car repo) 'jj)
                                (not (hash-table-ref/default (vc-recovery-state repo) 'unresolved #f))))))

(define-command (vc-diff-at-point s n)
  "Show the patch of the file, hunk, change or commit at point beside.
The patch is in another pane."
  (let* ((t (target-at (doc s) (point s)))
         (subject (or (file-target t) (jj-file-target t)
                      (and t (memq (target-kind t) '(vc-change vc-git-commit vc-stash)) t))))
    (if subject (show-target-diff! s subject) (error "No diff at point"))))

(define-command (vc-snapshot-working-copy s n)
  "Record this Jujutsu working copy, then read the graph again."
  (let ((b (session-buffer s)))
    (if (and (status-buffer? b) (eq? (car (hash-table-ref (buffer-state b) 'repo)) 'jj))
        (if (request-pending? (hash-table-ref (buffer-state b) 'slot)) (message! s "Already reading the repository")
            (refresh! b #:snapshot #t))
        (message! s "Snapshot is only for a Jujutsu workspace"))))

(define (toggle-file-patch! s b f #:show [show 'toggle])
  (let* ((st (buffer-state b)) (table (inline-patches st)) (key (file-key f))
         (old (hash-table-ref/default table key #f)))
    (cond ((and old (not (eq? show #t)))
           (hash-table-delete! table key) (hash-table-delete! (inline-targets st) key) (render-status! b))
          ((or old (eq? show #f)) #f)
          (else
           (let ((pending (list 'loading)))
             (hash-table-set! table key pending)
             (hash-table-set! (inline-targets st) key f)
             (render-status! b)
             (request! (make-request-slot) (lambda () (target-diff f))
                       (lambda (text)
                         (when (and (eq? table (inline-patches (buffer-state b)))
                                    (eq? pending (hash-table-ref/default table key #f)))
                           (hash-table-set! table key text)
                           (render-status! b)))
                       #:fail (lambda (e)
                                (when (eq? pending (hash-table-ref/default table key #f))
                                  (hash-table-delete! table key)
                                  (hash-table-delete! (inline-targets st) key)
                                  (render-status! b)
                                  (message! s (error-text e))))))))))

;; A change's files open below it, kept by change ID: (commit . files).
(define (toggle-change-files! s b t #:show [show 'toggle])
  (let* ((st (buffer-state b)) (table (jj-expansions st)) (v (target-value t))
         (repo (car v)) (commit (cadr v)) (key (if (> (length v) 2) (caddr v) commit))
         (old (hash-table-ref/default table key #f)))
    (cond ((and old (not (eq? show #t))) (hash-table-delete! table key) (render-status! b))
          ((or old (eq? show #f)) #f)
          (else
           (let ((pending (cons commit 'loading)))
             (hash-table-set! table key pending)
             (render-status! b)
             (request! (make-request-slot) (lambda () (jj-file-entries repo commit))
                       (lambda (files)
                         (when (eq? pending (hash-table-ref/default table key #f))
                           (hash-table-set! table key (cons commit files))
                           (render-status! b)))
                       #:fail (lambda (e) (hash-table-delete! table key) (render-status! b) (message! s (error-text e)))))))))

(define (row-key-string key) (call-with-output-string (lambda (p) (write key p))))

(define-command (vc-toggle-section s n)
  "Fold or show the section at point.
That is a section's items, a file's patch, or a change's files."
  (let* ((b (session-buffer s)) (t (target-at (doc s) (point s))) (st (buffer-state b)))
    (cond ((and t (eq? (target-kind t) 'vc-section))
           (let* ((closed (hash-table-ref/default st 'closed '())) (side (target-value t)))
             (hash-table-set! st 'closed (if (memq side closed) (filter (lambda (entry) (not (eq? entry side))) closed)
                                            (cons side closed)))
             (render-status! b)
             (listing-goto! s b (row-key-string (list 'section side)))))
          ((and t (eq? (target-kind t) 'vc-change) (status-buffer? b))
           (toggle-change-files! s b t)
           (let ((r (row-at (doc s) (hash-table-ref st 'rows) (point s))))
             (when r (move! s (lambda (p) p)))))
          ((or (file-target t) (jj-file-target t))
           => (lambda (f)
                (if (and (eq? (target-kind f) 'vc-file) (eq? (cadddr (target-value f)) 'conflict))
                    (message! s "e resolves a conflicted file")
                    (begin (toggle-file-patch! s b f)
                           (listing-goto! s b (row-key-string (if (eq? (target-kind f) 'vc-jj-file)
                                                                  (list 'jj-file (cadr (file-key f)) (caddr (target-value f)))
                                                                  (list (cadddr (target-value f)) (cadr (target-value f))))))))))
          (else (message! s "Nothing to fold at point")))))

;; The line of the file a patch line at I of FRAGMENT's hunk stands for:
;; its new side's, the line after a deletion.
(define (hunk-line fragment i)
  (let* ((lines (string-split (chomp fragment) "\n"))
         (body (let loop ((ls lines)) (if (or (null? ls) (string-prefix? "@@" (car ls))) ls (loop (cdr ls)))))
         (header (if (pair? body) (string-split (car body) " ") '()))
         (start (if (> (length header) 2)
                    (let ((c (caddr header)))
                      (string->number (car (string-split (substring c 1 (string-length c)) ","))))
                    1)))
    (let loop ((ls (if (pair? body) (cdr body) '())) (j 1) (line (or start 1)))
      (cond ((or (null? ls) (>= j (max i 1))) line)
            ((string-prefix? "-" (car ls)) (loop (cdr ls) (+ j 1) line))
            (else (loop (cdr ls) (+ j 1) (+ line 1)))))))

(define-command (vc-visit-at-point s n)
  "Visit what is at point.
That is a file at the line of the hunk at point, a commit or change's
patch; on a section's heading, fold the section."
  (let ((t (target-at (doc s) (point s))))
    (cond ((not t) (message! s "No item at point"))
          ((eq? (target-kind t) 'vc-section) (vc-toggle-section s n))
          ((memq (target-kind t) '(vc-change vc-git-commit vc-stash))
           (show-target-diff! s t #:open (or (eq? (target-kind t) 'vc-change)
                                            (eq? (buffer-mode (session-buffer s)) 'vc-log-mode))))
          ((eq? (target-kind t) 'vc-jj-conflict)
           (let ((v (target-value t)) (origin (session-buffer s)))
             (request! (make-request-slot)
                       (lambda ()
                         (let ((found (find (lambda (f) (equal? (dict-ref f "path") (caddr v))) (jj-conflicted-files (car v) (cadr v)))))
                           (if found (dict-ref found "sides") 0)))
                       (lambda (sides) (jj-conflict-preview! s origin (car v) (cadr v) (caddr v) sides))
                       #:fail (lambda (e) (message! s (error-text e))))))
          ((eq? (target-kind t) 'vc-hunk)
           (let* ((v (target-value t)) (f (car v)) (fv (target-value f)))
             (if (and (eq? (target-kind f) 'vc-jj-file) (not (jj-working-copy-commit? s (cadr fv))))
                 (show-target-diff! s f)
                 (visit! s (file-path (if (eq? (target-kind f) 'vc-jj-file) (list (car fv) (caddr fv)) fv))
                         (hunk-line (caddr v) (cadddr v)) 1))))
          ((eq? (target-kind t) 'vc-jj-file)
           (let ((v (target-value t)))
             (if (jj-working-copy-commit? s (cadr v))
                 (show-document! s (file-document (file-path (list (car v) (caddr v)))))
                 (show-target-diff! s t))))
          ((file-target t) => (lambda (f) (show-document! s (file-document (file-path (target-value f))))))
          (else (message! s "Nothing to visit at point")))))

(define (jj-working-copy-commit? s commit)
  (let* ((b (session-buffer s)) (st (and (status-buffer? b) (buffer-state b)))
         (info (and st (hash-table-ref/default st 'wc-info #f)))
         (wc (and info (find (lambda (f) (string=? (list-ref f 5) "@")) info))))
    (and wc (string=? (jj-entry-commit wc) commit))))

;; The spans of the rows of buffer B for which KEEP? holds of the row.
(define (row-spans s keep?)
  (let* ((p (doc s)) (b (session-buffer s)) (rows (hash-table-ref (buffer-state b) 'rows)))
    (filter (lambda (span)
              (let ((r (row-at p rows (cadr span))))
                (and r (keep? r span))))
            (presentation-rows-between p 0 (document-length p)))))

(define (step-item! s direction)
  (if (derived-mode? (buffer-mode (session-buffer s)) 'vc-diff-mode)
      (step-diff-hunk! s direction)
      (step-status-item! s direction)))

(define (step-diff-hunk! s direction)
  (let* ((p (doc s)) (at (point s))
         (hunks (row-spans s (lambda (r span)
                               (let ((line (document-substring p (cadr span) (caddr span))))
                                 (or (string-prefix? "@@ " line) (string-prefix? "@@@ " line))))))
         (found (if (> direction 0)
                    (find (lambda (span) (> (cadr span) at)) hunks)
                    (find (lambda (span) (< (caddr span) at)) (reverse hunks)))))
    (if found (move! s (lambda (_) (cadr found)))
        (message! s (if (> direction 0) "No next hunk" "No previous hunk")))))

(define (step-status-item! s direction)
  (let* ((p (doc s)) (at (point s))
         (items (row-spans s (lambda (r span)
                               (and (row-target r)
                                    (or (not (eq? (target-kind (row-target r)) 'vc-hunk))
                                        (string-prefix? "@@ " (string-trim (document-substring p (cadr span) (caddr span)))))))))
         (found (if (> direction 0)
                    (find (lambda (span) (> (cadr span) at)) items)
                    (find (lambda (span) (< (caddr span) at)) (reverse items)))))
    (when found (move! s (lambda (_) (cadr found))))))

(define-command (vc-next-item s n)
  "Move to the next item: a file, hunk, commit or change."
  (step-item! s 1))

(define-command (vc-previous-item s n)
  "Move to the previous item: a file, hunk, commit or change."
  (step-item! s -1))

(define (section-spans s)
  (row-spans s (lambda (r span) (let ((t (row-target r))) (and t (eq? (target-kind t) 'vc-section))))))

(define-command (vc-next-section s n)
  "Move to the next section's heading."
  (let ((found (find (lambda (span) (> (cadr span) (point s))) (section-spans s))))
    (if found (move! s (lambda (_) (cadr found))) (message! s "No next section"))))

(define-command (vc-previous-section s n)
  "Move to the previous section's heading."
  (let ((found (find (lambda (span) (< (caddr span) (point s))) (reverse (section-spans s)))))
    (if found (move! s (lambda (_) (cadr found))) (message! s "No previous section"))))

(define-command (vc-parent-section s n)
  "Move to the heading of the section point is in."
  (let ((found (find (lambda (span) (<= (cadr span) (point s))) (reverse (section-spans s)))))
    (when found
      (if (= (cadr found) (point s))
          (vc-previous-section s n)
          (move! s (lambda (_) (cadr found)))))))

;; Magit's levels: 1 headings only, 2 their items, 3 and 4 with patches.
(define (show-level! s level)
  (let* ((b (current-status s)) (st (buffer-state b))
         (sections (filter-map (lambda (r) (let ((t (row-target r))) (and t (eq? (target-kind t) 'vc-section) (target-value t))))
                               (hash-table-values (hash-table-ref st 'rows)))))
    (hash-table-set! st 'closed (if (= level 1) sections '()))
    (render-status! b)
    (when (>= level 3)
      (let ((files (filter-map (lambda (r)
                                 (let ((t (row-target r)))
                                   (and t (or (and (eq? (target-kind t) 'vc-file) (memq (cadddr (target-value t)) '(index worktree untracked)) t)
                                              (and (eq? (target-kind t) 'vc-jj-file) t)))))
                               (hash-table-values (hash-table-ref st 'rows)))))
        (for-each (lambda (f) (toggle-file-patch! s b f #:show #t)) (take files (min 40 (length files))))))
    (when (= level 2)
      (for-each (lambda (k) (hash-table-delete! (inline-targets st) k) (hash-table-delete! (inline-patches st) k))
                (hash-table-keys (inline-patches st)))
      (hash-table-set! st 'expanded (make-hash-table))
      (render-status! b))
    (message! s (string-append "Level " (number->string level)))))

(define-command (vc-show-level-1 s n) "Show only the sections' headings." (show-level! s 1))
(define-command (vc-show-level-2 s n) "Show the sections' items, without patches." (show-level! s 2))
(define-command (vc-show-level-3 s n) "Show the sections' items and their patches." (show-level! s 3))
(define-command (vc-show-level-4 s n) "Show everything: items and their patches." (show-level! s 4))

(define %git-writes (make-hash-table))

(define (file-target t)
  (cond ((not t) #f) ((eq? (target-kind t) 'vc-file) t)
        ((and (eq? (target-kind t) 'vc-hunk) (eq? (target-kind (car (target-value t))) 'vc-file)) (car (target-value t)))
        (else #f)))

(define (jj-file-target t)
  (cond ((not t) #f) ((eq? (target-kind t) 'vc-jj-file) t)
        ((and (eq? (target-kind t) 'vc-hunk) (eq? (target-kind (car (target-value t))) 'vc-jj-file)) (car (target-value t)))
        (else #f)))

(define (git-index-action? t stage?)
  (let ((f (file-target t)))
    (and f (eq? (caar (target-value f)) 'git)
         (let ((side (cadddr (target-value f))))
           (if stage? (memq side '(worktree untracked)) (eq? side 'index))))))

(define (selected-patch-lines s b)
  (let ((active (filter (lambda (r) (not (= (car r) (cadr r)))) (ranges s))))
    (cond ((null? active) #f)
          ((not (= (length active) 1)) (error "Select a single line range within one hunk"))
          (else
           (let* ((range (car active)) (from (apply min range)) (to (apply max range)) (d (doc s))
                  (spans (filter (lambda (span) (and (< (cadr span) to) (> (caddr span) from)))
                                 (presentation-rows-between d from to))))
             (map (lambda (span)
                    (let ((r (row-at d (hash-table-ref (buffer-state b) 'rows) (cadr span))))
                      (and r (row-target r)))) spans))))))

;; Construct a genuine partial patch against the index, not a full patch
;; with its unselected lines removed. Keep unselected deletions as context;
;; omit unselected insertions. For unstaging, start from the reversed hunk.
;; SELECTED may span several hunks of one file: each gives a hunk of the
;; patch, whose lines past the first git apply --recount finds by context.
(define (partial-index-patch t selected stage?)
  (let* ((data (target-value t))
         (lines (filter (lambda (line) (and line (eq? (target-kind line) 'vc-hunk))) selected))
         (fragments (let loop ((ls lines) (out '()))
                      (cond ((null? ls) (reverse out))
                            ((member (caddr (target-value (car ls))) out) (loop (cdr ls) out))
                            (else (loop (cdr ls) (cons (caddr (target-value (car ls))) out)))))))
    (when (null? lines) (error "Select changed lines inside a file's hunks"))
    (unless (every (lambda (line) (equal? (take (target-value line) 2) (take data 2))) lines)
      (error "The region must stay inside one file's patch"))
    (let* ((header (take (string-split (chomp (car fragments)) "\n") 4))
           (hunks (filter-map (lambda (fragment)
                                (partial-hunk fragment
                                              (filter-map (lambda (line) (and (equal? (caddr (target-value line)) fragment)
                                                                              (cadddr (target-value line))))
                                                          lines)
                                              stage?))
                              fragments)))
      (when (null? hunks) (error "The selected region contains no changed lines"))
      (string-append (string-join (append (list (car header) (caddr header) (cadddr header)) (apply append hunks)) "\n") "\n"))))

(define (first-hunk selected)
  (or (find (lambda (t) (and t (eq? (target-kind t) 'vc-hunk))) selected)
      (error "Select changed lines inside a file's hunks")))

;; The range line and body of FRAGMENT's hunk with only the lines at
;; SELECTED-IDS changed, or #f when none of them is a change.
(define (partial-hunk fragment selected-ids stage?)
  (let* ((lines (string-split (chomp fragment) "\n"))
         (part (drop lines 4)) (positions (string-split (car part) " "))
         (coordinate (if stage? (cadr positions) (caddr positions)))
         (source-start (string->number (car (string-split (substring coordinate 1 (string-length coordinate)) ","))))
         (edits 0)
         (body (filter-map (lambda (entry)
                             (let* ((line (car entry)) (i (cdr entry))
                                    (marker (string-ref line 0))
                                    (sign (if stage? marker (case marker ((#\+) #\-) ((#\-) #\+) (else marker))))
                                    (selected? (memv i selected-ids))
                                    (content (substring line 1 (string-length line))))
                               (case sign
                                 ((#\space) line)
                                 ((#\\) (error "Select the whole hunk when a line has no final newline"))
                                 ((#\+ #\-)
                                  (if selected?
                                      (begin (set! edits (+ 1 edits)) (string-append (string sign) content))
                                      (and (char=? sign #\-) (string-append " " content))))
                                 (else (error "Region staging needs an ordinary text hunk with complete lines")))))
                           (map cons (cdr part) (iota (length (cdr part)) 1)))))
    (and (> edits 0)
         (let* ((old (length (filter (lambda (line) (not (string-prefix? "+" line))) body)))
                (new (length (filter (lambda (line) (not (string-prefix? "-" line))) body)))
                (dest-start (cond ((= old 0) (+ source-start 1)) ((= new 0) (- source-start 1)) (else source-start))))
           (cons (string-append "@@ -" (number->string source-start) "," (number->string old)
                                " +" (number->string dest-start) "," (number->string new) " @@")
                 body)))))

(define (index-edit! s stage?)
  (let* ((b (session-buffer s)) (selected (selected-patch-lines s b))
         (t (if selected (first-hunk selected) (target-at (doc s) (point s))))
         (f (file-target t)))
    (when (and selected (not (and t (eq? (target-kind t) 'vc-hunk))))
      (error "Select changed lines inside one text hunk"))
    (unless (git-index-action? t stage?) (error (if stage? "No unstaged file or hunk at point" "No staged file or hunk at point")))
    (let* ((v (target-value f)) (repo (car v)) (path (cadr v)) (old (list-ref v 4))
           (paths (if old (list old path) (list path))) (hunk (eq? (target-kind t) 'vc-hunk))
           (slot (or (hash-table-ref/default %git-writes repo #f) (make-request-slot)))
           (partial (and selected (partial-index-patch t selected stage?))))
      (when (request-pending? slot) (error "Already writing this Git index"))
      (hash-table-set! %git-writes repo slot)
      (request! slot
                (lambda ()
                  (let ((fresh (find (lambda (item) (equal? (target-value item) v)) (changes repo))))
                    (unless fresh (error "File status changed; refresh before editing the index")))
                  (if hunk
                      (let* ((data (target-value t)) (shown (cadr data)) (fragment (or partial (caddr data))))
                        (unless (string=? (target-diff f) shown) (error "Patch changed; reopen the diff before editing the index"))
                        (run-write! repo (append '("apply" "--cached" "--recount")
                                                (if (or stage? partial) '() '("--reverse")) '("-"))
                                    (if stage? "Stage Git hunk" "Unstage Git hunk") #:input fragment))
                      (run-write! repo (append (if stage? '("--literal-pathspecs" "add" "-A" "--")
                                                  '("--literal-pathspecs" "reset" "-q" "--")) paths)
                                  (if stage? "Stage Git file" "Unstage Git file")))
                  (and hunk (target-diff f)))
                (lambda (patch)
                  (when (and patch (eq? (buffer-mode b) 'vc-diff-mode) (eq? f (hash-table-ref (buffer-state b) 'target)))
                    (render-patch! b f patch))
                  (for-each (lambda (view)
                              (let* ((st (buffer-state view)) (table (inline-patches st)) (key (file-key f)))
                                (when (and (equal? repo (hash-table-ref st 'repo)) (hash-table-ref/default table key #f))
                                  (if patch (hash-table-set! table key patch) (hash-table-delete! table key)))))
                            (status-buffers))
                  (when (and selected (eq? b (session-buffer s)))
                    (sset! s 'extend #f)
                    (move! s (lambda (p) p)))
                  (message! s (if stage? "Staged" "Unstaged"))
                  (refresh-repository! repo))
                #:fail (lambda (e)
                         (message! s (error-text e))
                         (refresh-repository! repo))))))

(define (region-active? s) (any (lambda (r) (not (= (car r) (cadr r)))) (ranges s)))

(define (section-at s)
  (let ((t (target-at (doc s) (point s))))
    (and t (eq? (target-kind t) 'vc-section) (not (region-active? s)) (target-value t))))

;; The Git files of the status section SIDE.
(define (section-files b side)
  (let* ((st (buffer-state b)) (repo (hash-table-ref st 'repo)) (summary (hash-table-ref/default st 'summary #f)))
    (if (and summary (eq? (car repo) 'git))
        (map (lambda (e) (git-file repo e side))
             (filter (lambda (e) (memq side (file-sides (car e)))) (cdr summary)))
        '())))

(define (file-paths files)
  (append-map (lambda (f) (let ((v (target-value f))) (if (list-ref v 4) (list (list-ref v 4) (cadr v)) (list (cadr v))))) files))

(define (git-index! s repo args title done)
  (let ((slot (or (hash-table-ref/default %git-writes repo #f) (make-request-slot))))
    (when (request-pending? slot) (error "Already writing this Git index"))
    (hash-table-set! %git-writes repo slot)
    (request! slot (lambda () (run-write! repo args title))
              (lambda (_) (message! s done) (refresh-repository! repo))
              #:fail (lambda (e) (message! s (error-text e)) (refresh-repository! repo)))))

(define (git-head? repo) (and (optional-git-ref repo '("rev-parse" "--verify" "--quiet" "HEAD")) #t))

(define (stage-section! s side stage?)
  (let* ((b (session-buffer s)) (repo (hash-table-ref (buffer-state b) 'repo)) (files (section-files b side)))
    (cond ((null? files) (message! s "Nothing in this section"))
          ((and stage? (memq side '(worktree untracked)))
           (git-index! s repo (append '("--literal-pathspecs" "add" "-A" "--") (file-paths files))
                       "Stage section" (string-append "Staged " (number->string (length files)) " files")))
          ((and (not stage?) (eq? side 'index))
           (git-index! s repo (append '("--literal-pathspecs" "reset" "-q" "--") (file-paths files))
                       "Unstage section" (string-append "Unstaged " (number->string (length files)) " files")))
          ((eq? side 'conflict) (message! s "Resolve each conflicted file, then stage it with s"))
          (else (message! s (if stage? "Nothing to stage in this section" "Nothing to unstage in this section"))))))

(define-command (vc-stage s n)
  "Stage the Git file, hunk or selected lines at point.
On a section's heading, stage every file of the section."
  (let ((side (section-at s)) (t (target-at (doc s) (point s))))
    (cond (side (stage-section! s side #t))
          ((git-conflict-target? (file-target t)) (vc-git-resolve s n))
          (else (index-edit! s #t)))))

(define-command (vc-unstage s n)
  "Unstage the Git file, hunk or selected lines at point.
On a section's heading, unstage every file of the section."
  (let ((side (section-at s)))
    (if side (stage-section! s side #f) (index-edit! s #f))))

(define-command (vc-stage-all s n)
  "Stage every change to tracked files.
With a prefix argument, untracked files too."
  (let ((repo (current-git-repo s)))
    (git-index! s repo (if (> n 1) '("add" "-A") '("add" "-u")) "Stage all" "Staged all changes")))

(define-command (vc-unstage-all s n)
  "Unstage everything staged, keeping the working tree as it is."
  (let ((repo (current-git-repo s)))
    (request! (make-request-slot) (lambda () (git-head? repo))
              (lambda (head?)
                (git-index! s repo (if head? '("reset" "-q" "HEAD" "--" ".") '("rm" "-r" "-q" "--cached" "."))
                            "Unstage all" "Unstaged everything"))
              #:fail (lambda (e) (message! s (error-text e))))))

;; Ask with one key, y or n, then do it.
(define (vc-y-or-n s question thunk)
  (vc-read-char-choice! s (string-append question " (y or n) ")
                        (list (cons "y" thunk) (cons "n" (lambda () (message! s "Nothing discarded"))))))

;; Read exact leaf contents without filters, including symlink targets and
;; binary files. Refuse directories, special files and symlinked parents.
(define (discard-leaf repo path)
  (let ((kind (run (cadr repo) "sh"
                   (list "-c" (string-append
                                 "p=$1; d=$p; while [ \"${d%/*}\" != \"$d\" ]; do d=${d%/*}; "
                                 "if [ -L \"$d\" ]; then printf unsafe; exit; fi; done; "
                                 "if [ -L \"$p\" ]; then printf link; elif [ -f \"$p\" ]; then printf file; "
                                 "elif [ -e \"$p\" ]; then printf unsafe; else printf missing; fi") "sh" path))))
    (when (string=? kind "unsafe") (error "Discard only supports exact file paths; inspect the changed path again"))
    (cons kind
          (and (not (string=? kind "missing"))
               (sha-256 (run (cadr repo) "git"
                             (list "diff" "--no-index" "--binary" "--no-color" "--no-ext-diff" "--no-textconv" "--" "/dev/null" path)
                             #:accept-exit '(0 1)))))))

(define (discard-basis repo side files paths)
  (let ((actual (map target-value (changes repo))))
    (unless (every (lambda (f) (member (target-value f) actual)) files)
      (error "File changed; refresh status before discarding"))
    (list (and (eq? side 'index) (git-rebase-basis repo))
          (run-in repo (append '("--literal-pathspecs" "ls-files" "--stage" "-z" "--") paths))
          (map (lambda (path) (discard-leaf repo path)) paths))))

(define (discard-files! s repo side files)
  (cond
    ((null? files) (message! s "Nothing to discard"))
    ((not (memq side '(untracked worktree index))) (message! s "Resolve a conflicted file with e, or abort the operation"))
    (else
     (let* ((paths (file-paths files)) (n (length files))
            (what (if (= n 1) (label (cadr (target-value (car files)))) (string-append (number->string n) " files")))
            (question (case side ((untracked) (string-append "Delete untracked " what "?"))
                                 ((worktree) (string-append "Discard unstaged changes to " what "?"))
                                 (else (string-append "Discard staged and unstaged changes to " what ", back to HEAD?"))))
            (args (append (case side ((untracked) '("-f" "--"))
                                     ((worktree) '("--literal-pathspecs" "restore" "--worktree" "--"))
                                     (else '("--literal-pathspecs" "restore" "--source=HEAD" "--staged" "--worktree" "--"))) paths))
            (done (case side ((untracked) (string-append "Deleted " what))
                             ((worktree) (string-append "Discarded changes to " what))
                             (else (string-append "Reset " what " to HEAD")))))
       (request! (make-request-slot) (lambda () (discard-basis repo side files paths))
                 (lambda (basis)
                   (vc-y-or-n s question
                     (lambda ()
                       (request! (make-request-slot)
                                 (lambda ()
                                   (run-write! repo args question #:program (if (eq? side 'untracked) "rm" "git")
                                     #:check (lambda ()
                                               (unless (equal? basis (discard-basis repo side files paths))
                                                 (error "File contents changed; review them before discarding")))))
                                 (lambda (_) (message! s done) (refresh-repository! repo))
                                 #:fail (lambda (e) (message! s (error-text e)) (refresh-repository! repo))))))
                 #:fail (lambda (e) (message! s (error-text e)) (refresh-repository! repo)))))))

(define (discard-hunk! s t selected)
  (let* ((data (target-value t)) (f (car data)) (v (target-value f)) (repo (car v)) (side (cadddr v))
         (shown (cadr data))
         (patch (if selected (partial-index-patch t selected #f) (caddr data)))
         (args (append '("apply" "--recount")
                       (if (eq? side 'index) '("--index") '())
                       ;; A partial patch is already reversed; a whole hunk is reversed here.
                       (if selected '() '("--reverse")) '("-"))))
    (when (and selected (eq? side 'index)) (error "Unstage the lines first, then discard them"))
    (vc-y-or-n s (string-append "Discard " (if selected "the selected lines" "this hunk") " of " (label (cadr v)) "?")
      (lambda ()
        (request! (make-request-slot)
                  (lambda ()
                    (unless (string=? (target-diff f) shown) (error "Patch changed; look at it again before discarding"))
                    (run-write! repo args "Discard hunk" #:input patch))
                  (lambda (_)
                    (sset! s 'extend #f)
                    (message! s "Discarded")
                    (let ((b (session-buffer s)))
                      (when (status-buffer? b) (hash-table-delete! (inline-patches (buffer-state b)) (file-key f))
                        (toggle-file-patch! s b f #:show #t)))
                    (refresh-repository! repo))
                  #:fail (lambda (e) (message! s (error-text e)) (refresh-repository! repo)))))))

(define-command (vc-discard-at-point s n)
  "Discard the change at point after asking.
That is the lines selected, a hunk, a file, or every file of a section.
Untracked files are deleted."
  (let* ((b (session-buffer s)) (side (section-at s)))
    (if side
        (discard-files! s (hash-table-ref (buffer-state b) 'repo) side (section-files b side))
        (let* ((selected (selected-patch-lines s b))
               (t (if selected (first-hunk selected) (target-at (doc s) (point s)))))
          (cond ((and t (eq? (target-kind t) 'vc-hunk) (file-target t)) (discard-hunk! s t selected))
                ((file-target t) => (lambda (f) (discard-files! s (car (target-value f)) (cadddr (target-value f)) (list f))))
                ((and t (eq? (target-kind t) 'vc-stash)) (vc-stash-drop s n))
                ((jj-file-target t) (vc-jj-restore s n))
                ((and t (eq? (target-kind t) 'vc-change)) (vc-jj-abandon s n))
                (else (message! s "Nothing to discard at point")))))))

(define-mode vc-commit-mode
  "Edit a Git commit message while reviewing the staged snapshot."
  #:keys '(("C-c C-c" vc-commit-finish) ("C-c C-k" vc-commit-cancel)))

(define (git-index-token repo)
  (cons (list (chomp (run-in repo '("rev-parse" "--revs-only" "HEAD")))
              (chomp (run-in repo '("rev-parse" "--revs-only" "MERGE_HEAD")))
              (optional-git-ref repo '("symbolic-ref" "--quiet" "HEAD")))
        (chomp (run-in repo '("write-tree")))))

(define (git-index-snapshot repo)
  (let* ((token (git-index-token repo)) (head (caar token))
         (base (if (string=? head "") (chomp (run-in repo '("hash-object" "-t" "tree" "-w" "--stdin") #:input "")) head)))
    ;; Build the preview from immutable objects, not from a moving index.
    (cons token (run-in repo (list "diff" "--no-color" "--no-ext-diff" "--no-textconv" "--no-relative"
                                  "--ignore-submodules=none" "--submodule=short" "--full-index" "--binary"
                                  base (cdr token) "--")))))

;; Reuse cancelled messages only for the same operation and revision.
(define (open-vc-draft! s repo origin kind identity initial plan preview-target patch)
  (let* ((suffix (string-append " " (cadr repo) "*"))
         (name (string-append "*vc-" (symbol->string kind) suffix))
         (old (buffer-named name))
         (old-data (and old (buffer-state old)))
         (b (if (and (list? old-data) (= (length old-data) 5) (equal? (list-ref old-data 4) identity))
                old (make-generated-buffer! name (make-document initial) 'vc-commit-mode)))
         (preview-name (string-append "*vc-message-preview" suffix))
         (preview (or (buffer-named preview-name)
                      (make-generated-buffer! preview-name (make-presentation) 'vc-diff-mode #:state (make-hash-table)))))
    (set-buffer-state! b (list repo plan origin kind identity))
    (render-patch! preview preview-target patch)
    (show-buffer! s b)
    (display-buffer! s (buffer-document preview))
    (message! s "C-c C-c saves the message · C-c C-k keeps the draft and returns")))

(define (git-draft! s kind)
  (let* ((repo (current-git-repo s)) (origin (session-buffer s)) (args (vc-transient-args s))
         (extra (filter (lambda (a) (member a '("--no-verify" "--signoff" "--allow-empty"))) args)))
    (request! (make-request-slot)
              (lambda ()
                ;; -a stages first, so the preview shows what is committed.
                (when (and (member "--all" args) (not (eq? kind 'reword)))
                  (run-write! repo '("add" "-u") "Stage all modified files"))
                (let* ((snapshot (git-index-snapshot repo)) (token (car snapshot)) (head (caar token))
                       (new? (eq? kind 'commit)) (reword? (eq? kind 'reword)))
                  (when (and (not new?) (or (string=? head "") (not (string=? (cadar token) ""))))
                    (error "Amend and reword require an existing HEAD outside a merge"))
                  (if (and new? (string=? (cdr snapshot) "") (string=? (cadar token) "") (not (member "--allow-empty" args))) #f
                      (list token
                            (if reword? (chomp (run-in repo (list "rev-parse" (string-append head "^{tree}")))) (cdr token))
                            (if new? "" (chomp (run-in repo (list "show" "-s" "--format=%B" head "--"))))
                            (if reword? (target-diff (target 'vc-git-commit (list repo head))) (cdr snapshot))
                            head))))
              (lambda (draft)
                (guard (e (#t (message! s (error-text e))))
                  (if draft
                      (open-vc-draft! s repo origin kind (list-ref draft 4) (caddr draft) (append (take draft 2) (list extra))
                                      (target (case kind ((commit) 'vc-index-preview) ((amend) 'vc-amend-preview)
                                                    (else 'vc-reword-preview)) repo)
                                      (cadddr draft))
                      (message! s "Nothing staged"))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-commit s n)
  "Visit a Git commit message buffer with a staged-only preview."
  (git-draft! s 'commit))

(define-command (vc-git-amend s n)
  "Edit the HEAD message and amend it with the reviewed Git index."
  (git-draft! s 'amend))

(define-command (vc-git-reword s n)
  "Edit the HEAD message without incorporating staged changes."
  (git-draft! s 'reword))

(define-command (vc-commit-cancel s n)
  "Return to the repository view and keep the unsaved draft."
  (show-buffer! s (caddr (buffer-state (session-buffer s))))
  (message! s "Message draft kept; no write made"))

(define (close-vc-draft! s b st)
  (when (eq? b (session-buffer s)) (show-buffer! s (caddr st)))
  (drop-buffer! s b)
  ;; The preview pane goes with the message, as Magit's diff does.
  (let* ((preview (buffer-named (string-append "*vc-message-preview " (cadr (car st)) "*")))
         (i (and preview (list-index (lambda (v) (document=? (view-document v) (buffer-document preview))) (session-panes s)))))
    (when (and i (> (length (session-panes s)) 1))
      (let ((focus (session-focus s)))
        (delete-pane! s i)
        (sset! s 'focus (min (if (> focus i) (- focus 1) focus) (- (length (session-panes s)) 1)))))))

(define-command (vc-commit-finish s n)
  "Save this message in the reviewed Git or Jujutsu change."
  (let* ((b (session-buffer s)) (st (buffer-state b)) (repo (car st)) (plan (cadr st))
         (kind (cadddr st)) (d (doc s)) (message (document-substring d 0 (document-length d))))
    (case kind
      ;; PLAN: the description the message was written from, the revision.
      ((describe)
       (jj-write! s repo #f (list "describe" "-r" (cdr plan) "--stdin") #:input message
                  #:check (lambda ()
                            (unless (equal? (list (car plan)) (jj-descriptions repo (cdr plan)))
                              (error "The description is another now; C-c C-k, then open the message again")))
                  #:after (lambda () (close-vc-draft! s b st))))
      ;; PLAN: the working-copy commit the preview shows.
      ((jj-commit)
       (jj-write! s repo #f (list "commit" "-m" (chomp message)) #:check-files #t
                  #:check (lambda ()
                            (unless (string=? plan (jj-working-copy-id repo))
                              (error "The working copy changed since this preview; C-c C-k, then c shows it, the message kept")))
                  #:after (lambda () (close-vc-draft! s b st))))
      ;; PLAN: the joined descriptions, the targets, jj's switches.
      ((squash)
       (jj-write! s repo #f
                  (lambda () (append (squash-args repo (cadr plan) (caddr plan)) (list "-m" (chomp message))))
                  #:check (lambda ()
                            (unless (equal? (car plan) (join-messages (item-messages repo (cadr plan))))
                              (error "The descriptions are others now; C-c C-k, then squash again")))
                  #:after (lambda () (close-vc-draft! s b st) (clear-marks! s))))
      (else (git-finish! s b st repo plan kind message)))))

(define (git-finish! s b st repo plan kind message)
  (let ((slot (or (hash-table-ref/default %git-writes repo #f) (make-request-slot)))
        (args (append (case kind ((commit) '("commit" "-F" "-")) ((amend) '("commit" "--amend" "-F" "-"))
                                  (else '("commit" "--amend" "--only" "-F" "-")))
                      (if (> (length plan) 2) (caddr plan) '()))))
    (when (string=? (string-trim message) "") (error "Enter a commit message first"))
    (when (request-pending? slot) (error "Already writing this Git index"))
    (hash-table-set! %git-writes repo slot)
    (request! slot
              (lambda ()
                (unless (equal? (car plan) (git-index-token repo))
                  (error "HEAD or staged tree changed; reopen the commit draft to review it"))
                (run-write! repo args (case kind ((commit) "Commit staged Git changes") ((amend) "Amend Git commit")
                                           (else "Reword Git commit")) #:input message)
                (string=? (cadr plan) (chomp (run-in repo '("rev-parse" "HEAD^{tree}")))))
              (lambda (reviewed?)
                (close-vc-draft! s b st)
                (message! s (if reviewed? (case kind ((commit) "Committed staged changes") ((amend) "Amended HEAD")
                                                     (else "Reworded HEAD; index unchanged"))
                                "Commit created, but its tree differs from the preview; inspect HEAD"))
                (refresh-repository! repo))
              #:fail (lambda (e) (message! s (error-text e))))))

(define %jj-writes (make-hash-table))

(define (jj-operation-id repo)
  (chomp (jj-read repo '("op" "log" "-n" "1" "--no-graph" "-T" "id ++ \"\\n\""))))

;; How the lines start that say what a jj command did; the others are
;; about the working copy, or advice for a shell.
(define %jj-results
  '("Rebased" "Skipped" "Abandoned" "Deleted bookmarks" "Absorbed" "Duplicated" "Reverted" "Created" "Moved" "Selected changes"
    "New conflicts appeared" "Existing conflicts were resolved"))

(define (jj-summary verb said)
  (let* ((starts? (lambda (l) (lambda (p) (string-prefix? p l))))
         (conflict? (lambda (l) (string-prefix? "New conflicts appeared" l)))
         ;; Resolving one of a change's files, jj calls the rest new.
         (lines (filter (lambda (l) (and (any (starts? l) %jj-results) (not (and (string=? verb "jj resolve") (conflict? l)))))
                        (nonempty-lines said)))
         (trim (lambda (l) (if (memv (string-ref l (- (string-length l) 1)) '(#\: #\.)) (substring l 0 (- (string-length l) 1)) l))))
    (string-append verb ": " (if (null? lines) "done" (label (string-join (map trim lines) " · ")))
                   (if (any conflict? lines) " · C on one resolves it, u undoes" ""))))

;; Run jj with ARGS, or what the procedure ARGS returns in the task, then
;; say what jj did. BEFORE is the operation that what is written was
;; reviewed at, or #f when a later one changes nothing for this write.
;; CHECK raises to refuse. It and the operation are checked last, holding
;; the lease: remote evidence takes a while to read.
(define (jj-write! s repo before args #:after [done #f] #:input [input #f] #:destination [destination '()] #:check-files [check-files #f] #:check [check #f])
  (let ((slot (or (hash-table-ref/default %jj-writes repo #f) (make-request-slot))))
    (when (request-pending? slot) (error "Already writing this Jujutsu repository"))
    (hash-table-set! %jj-writes repo slot)
    (request! slot
              (lambda ()
                (let ((start (jj-operation-id repo)) (said ""))
                  (when (and before (not (string=? before start)))
                    (error "Jujutsu operation changed; refresh before trying again"))
                  (when check-files
                    (run-write! repo '("status") "Check Jujutsu working copy before rewriting a selected file")
                    (unless (string=? start (jj-operation-id repo))
                      (error "Working copy changed; review the newly recorded patch before trying again")))
                  (let* ((args (if (procedure? args) (args) args))
                         (words (filter (lambda (a) (not (string-prefix? "--" a))) args))
                         (verb (string-append "jj " (car words)
                                              (if (member (car words) '("git" "op" "bookmark")) (string-append " " (cadr words)) ""))))
                    (run-write! repo args (if (null? destination) verb "Push Jujutsu bookmark")
                                #:input input #:destination destination #:said (lambda (text) (set! said text))
                                #:check (lambda ()
                                          (when (and (or before check-files) (not (string=? start (jj-operation-id repo))))
                                            (error "Jujutsu operation changed; refresh before trying again"))
                                          (when check (check))))
                    (if (string=? start (jj-operation-id repo)) (string-append verb " changed nothing")
                        (jj-summary verb said)))))
              (lambda (summary)
                (message! s summary)
                (refresh-repository! repo)
                (when done (done)))
              #:fail (lambda (e) (message! s (error-text e)) (refresh-repository! repo)))))

(define (current-jj-repo s)
  (let* ((b (session-buffer s)) (st (and b (buffer-state b)))
         (subject (jj-patch-subject s))
         (repo (or (and subject (car (target-value subject)))
                   (and (hash-table? st) (hash-table-ref/default st 'repo #f)))))
    (unless repo (error "Open a Jujutsu workspace first"))
    (if (eq? (car repo) 'jj) repo (error "This is not a Jujutsu workspace"))))

