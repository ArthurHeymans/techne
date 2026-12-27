;;; Log: the history graph of the refs chosen, each commit a target.

(define (history-id-at s)
  (let ((t (target-at (doc s) (point s))))
    (and t (memq (target-kind t) '(vc-git-commit vc-change))
         (let ((v (target-value t)))
           (if (and (eq? (target-kind t) 'vc-change) (pair? (cddr v))) (caddr v) (cadr v))))))

(define-command (vc-copy-history-id s n)
  "Copy the selected commit or change ID."
  (let ((id (history-id-at s)))
    (if id (begin (kill-save! s id #f #f) (message! s id))
        (message! s "No commit or change at point"))))

(define-command (vc-log-help s n)
  "Show the history commands available in this view and at point."
  (let* ((bound (lambda (group)
                  (filter (lambda (e) (eq? (effective-binding s (kbd (cadr e))) (cadddr e))) group)))
         (selected (if (history-id-at s)
                       (bound '((suffix "RET" "Open change" vc-visit-at-point)
                                (suffix "SPC" "Preview beside history" vc-diff-at-point)
                                (suffix "w" "Copy ID" vc-copy-history-id)
                                (suffix "TAB" "Expand or fold files" vc-toggle-section)
                                (suffix "A" "Cherry-pick" vc-cherry-pick-menu)
                                (suffix "V" "Revert" vc-revert-menu)
                                (suffix "X" "Reset to commit" vc-reset-menu)
                                (suffix "r" "Rebase" vc-rebase-menu)))
                       '()))
         (browse (bound '((suffix "n" "Next entry" vc-next-item)
                          (suffix "p" "Previous entry" vc-previous-item)
                          (suffix "g" "Refresh history" vc-log-refresh)
                          (suffix "g r" "Refresh history" vc-log-refresh)
                          (suffix "+" "Show more" vc-log-more)
                          (suffix "+" "Show more" vc-jj-more)
                          (suffix "q" "Back to status" vc-return-to-status)
                          (suffix "q" "Close status" quit-window)))))
    (vc-transient! s (cons "History" (append (if (null? selected) '() (list (cons "At point" selected)))
                                           (list (cons "Browse" browse))
                                            (if (log-preview-view s)
                                                '(("Preview" (suffix "M-<next>" "Page down" vc-log-preview-next-page)
                                                             (suffix "M-<prior>" "Page up" vc-log-preview-previous-page)))
                                                '()))))))

(define-mode vc-log-mode
  "Browse a history graph of commits.
\\[vc-visit-at-point] opens the commit at point in this pane. Space
previews it beside history. \\[vc-cherry-pick-menu] picks it, \\[vc-reset-menu]
resets to it, \\[vc-rebase-menu] rewrites from it."
  #:parent 'special-mode
  #:directory (lambda (b) (normal-directory (cadr (hash-table-ref (buffer-state b) 'repo))))
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("RET" vc-visit-at-point) ("=" vc-diff-at-point) ("SPC" vc-diff-at-point) ("n" vc-next-item) ("p" vc-previous-item)
           ("M-<next>" vc-log-preview-next-page) ("M-<prior>" vc-log-preview-previous-page)
           ("g" vc-log-refresh) ("+" vc-log-more) ("q" vc-return-to-status) ("?" vc-log-help) ("l" vc-log-menu) ("w" vc-copy-history-id)
           ("A" vc-cherry-pick-menu) ("V" vc-revert-menu) ("X" vc-reset-menu) ("r" vc-rebase-menu) ("c" vc-commit-menu)
           ("b" vc-branch-menu) ("t" vc-tag-menu) ("m" vc-merge-menu) ("d" vc-diff-menu) ("$" vc-process-log))
  #:normal '(("RET" vc-visit-at-point) ("=" vc-diff-at-point) ("SPC" vc-diff-at-point) ("n" vc-next-item) ("p" vc-previous-item)
             ("M-<next>" vc-log-preview-next-page) ("M-<prior>" vc-log-preview-previous-page)
             ("g r" vc-log-refresh) ("+" vc-log-more) ("q" vc-return-to-status) ("?" vc-log-help) ("w" vc-copy-history-id)
             ("A" vc-cherry-pick-menu) ("V" vc-revert-menu) ("X" vc-reset-menu) ("r" vc-rebase-menu) ("c" vc-commit-menu)
             ("b" vc-branch-menu) ("t" vc-tag-menu) ("d" vc-diff-menu) ("$" vc-process-log)))

(define (git-graph-lines repo revs args limit)
  (map (lambda (line) (string-split line (string (integer->char 31))))
       (nonempty-lines
        (run-in repo (append (list "--no-optional-locks" "log" "--graph" "--decorate=full" "--color=never"
                                   (string-append "--max-count=" (number->string limit))
                                   "--format=%x1f%H%x1f%h%x1f%D%x1f%s%x1f%an%x1f%ar")
                             args revs '("--"))))))

(define (log-commit-row repo fields i columns hash-width)
  (if (< (length fields) 7)
      (row (list (make-string (+ hash-width 1) #\space) (list (car fields) 'vc.graph)) #:key (list 'graph i))
      (let* ((c (cdr fields)) (sha (car c)) (short (cadr c))
             (prefix (list (list short 'vc.hash) (make-string (+ 1 (- hash-width (string-length short))) #\space)))
             (subject (append (ref-runs (caddr c)) (list (label (cadddr c))))))
        (row (vc-log-column-runs columns prefix (car fields) subject (label (list-ref c 4)) (label (list-ref c 5)))
             #:key (list 'commit sha) #:target (target 'vc-git-commit (list repo sha))))))

(define (log-pane-columns s i)
  (let* ((place (list-ref (pane-places s) i)) (x (car place)) (right (+ x (caddr place)))
         (columns (or (sget s 'viewport-columns) 100))
         (cell (lambda (f) (exact (floor (+ (* f columns) 0.5))))))
    (max 1 (- (cell right) (cell x) 1 (if (< right 0.9999) (or (sget s 'viewport-split-gap) 1) 0)))))

(define (render-log! b columns)
  (let* ((st (buffer-state b)) (repo (hash-table-ref st 'repo)) (lines (hash-table-ref st 'lines))
         (limit (hash-table-ref st 'limit))
         (hash-width (fold (lambda (f n) (if (< (length f) 7) n (max n (string-length (caddr f))))) 0 lines)))
    (hash-table-set! st 'columns columns)
    (hash-table-set! st 'rows
      (present! (buffer-document b)
        (append (list (row (list (list (string-append "Commits in " (string-join (hash-table-ref st 'revs) " ")) 'heading)
                                 (let ((args (hash-table-ref st 'args)))
                                   (if (null? args) "" (list (string-append "  " (string-join args " ")) 'shadow))))
                           #:key 'head))
                (hint-rows "RET open · SPC preview · Alt+PgUp/PgDn scroll preview · ? actions" 'hints)
                (map (lambda (fields i)
                       (log-commit-row repo fields i columns hash-width))
                     lines (iota (length lines)))
                (if (>= (count (lambda (f) (>= (length f) 7)) lines) limit)
                    (hint-rows (string-append (number->string limit) " commits shown · + shows more") 'more)
                    '()))))))

(add-hook! 'viewport-changed 'vc-log-columns
  (lambda (s columns rows)
    (for-each (lambda (view i)
                (let* ((b (document-buffer (view-document view))) (width (log-pane-columns s i)))
                  (when (and b (eq? (buffer-mode b) 'vc-log-mode)
                             (not (equal? width (hash-table-ref/default (buffer-state b) 'columns #f))))
                    (render-log! b width))))
              (session-panes s) (iota (length (session-panes s))))))

(define (show-log! s repo revs args #:limit [limit 256] #:show [show #t])
  (let ((origin (session-buffer s)))
    (when show (message! s "Reading history…"))
    (request! (make-request-slot) (lambda () (git-graph-lines repo revs args limit))
              (lambda (lines)
                (let* ((name (string-append "*vc-log " (cadr repo) "*"))
                       (b (or (buffer-named name)
                              (make-generated-buffer! name (make-presentation) 'vc-log-mode #:state (make-hash-table))))
                       (st (buffer-state b)))
                  (hash-table-set! st 'repo repo)
                  (hash-table-set! st 'revs revs)
                  (hash-table-set! st 'args args)
                  (hash-table-set! st 'limit limit)
                  (hash-table-set! st 'lines lines)
                  (hash-table-set! st 'refresh (lambda () (show-log! s repo revs args #:limit limit #:show #f)))
                  (render-log! b (log-pane-columns s (or (list-index (lambda (v) (document=? (view-document v) (buffer-document b)))
                                                                      (session-panes s))
                                                          (session-focus s))))
                  (when show (message! s #f))
                  (when (and show (not (eq? (session-buffer s) b)) (eq? origin (session-buffer s)))
                    (show-buffer! s b))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define (log-args s)
  (let ((args (vc-transient-args s)))
    (filter (lambda (a) (or (member a '("--first-parent" "--no-merges" "--reverse")) (string-prefix? "--author=" a)
                            (string-prefix? "--grep=" a) (string-prefix? "-G" a)))
            args)))

(define (log-limit s)
  (let ((v (vc-transient-value s "--max-count="))) (or (and v (string->number v)) 256)))

(define-command (vc-log-current s n)
  "Show the history of the current branch."
  (show-log! s (current-git-repo s) '("HEAD") (log-args s) #:limit (log-limit s)))

(define-command (vc-log-other s n)
  "Show the history of a branch or revision read in the minibuffer."
  (let ((args (log-args s)) (limit (log-limit s)))
    (read-ref s "Log of: " (lambda (ref) (show-log! s (current-git-repo s) (list ref) args #:limit limit)))))

(define-command (vc-log-branches s n)
  "Show the history of every local branch."
  (show-log! s (current-git-repo s) '("--branches") (log-args s) #:limit (log-limit s)))

(define-command (vc-log-all-branches s n)
  "Show the history of every local and remote branch."
  (show-log! s (current-git-repo s) '("--branches" "--remotes") (log-args s) #:limit (log-limit s)))

(define-command (vc-log-all s n)
  "Show the history of every ref."
  (show-log! s (current-git-repo s) '("--all") (log-args s) #:limit (log-limit s)))

(define-command (vc-return-to-status s n)
  "Leave this view for the repository's status.
The patch shown beside it is closed."
  (let* ((b (session-buffer s)) (repo (hash-table-ref (buffer-state b) 'repo)) (status (status-buffer repo)))
    (for-each (lambda (name)
                (let* ((other (buffer-named name))
                       (i (and other (list-index (lambda (v) (document=? (view-document v) (buffer-document other))) (session-panes s)))))
                  (when (and i (not (= i (session-focus s))) (> (length (session-panes s)) 1))
                    (let ((focus (session-focus s)))
                      (delete-pane! s i)
                      (sset! s 'focus (if (> focus i) (- focus 1) focus))))))
              (list (string-append "*vc-diff " (cadr repo) "*")))
    (show-buffer! s status)
    (refresh! status)))

(define-command (vc-log-refresh s n)
  "Read this history again."
  (let ((refresh (hash-table-ref/default (buffer-state (session-buffer s)) 'refresh #f)))
    (when refresh (refresh))))

(define-command (vc-log-more s n)
  "Show twice as many commits."
  (let* ((st (buffer-state (session-buffer s))))
    (show-log! s (hash-table-ref st 'repo) (hash-table-ref st 'revs) (hash-table-ref st 'args)
               #:limit (* 2 (hash-table-ref st 'limit)))))

(define-command (vc-log-menu s n)
  "Show the log menu."
  (if (git-repo? s)
      (vc-transient! s
        '("Log"
          ("Arguments" (option "-n" "Limit number of commits" "--max-count=")
                       (option "-A" "Only commits by author" "--author=")
                       (option "-F" "Only commits whose message matches" "--grep=")
                       (switch "-f" "First parent only" "--first-parent")
                       (switch "-m" "Omit merges" "--no-merges"))
          ("Log" (suffix "l" "Current branch" vc-log-current) (suffix "o" "Other" vc-log-other)
                 (suffix "h" "HEAD" vc-log-current))
          ("" (suffix "L" "Local branches" vc-log-branches) (suffix "b" "All branches" vc-log-all-branches)
              (suffix "a" "All references" vc-log-all))))
      (vc-jj-log-menu s n)))

;;; Diff menu

(define (show-range! s args title)
  (let ((flags (filter (lambda (a) (member a '("--ignore-all-space" "--ignore-blank-lines" "--function-context" "--find-renames")))
                       (vc-transient-args s))))
    (show-target-diff! s (target 'vc-git-range (list (current-git-repo s) (append flags args)
                                                     (if (null? flags) title (string-append title " · " (string-join flags " "))))))))

(define-command (vc-diff-unstaged s n) "Show every unstaged change." (show-range! s '() "Unstaged changes · index → working tree"))
(define-command (vc-diff-staged s n) "Show every staged change." (show-range! s '("--cached") "Staged changes · HEAD → index"))
(define-command (vc-diff-worktree s n) "Show every change since HEAD." (show-range! s '("HEAD") "Uncommitted changes · HEAD → working tree"))

(define-command (vc-diff-range s n)
  "Show the changes between two revisions, written A..B or A...B."
  (read-name s "Diff range (A..B): "
    (lambda (range) (show-range! s (list range) (string-append "Range " range)))))

(define-command (vc-diff-commit s n)
  "Show a commit, the one at point or one read."
  (with-commit s "Show commit: " (lambda (sha) (show-target-diff! s (target 'vc-git-commit (list (current-git-repo s) sha))))))

(define-command (vc-diff-menu s n)
  "Show the diff menu."
  (vc-transient! s
    '("Diff"
      ("Arguments" (switch "-w" "Ignore whitespace" "--ignore-all-space") (switch "-b" "Ignore blank lines" "--ignore-blank-lines")
                   (switch "-f" "Show whole functions" "--function-context") (switch "-M" "Detect renames" "--find-renames"))
      ("Show" (suffix "d" "What is at point" vc-diff-at-point) (suffix "u" "Unstaged" vc-diff-unstaged)
              (suffix "s" "Staged" vc-diff-staged) (suffix "w" "Working tree against HEAD" vc-diff-worktree))
      ("Commits" (suffix "c" "A commit" vc-diff-commit) (suffix "r" "A range" vc-diff-range)))))

;;; Refs: branches, remote branches and tags.

(define-mode vc-refs-mode
  "The repository's branches and tags, with their upstreams.
\\[vc-visit-at-point] shows a ref's history; the branch menu acts on the
branch at point."
  #:parent 'special-mode
  #:directory (lambda (b) (normal-directory (cadr (hash-table-ref (buffer-state b) 'repo))))
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("RET" vc-refs-log) ("=" vc-diff-at-point) ("n" vc-next-item) ("p" vc-previous-item) ("g" vc-show-refs)
           ("b" vc-branch-menu) ("k" vc-refs-delete) ("x" vc-refs-delete) ("q" quit-window) ("?" vc-dispatch)
           ("m" vc-merge-menu) ("r" vc-rebase-menu) ("l" vc-log-menu))
  #:normal '(("RET" vc-refs-log) ("=" vc-diff-at-point) ("n" vc-next-item) ("p" vc-previous-item) ("g r" vc-show-refs)
             ("b" vc-branch-menu) ("x" vc-refs-delete) ("q" quit-window) ("?" vc-dispatch)))

(define-command (vc-show-refs s n)
  "Show the repository's branches, remote branches and tags."
  (show-refs! s (current-git-repo s) #t))

(define (show-refs! s repo show)
  (begin
    (request! (make-request-slot)
              (lambda ()
                (map (lambda (line) (string-split line "\t"))
                     (nonempty-lines
                      (run-in repo '("for-each-ref" "--sort=-committerdate"
                                     "--format=%(refname)%09%(refname:short)%09%(objectname)%09%(objectname:short)%09%(upstream:short)%09%(upstream:track)%09%(HEAD)%09%(contents:subject)"
                                     "refs/heads/" "refs/remotes/" "refs/tags/")))))
              (lambda (refs)
                (let* ((name (string-append "*vc-refs " (cadr repo) "*"))
                       (b (or (buffer-named name) (make-generated-buffer! name (make-presentation) 'vc-refs-mode #:state (make-hash-table))))
                       (st (buffer-state b))
                       (of (lambda (prefix) (filter (lambda (r) (and (>= (length r) 8) (string-prefix? prefix (car r))
                                                                     (not (string-suffix? "/HEAD" (car r))))) refs)))
                       (ref-row (lambda (r face)
                                  (row (append (list (if (string=? (list-ref r 6) "*") (list "@ " 'vc.working-copy) "  ")
                                                     (list (pad (label (cadr r)) 28) face) (list (list-ref r 3) 'vc.hash) " ")
                                               (if (string=? (list-ref r 4) "") '()
                                                   (list (list (label (list-ref r 4)) 'vc.remote)
                                                         (list (if (string=? (list-ref r 5) "") " " (string-append " " (list-ref r 5) " ")) 'warning)))
                                               (list (label (string-join (drop r 7) "\t"))))
                                       #:key (car r) #:target (target 'vc-git-ref (list repo (list-ref r 2) (cadr r) (car r)))))))
                  (hash-table-set! st 'repo repo)
                  (hash-table-set! st 'refresh (lambda () (show-refs! s repo #f)))
                  (hash-table-set! st 'rows
                    (present! (buffer-document b)
                      (append (list (row (list (list "Branches and tags" 'heading)) #:key 'head))
                              (hint-rows "RET log · b branch menu · k delete · m merge · r rebase onto · q quit" 'hints)
                              (section 'local "Local branches" (of "refs/heads/") '() (lambda (rs) (map (lambda (r) (ref-row r 'vc.branch)) rs)))
                              (section 'remote "Remote branches" (of "refs/remotes/") '() (lambda (rs) (map (lambda (r) (ref-row r 'vc.remote)) rs)))
                              (section 'tags "Tags" (of "refs/tags/") '() (lambda (rs) (map (lambda (r) (ref-row r 'vc.tag)) rs))))))
                  (when (and show (not (eq? (session-buffer s) b))) (pop-to-buffer! s b))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define (ref-at s)
  (let ((t (target-at (doc s) (point s))))
    (if (and t (eq? (target-kind t) 'vc-git-ref)) (target-value t) (error "Move to a branch or tag first"))))

(define-command (vc-refs-log s n)
  "Show the history of the branch or tag at point."
  (let ((r (ref-at s))) (show-log! s (car r) (list (cadddr r)) '())))

(define-command (vc-refs-delete s n)
  "Delete the local branch or tag at point, after asking."
  (let* ((r (ref-at s)) (full (cadddr r)) (short (caddr r)))
    (cond ((string-prefix? "refs/heads/" full)
           (vc-y-or-n s (string-append "Delete branch " (label short) "?")
             (lambda () (git-command! s (car r) (list "branch" "-d" "--" short) (string-append "Delete " (label short))))))
          ((string-prefix? "refs/tags/" full)
           (vc-y-or-n s (string-append "Delete tag " (label short) "?")
             (lambda () (git-command! s (car r) (list "tag" "-d" short) (string-append "Delete " (label short))))))
          (else (message! s "Remote branches are deleted by pushing; use ! push --delete")))))

;;; Interactive rebase: the plan in a buffer, edited with keys, then run.

(define-mode vc-rebase-todo-mode
  "Plan an interactive rebase, oldest commit first.
Each line's action is set with a key: \\[vc-todo-pick] pick, \\[vc-todo-reword]
reword, \\[vc-todo-edit] edit, \\[vc-todo-squash] squash,
\\[vc-todo-fixup] fixup, \\[vc-todo-drop] drop; \\[vc-todo-up] and
\\[vc-todo-down] move it. \\[vc-todo-finish] runs the rebase,
\\[vc-todo-cancel] leaves it."
  #:parent 'special-mode
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("p" vc-todo-pick) ("r" vc-todo-reword) ("e" vc-todo-edit) ("s" vc-todo-squash) ("f" vc-todo-fixup)
           ("d" vc-todo-drop) ("k" vc-todo-drop) ("M-p" vc-todo-up) ("M-n" vc-todo-down) ("M-<up>" vc-todo-up) ("M-<down>" vc-todo-down)
           ("n" vc-next-item) ("RET" vc-diff-at-point) ("C-c C-c" vc-todo-finish) ("C-c C-k" vc-todo-cancel) ("q" vc-todo-cancel)
           ("?" vc-todo-help))
  #:normal '(("p" vc-todo-pick) ("r" vc-todo-reword) ("e" vc-todo-edit) ("s" vc-todo-squash) ("f" vc-todo-fixup)
             ("d" vc-todo-drop) ("M-p" vc-todo-up) ("M-n" vc-todo-down) ("RET" vc-diff-at-point)
             ("C-c C-c" vc-todo-finish) ("C-c C-k" vc-todo-cancel) ("q" vc-todo-cancel)))

(define (git-rebase-basis repo)
  (cons (optional-git-ref repo '("symbolic-ref" "--quiet" "HEAD"))
        (chomp (run-in repo '("rev-parse" "--verify" "HEAD")))))

;; The plan for SHA through the observed HEAD: (base entries basis).
(define (git-rebase-plan repo sha)
  (let* ((basis (git-rebase-basis repo))
         (head (cdr basis))
         (base (git-rebase-base repo sha))
         (range (if base (string-append base ".." head) head)))
    (unless (null? (nonempty-lines (run-in repo (list "rev-list" "--merges" range "--"))))
      (error "This history has merges; rebase it with ! rebase --rebase-merges"))
    (let ((entries (map (lambda (line) (let ((f (string-split line (string (integer->char 31)))))
                                        (list "pick" (car f) (cadr f) (string-join (cddr f) " "))))
                        (nonempty-lines (run-in repo (list "log" "--reverse" "--format=%H%x1f%h%x1f%s" range "--"))))))
      (unless (and (pair? entries) (string=? sha (cadr (car entries))))
        (error "Select a commit on the current branch to rebase it"))
      (list base entries basis))))

(define (octal-escape text)
  (call-with-output-string
    (lambda (p)
      (let ((bytes (string->utf8 text)))
        (do ((i 0 (+ i 1))) ((= i (bytevector-length bytes)))
          (let ((digits (number->string (bytevector-u8-ref bytes i) 8)))
            (display "\\0" p)
            (display (make-string (- 3 (string-length digits)) #\0) p)
            (display digits p)))))))

(define (todo-text entries)
  (apply string-append
         (map (lambda (e)
                (let ((action (car e)) (sha (cadr e)))
                  (if (and (string=? action "reword") (> (length e) 4))
                      ;; The new message, given without an editor: octal escapes
                      ;; keep it out of the shell's grammar.
                      (string-append "pick " sha "\nexec printf '%b' '" (octal-escape (list-ref e 4))
                                     "' | git commit --amend --only --allow-empty --no-verify -q -F -\n")
                      (string-append (if (string=? action "reword") "pick" action) " " sha "\n"))))
              entries)))

(define (run-rebase-todo! s repo base entries basis done)
  (when (and (pair? entries) (member (car (car entries)) '("squash" "fixup")))
    (error "The oldest commit has nothing to squash into"))
  (git-command! s repo (append '("rebase" "-i" "--autostash") (if base (list base) '("--root")))
                "Interactive rebase" #:input (todo-text entries) #:after done
                #:check (lambda ()
                          (unless (equal? basis (git-rebase-basis repo))
                            (error "Branch or HEAD changed; make a new rebase plan")))
                ;; Check again when Git starts the sequence editor, after any
                ;; asynchronous evidence reads and before replacing its todo.
                #:env (list "GIT_EDITOR=true" "GIT_TERMINAL_PROMPT=0"
                            (string-append "TECHNE_REBASE_HEAD=" (cdr basis))
                            (string-append "TECHNE_REBASE_BRANCH=" (or (car basis) ""))
                            (string-append "GIT_SEQUENCE_EDITOR=test \"$(git rev-parse --verify HEAD)\" = \"$TECHNE_REBASE_HEAD\""
                                           " && test \"$(git symbolic-ref --quiet HEAD)\" = \"$TECHNE_REBASE_BRANCH\" && cat >"))))

(define (render-todo! b)
  (let* ((st (buffer-state b)) (entries (hash-table-ref st 'entries)) (repo (hash-table-ref st 'repo)))
    (hash-table-set! st 'rows
      (present! (buffer-document b)
        (append (list (row (list (list (string-append "Rebase " (number->string (length entries)) " commits, oldest first") 'heading)) #:key 'head))
                (hint-rows "p pick · r reword · e edit · s squash · f fixup · d drop · M-p/M-n move · RET show · C-c C-c run · C-c C-k cancel" 'hints)
                (map (lambda (e i)
                       (let ((face (cond ((string=? (car e) "drop") 'error) ((member (car e) '("squash" "fixup")) 'warning)
                                         ((string=? (car e) "pick") 'keyword) (else 'success))))
                         (row (list (list (pad (car e) 8) face) (list (caddr e) 'vc.hash) " "
                                    (if (string=? (car e) "drop") (list (label (cadddr e)) 'shadow) (label (if (> (length e) 4) (list-ref e 4) (cadddr e)))))
                              #:key (list 'todo (cadr e)) #:target (target 'vc-git-commit (list repo (cadr e))))))
                     entries (iota (length entries))))))))

(define-command (vc-git-rebase-interactive s n)
  "Rewrite the commit at point and the commits after it, as planned.
The plan is edited in a buffer of its own, then \\[vc-todo-finish] runs it."
  (with-commit s "Rebase interactively from commit: "
    (lambda (sha)
      (let ((repo (current-git-repo s)) (origin (session-buffer s)))
        (request! (make-request-slot) (lambda () (git-rebase-plan repo sha))
                  (lambda (plan)
                    (let* ((name (string-append "*vc-rebase " (cadr repo) "*"))
                           (b (make-generated-buffer! name (make-presentation) 'vc-rebase-todo-mode #:state (make-hash-table)))
                           (st (buffer-state b)))
                      (hash-table-set! st 'repo repo)
                      (hash-table-set! st 'base (car plan))
                      (hash-table-set! st 'entries (cadr plan))
                      (hash-table-set! st 'basis (caddr plan))
                      (hash-table-set! st 'origin origin)
                      (render-todo! b)
                      (show-buffer! s b)
                      (listing-goto! s b (row-key-string (list 'todo (cadr (car (cadr plan))))))
                      (message! s "Set each commit's action, then C-c C-c runs the rebase")))
                  #:fail (lambda (e) (message! s (error-text e))))))))

(define (todo-index s)
  (let* ((b (session-buffer s)) (t (target-at (doc s) (point s))) (entries (hash-table-ref (buffer-state b) 'entries)))
    (or (and t (list-index (lambda (e) (string=? (cadr e) (cadr (target-value t)))) entries))
        (error "Move to a commit of the plan"))))

(define (set-todo! s f)
  (let* ((b (session-buffer s)) (st (buffer-state b)) (i (todo-index s)) (entries (hash-table-ref st 'entries)))
    (hash-table-set! st 'entries (f entries i))
    (render-todo! b)))

(define (set-action! s action)
  (set-todo! s (lambda (entries i)
                 (map (lambda (e j) (if (= i j) (cons action (take (cdr e) 3)) e)) entries (iota (length entries)))))
  (step-item! s 1))

(define-command (vc-todo-pick s n) "Keep the commit as it is." (set-action! s "pick"))
(define-command (vc-todo-edit s n) "Stop at the commit to change it." (set-action! s "edit"))
(define-command (vc-todo-squash s n) "Meld the commit into the one before, keeping both messages." (set-action! s "squash"))
(define-command (vc-todo-fixup s n) "Meld the commit into the one before, keeping its message only." (set-action! s "fixup"))
(define-command (vc-todo-drop s n) "Leave the commit out." (set-action! s "drop"))

(define-command (vc-todo-reword s n)
  "Give the commit a new message."
  (let* ((b (session-buffer s)) (i (todo-index s)) (e (list-ref (hash-table-ref (buffer-state b) 'entries) i)))
    (read-name-initial s "New message: " (if (> (length e) 4) (list-ref e 4) (cadddr e))
      (lambda (message)
        (let ((st (buffer-state b)))
          (hash-table-set! st 'entries (map (lambda (x j) (if (= i j) (list "reword" (cadr x) (caddr x) (cadddr x) message) x))
                                            (hash-table-ref st 'entries) (iota (length (hash-table-ref st 'entries)))))
          (render-todo! b))))))

(define (move-todo! s delta)
  (let ((key #f))
    (set-todo! s (lambda (entries i)
                   (let ((j (+ i delta)))
                     (if (or (< j 0) (>= j (length entries))) entries
                         (let ((v (list->vector entries)))
                           (let ((x (vector-ref v i))) (vector-set! v i (vector-ref v j)) (vector-set! v j x)
                             (set! key (cadr x)))
                           (vector->list v))))))
    (when key (listing-goto! s (session-buffer s) (row-key-string (list 'todo key))))))

(define-command (vc-todo-up s n) "Move the commit earlier." (move-todo! s -1))
(define-command (vc-todo-down s n) "Move the commit later." (move-todo! s 1))

(define-command (vc-todo-finish s n)
  "Run the rebase as planned."
  (let* ((b (session-buffer s)) (st (buffer-state b)) (origin (hash-table-ref st 'origin)))
    (run-rebase-todo! s (hash-table-ref st 'repo) (hash-table-ref st 'base) (hash-table-ref st 'entries)
                      (hash-table-ref st 'basis)
                      (lambda ()
                        (when (eq? (session-buffer s) b) (show-buffer! s origin))
                        (drop-buffer! s b)))))

(define-command (vc-todo-cancel s n)
  "Leave the plan without rebasing."
  (let* ((b (session-buffer s)) (origin (hash-table-ref (buffer-state b) 'origin)))
    (show-buffer! s origin)
    (drop-buffer! s b)
    (message! s "Rebase cancelled; nothing changed")))

(define-command (vc-todo-help s n)
  "Show the keys of the rebase plan."
  (message! s "p pick · r reword · e edit · s squash · f fixup · d drop · M-p/M-n move · C-c C-c run · C-c C-k cancel"))

;;; Forge menu

(define-command (vc-forge-menu s n)
  "Show the forge menu: pull requests on GitHub, read only."
  (vc-transient! s
    '("Forge · GitHub, read only"
      ("Pull requests" (suffix "l" "List open pull requests" vc-forge) (suffix "N" "List open pull requests" vc-forge)
                       (suffix "b" "Of this branch or bookmark" vc-forge-local-topic)))))

;;; Jujutsu's remotes, operations and evolution.

(define-command (vc-jj-fetch-default s n)
  "Fetch from the default remotes of the Jujutsu workspace."
  (let ((repo (current-jj-repo s)))
    (request! (make-request-slot) (lambda () (jj-operation-id repo))
              (lambda (before) (jj-write! s repo before '("--ignore-working-copy" "git" "fetch")))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-fetch-all s n)
  "Fetch from every remote of the Jujutsu workspace."
  (let ((repo (current-jj-repo s)))
    (request! (make-request-slot) (lambda () (jj-operation-id repo))
              (lambda (before) (jj-write! s repo before '("--ignore-working-copy" "git" "fetch" "--all-remotes")))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-fetch-menu s n)
  "Show the Jujutsu fetch menu."
  (vc-transient! s
    '("Fetch"
      ("Fetch from" (suffix "f" "Default remotes" vc-jj-fetch-default) (suffix "a" "All remotes" vc-jj-fetch-all)
                    (suffix "e" "A remote read" vc-jj-fetch)))))

;; Publish one reviewed bookmark at a time. Generated and bulk pushes cannot
;; use the single-destination recovery record without first expanding a plan.
(define-command (vc-jj-push-menu s n)
  "Show the Jujutsu push menu."
  (vc-transient! s
    '("Push"
      ("Arguments" (switch "-n" "Only say what would be pushed" "--dry-run"))
      ("Push" (suffix "p" "A bookmark of the change at point" vc-jj-publish)))))

(define (jj-move! s verb)
  (let ((repo (current-jj-repo s)))
    (request! (make-request-slot) (lambda () (jj-operation-id repo))
              (lambda (before) (jj-write! s repo before (list verb)))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-prev s n)
  "Move the working copy to the parent change, as jj prev."
  (jj-move! s "prev"))

(define-command (vc-jj-next s n)
  "Move the working copy to the child change, as jj next."
  (jj-move! s "next"))

(define-command (vc-jj-operations-menu s n)
  "Show the operations menu: the operation log, undo and redo."
  (vc-transient! s
    '("Operations"
      ("Operations" (suffix "l" "Operation log" vc-jj-operations) (suffix "u" "Undo the last" vc-jj-undo)
                    (suffix "r" "Redo" vc-jj-redo)))))

(define-command (vc-jj-evolog s n)
  "Show how the change at point evolved.
That is each commit it was, and the operation that made it."
  (let* ((repo (current-jj-repo s)) (commit (or (jj-change-at s) (error "Move to a change first"))) (origin (session-buffer s)))
    (request! (make-request-slot)
              (lambda ()
                (map (lambda (line) (string-split line "\t"))
                     (nonempty-lines
                      (jj-read repo (list "evolog" "--no-graph" "-r" commit "-T"
                                          (string-append "commit.commit_id() ++ \"\\t\" ++ commit.change_id().shortest(8) ++ \"\\t\""
                                                         " ++ commit.committer().timestamp().ago() ++ \"\\t\""
                                                         " ++ if(operation, operation.description().first_line(), \"\") ++ \"\\t\""
                                                         " ++ commit.description().first_line() ++ \"\\n\""))))))
              (lambda (entries)
                (show-file-records! s origin repo (string-append "change " (substring commit 0 8)) "Evolution"
                  (map (lambda (e)
                         (row (list (list (substring (car e) 0 12) 'vc.commit-id) "  " (list (pad (list-ref e 2) 16) 'vc.author)
                                    (list (pad (label (list-ref e 3)) 36) 'shadow)
                                    (if (string=? (string-join (drop e 4) "\t") "") (list "(no description)" 'shadow)
                                        (label (string-join (drop e 4) "\t"))))
                              #:key (car e) #:target (target 'vc-reviewed (list repo (car e)))))
                       entries)
))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-dispatch s n)
  "Show every Jujutsu command, by key."
  (vc-transient! s
    '("Jujutsu"
      ("Change at point" (suffix "d" "Describe" vc-jj-describe) (suffix "c" "Commit the working copy" vc-jj-commit)
                         (suffix "e" "Edit" vc-jj-edit) (suffix "o" "New…" vc-jj-new-menu) (suffix "O" "New on point" vc-jj-new)
                         (suffix "x" "Abandon" vc-jj-abandon) (suffix "y" "Duplicate…" vc-jj-duplicate-menu)
                         (suffix "V" "Revert…" vc-jj-revert-menu))
      ("Rewrite" (suffix "s" "Squash…" vc-jj-squash-menu) (suffix "S" "Split…" vc-jj-split-menu)
                 (suffix "R" "Restore (discard)" vc-jj-restore) (suffix "r" "Rebase…" vc-jj-rebase-menu)
                 (suffix "A" "Absorb into ancestors" vc-jj-absorb) (suffix "C" "Resolve a conflict" vc-jj-conflicts))
      ("Repository" (suffix "b" "Bookmarks…" vc-jj-bookmark-menu) (suffix "f" "Fetch…" vc-jj-fetch-menu)
                    (suffix "P" "Push…" vc-jj-push-menu) (suffix "u" "Undo" vc-jj-undo) (suffix "U" "Redo" vc-jj-redo)
                    (suffix "X" "Operations…" vc-jj-operations-menu) (suffix "N" "Forge…" vc-forge-menu))
      ("View" (suffix "g" "Refresh" vc-status-refresh) (suffix "l" "Revsets…" vc-jj-log-menu)
              (suffix "/" "Revset" vc-jj-filter) (suffix "v" "Evolution" vc-jj-evolog)
              (suffix "TAB" "Fold or show" vc-toggle-section) (suffix "=" "Patch at point" vc-diff-at-point))
      ("Marks and tools" (suffix "m" "Mark or unmark" vc-jj-mark) (suffix "M" "Unmark all" vc-jj-unmark-all)
                         (suffix "$" "Process log" vc-process-log) (suffix "!" "Run…" vc-run-menu)
                         (suffix "q" "Quit" quit-window)))))

(define-command (vc-find-change s n)
  "Choose a changed file of this buffer's repository.
\\[minibuffer-accept] opens it, \\[minibuffer-act] offers what can be
done with it."
  (let ((dir (default-directory s)))
    (request! %open-slot
              (lambda () (changes (repository dir)))
              (lambda (files)
                (completing-read s "Changed file: "
                                 (map (lambda (t)
                                        (let* ((v (target-value t)) (side (cadddr v))
                                               (section (assq side %git-sections)))
                                          (candidate (label (cadr v)) #:annotation (if section (cdr section) "jj recorded snapshot") #:target t)))
                                      files)))
              #:fail (lambda (e) (message! s (error-text e))))))

;; Refresh the status buffers by themselves, while this generation lives.
;; A buffer still waiting for its last refresh is left to finish it: a
;; tool slower than the interval would else be cancelled every time.
(spawn (lambda ()
         (let loop ()
           (let ((ms (option #f 'vc-refresh-interval)))
             (sleep (or ms 1000))
             (when ms
               (for-each refresh!
                         (filter (lambda (b)
                                   (let ((st (buffer-state b)))
                                     (and (not (remote-path? (cadr (hash-table-ref st 'repo))))
                                          (not (request-pending? (hash-table-ref st 'slot))))))
                                 (status-buffers))))
             (loop)))))

;; A new generation takes over the status buffers shown: their requests in
;; flight were the previous generation's, cancelled with it.
(for-each (lambda (b) (hash-table-set! (buffer-state b) 'slot (make-request-slot)) (refresh! b)) (status-buffers))

(register-mode-line-segment! 'vc-keys
  (lambda (b)
    (case (buffer-mode b)
      ((vc-git-status-mode) "? menu  ·  TAB fold  ·  s stage  ·  c commit")
      ((vc-jj-status-mode) (let ((marks (or (hash-table-ref/default (buffer-state b) 'marks #f) '())))
                             (if (pair? marks)
                                 (string-append (number->string (length marks)) " marked  ·  M unmark")
                                 "? menu  ·  TAB fold  ·  u undo")))
      ((vc-log-mode) "RET open  ·  SPC preview  ·  ? actions")
      ((vc-refs-mode) "RET log  ·  b branch  ·  k delete")
      ((vc-rebase-todo-mode) "C-c C-c run  ·  C-c C-k cancel")
      ((vc-process-mode) "q quit")
      ((vc-history-mode) "RET patch  ·  q status")
      ((vc-file-history-mode) "RET file patch  ·  n/p revision  ·  q file")
      ((vc-forge-mode) "RET files  ·  [/] page  ·  q status")
      ((vc-review-mode) "n/p item  ·  d discuss  ·  C checks  ·  q back")
      ((vc-operations-mode) "? keys  ·  RET diff")
      ((vc-jj-files-mode) "? commands  ·  n/p file  ·  q graph")
      ((vc-commit-mode) "C-c C-c save message  ·  C-c C-k keep draft")
      (else #f))))

;; Resolve the path against the checkout on the same endpoint as the file.
(define (with-vc-file s compute deliver)
  (let* ((origin (session-buffer s)) (name (document-path (doc s))) (dir (default-directory s)))
    (unless name (error "Visit a version-controlled file first"))
    (request! %open-slot
      (lambda ()
        (let* ((repo (repository dir)) (root (normal-directory (location-path (cadr repo))))
               (file (location-path name)))
          (unless (and (string-prefix? root file) (> (string-length file) (string-length root)))
            (error "The file is outside this repository root"))
          (let ((path (substring file (string-length root))))
            (list repo path (compute repo path)))))
      (lambda (result)
        (when (eq? origin (session-buffer s))
          (deliver origin (car result) (cadr result) (caddr result))))
      #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-file-diff s n)
  "Inspect this file's staged or unstaged Git patch, or its jj patch."
  (with-vc-file s
    (lambda (repo path)
      (if (eq? (car repo) 'jj)
          (let ((id (chomp (jj-read repo '("log" "--no-graph" "-r" "@" "-T" "commit_id")))))
            (list (target 'vc-jj-file (list repo id path (list (exact-jj-file path)) #f))))
          (filter (lambda (t) (let ((v (target-value t))) (or (equal? path (cadr v)) (equal? path (list-ref v 4)))))
                  (changes repo))))
    (lambda (origin repo path targets)
      (cond ((null? targets) (message! s "No on-disk changes to this file"))
            ((null? (cdr targets)) (show-target-diff! s (car targets)))
            (else (completing-read s (string-append "Compare " (label path) ": ")
                    (map (lambda (t) (candidate (comparison t) #:target t)) targets)
                    #:accept (lambda (s c) (show-target-diff! s (candidate-target c)))))))))

(define-mode vc-file-history-mode
  "Browse history or line annotations for a version-controlled file."
  #:parent 'special-mode
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("RET" vc-file-revision) ("=" vc-file-revision) ("n" vc-next-item) ("p" vc-previous-item) ("q" vc-file-history-return))
  #:normal '(("RET" vc-file-revision) ("=" vc-file-revision) ("n" vc-next-item) ("p" vc-previous-item) ("q" vc-file-history-return)))

(define-command (vc-file-history-return s n)
  "Return to the original file buffer."
  (show-buffer! s (hash-table-ref (buffer-state (session-buffer s)) 'origin)))

(define-command (vc-file-revision s n)
  "Show this file's patch in the revision at point."
  (let ((t (target-at (doc s) (point s))))
    (if (and t (memq (target-kind t) '(vc-file-commit vc-reviewed))) (show-target-diff! s t)
        (error "No committed revision at point"))))

(define (show-file-records! s origin repo path title rows)
  (let* ((name (string-append "*" title " " (location-at (cadr repo) (string-append (normal-directory (location-path (cadr repo))) path)) "*"))
         (b (or (buffer-named name)
                (make-generated-buffer! name (make-presentation) 'vc-file-history-mode #:state (make-hash-table))))
         (st (buffer-state b)))
    (hash-table-set! st 'origin origin)
    (hash-table-set! st 'rows
      (present! (buffer-document b)
        (append (list (row (list (list (string-append title " · " (label path)) 'heading)) #:key 'heading)
                      (row (list (list "Recorded revisions · n/p move · RET file patch · q back" 'shadow)) #:key 'keys)) rows)))
    (show-buffer! s b)))

(define-command (vc-file-history s n)
  "List the recent recorded history of this path in Git or Jujutsu."
  (with-vc-file s
    (lambda (repo path)
      (nonempty-lines
        (if (eq? (car repo) 'jj)
            (jj-read repo (list "log" "--no-graph" "-n" "41" "-r"
                                (string-append "ancestors(@) & files(" (exact-jj-file path) ")")
                                "-T" "commit_id ++ \"\\t\" ++ description.first_line() ++ \"\\n\""))
            (run-in repo (list "--no-lazy-fetch" "--literal-pathspecs" "log" "-41" "--format=%H%x09%s" "--" path)))))
    (lambda (origin repo path lines)
      (show-file-records! s origin repo path "File history"
        (append (map (lambda (line)
                       (let* ((fields (string-split line "\t")) (sha (car fields)))
                         (row (list (list (substring sha 0 12) 'keyword) "  " (label (string-join (cdr fields) "\t")))
                              #:key sha #:target (target 'vc-file-commit (list repo sha path)))))
                     (take lines (min 40 (length lines))))
                (cond ((null? lines) (list (row "No recorded commits for this path" #:key 'empty)))
                      ((> (length lines) 40) (list (row "Showing the latest 40 commits for this path" #:key 'limit)))
                      (else '())))))))

(define-command (vc-file-annotate s n)
  "Annotate the Git file's saved lines with their commits."
  (with-vc-file s
    (lambda (repo path)
      (unless (eq? (car repo) 'git) (error "Line annotation is currently available for Git files"))
      (nonempty-lines (run-in repo (list "--no-lazy-fetch" "--literal-pathspecs" "blame" "--root" "-l" "--date=short" "--" path))))
    (lambda (origin repo path lines)
      (show-file-records! s origin repo path "Git annotate"
        (map (lambda (line i)
               (let* ((end (string-index line #\space)) (sha (and end (substring line 0 end)))
                      (committed? (and sha (review-sha? sha) (not (string-prefix? "000000000000" sha)))))
                 (row (list (list (if committed? (substring sha 0 12) "uncommitted ") 'keyword) " "
                            (if end (label (substring line (+ 1 end))) (label line)))
                      #:key i #:target (and committed? (target 'vc-file-commit (list repo sha path))))))
             lines (iota (length lines)))))))

(add-hook! 'document-saved 'vc
  (lambda (s d)
    (let ((path (document-path d)))
      (when (and path (option #f 'vc-refresh-on-save))
        (for-each (lambda (b)
                    (let* ((st (buffer-state b)) (repo (hash-table-ref st 'repo)))
                      (when (and (string-prefix? (normal-directory (cadr repo)) path)
                                 (any (lambda (s) (any (lambda (v) (document=? (view-document v) (buffer-document b))) (session-panes s)))
                                      (attached-sessions)))
                        (refresh! b #:snapshot (and (eq? (car repo) 'jj)
                                                    (not (hash-table-ref/default (vc-recovery-state repo) 'unresolved #f)))))))
                  (status-buffers))))))

(define (file-index! s stage?)
  (with-vc-file s
    (lambda (repo path)
      (unless (eq? (car repo) 'git) (error "Jujutsu records the file itself; g in its status"))
      (run-write! repo (if stage? (list "--literal-pathspecs" "add" "--" path) (list "--literal-pathspecs" "reset" "-q" "--" path))
                  (if stage? "Stage file" "Unstage file")
                  #:check (and stage? (lambda ()
                                        (when (conflicted-path? repo path)
                                          (check-saved-git-resolution! repo path
                                            (absolute-path (string-append (normal-directory (cadr repo)) path))))))))
    (lambda (origin repo path _)
      (message! s (string-append (if stage? "Staged " "Unstaged ") (label path)))
      (refresh-repository! repo))))

(define-command (vc-file-stage s n)
  "Stage this buffer's file in its Git index."
  (file-index! s #t))

(define-command (vc-file-unstage s n)
  "Unstage this buffer's file from its Git index."
  (file-index! s #f))
