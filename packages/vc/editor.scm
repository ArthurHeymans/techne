;;; Version control status: Git's index and working tree, or Jujutsu's
;;; recorded change graph. Rows carry typed targets for files, changes and
;;; sections. M-x vc-status opens the repository of the focused buffer.
;;;
;;; It is a package against (techne editor) like any extension, and the
;;; vertical slice of the architecture review (EDITOR.md, section 1):
;;;
;;; - its rows come from a process, in the background, a newer refresh
;;;   cancelling an older one (request slots); the view updates in place
;;;   and the caret stays on its file's row, keyed by path;
;;; - refresh is explicit by default. Optional local polling and pending
;;;   requests belong to the package; its next generation takes over the
;;;   open status buffers, whose state is plain data;
;;; - a vc-file target carries all its actions need (repository, tool,
;;;   path), so they work wherever the target comes from: the view, or the
;;;   minibuffer (M-x vc-find-change, then C-;), the view not even shown.

(import (techne editor) (techne crypto))
;; Rendering and repository helpers, loaded only on first use.
(require "state.scm")
(require "conflict-blocks.scm")
(require "jj-hunks.scm")
(require "evidence.scm")
(require "transient.scm")
(require "refine.scm")
(require "log-columns.scm")
(require "../../lisp/editor/views.scm")
(require "../../lisp/editor/session.scm")
(require "../../lisp/editor/help.scm")
(require "../../lisp/editor/windows.scm")

(define-face vc.section "A section's heading in a version control view." #:fg 'yellow #:weight 'bold)
(define-face vc.hash "A commit's abbreviated ID." #:fg 'overlay2)
(define-face vc.branch "A local branch or bookmark." #:fg 'sky #:weight 'bold)
(define-face vc.remote "A remote-tracking branch or bookmark." #:fg 'green)
(define-face vc.tag "A tag." #:fg 'yellow)
(define-face vc.file-status "How a file changed: modified, new file, deleted." #:fg 'peach)
(define-face vc.change-id "A Jujutsu change ID." #:fg 'mauve #:weight 'bold)
(define-face vc.commit-id "A Jujutsu commit ID." #:fg 'blue)
(define-face vc.working-copy "The Jujutsu working-copy change." #:fg 'green #:weight 'bold)
(define-face vc.marked "A change marked for the next command." #:fg 'base #:bg 'peach #:weight 'bold)
(define-face vc.source "A change an open menu would move or copy." #:fg 'base #:bg 'yellow #:weight 'bold)
(define-face vc.destination "Where an open menu would put changes." #:fg 'base #:bg 'green #:weight 'bold)
(define-face vc.hint "Keys suggested in a version control view." #:inherit 'shadow)
(define-face vc.graph "The lines of a history graph." #:fg 'overlay)
(define-face vc.author "Who made a commit, and when." #:fg 'overlay2)

;;; Repositories, through their tools: (tool root), TOOL `jj` or `git`.

;; Run PROGRAM with ARGS in the directory DIR, here or on another
;; machine; its output, or an error with what it said. Its streams are
;; read together: one read to its end first would leave the tool
;; waiting for ever once it filled the other.
;; SAID gets what a tool that succeeded wrote to its error stream: Git
;; and jj say there what a push or a rebase did.
(define (run dir program args #:input [input #f] #:exit [on-exit #f] #:accept-exit [accept-exit '(0)] #:env [env #f]
             #:said [said #f])
  (call-with-process-at dir (if env "env" program) (if env (append env (cons program args)) args)
                     (lambda (p)
                       (let* ((err (spawn (lambda () (process-read-all p 'stderr))))
                              (writer (spawn (lambda ()
                                               (when input (process-write p input))
                                               (process-close-input p))))
                              (out (process-read-all p 'stdout))
                              (err (task-join err))
                              (status (process-wait p)))
                         (when on-exit (on-exit status))
                         (if (memv status accept-exit)
                             (begin (task-join writer) (when said (said err)) out)
                             (error (string-append program ": " (string-trim err))))))))

;;; The process log, as Magit's: every write and what it said, per
;;; repository, newest last. $ shows it.

(define %process-log (make-hash-table))
(define %process-log-max 60)

(define (log-process! repo title args outcome output)
  (let* ((key (cadr repo)) (entries (hash-table-ref/default %process-log key '()))
         (entry (list title (cons (symbol->string (car repo)) args) outcome
                      (let ((text (string-trim output)))
                        (if (> (string-length text) 4000) (string-append (substring text 0 4000) "\n…") text)))))
    (hash-table-set! %process-log key
                     (let ((all (append entries (list entry))))
                       (if (> (length all) %process-log-max) (drop all (- (length all) %process-log-max)) all)))
    (let ((b (buffer-named (process-buffer-name repo))))
      (when b (render-process-log! b repo)))))

(define (process-buffer-name repo) (string-append "*vc-process " (cadr repo) "*"))

(define-mode vc-process-mode
  "The commands version control ran in a repository and what they said."
  #:parent 'special-mode
  #:keys '(("q" quit-window) ("g" vc-process-refresh))
  #:normal '(("q" quit-window)))

(define (render-process-log! b repo)
  (present! (buffer-document b)
    (append (list (row (list (list (string-append "Commands run in " (cadr repo)) 'heading)) #:key 'head)
                  (row (list (list "Newest last · q quit" 'vc.hint)) #:key 'keys))
            (let ((entries (hash-table-ref/default %process-log (cadr repo) '())))
              (if (null? entries) (list (row (list (list "No commands run yet" 'shadow)) #:key 'empty))
                  (append-map (lambda (e i)
                                (cons (row (list (list (if (eq? (caddr e) 'ok) "  ok  " " fail ") (if (eq? (caddr e) 'ok) 'success 'error))
                                                 (list (car e) 'heading) "  "
                                                 (list (label (string-join (cadr e) " ")) 'shadow))
                                           #:key (list 'run i))
                                      (map (lambda (line j) (row (string-append "      " (label line)) #:key (list 'out i j)))
                                           (if (string=? (cadddr e) "") '() (string-split (cadddr e) "\n"))
                                           (iota (length (if (string=? (cadddr e) "") '() (string-split (cadddr e) "\n")))))))
                              entries (iota (length entries))))))))

(define-command (vc-process-refresh s n)
  "Show the version control process log again."
  (let ((b (session-buffer s)))
    (render-process-log! b (buffer-state b))))

(define-command (vc-process-log s n)
  "Show the commands version control ran here, and what they said."
  (let* ((b (session-buffer s)) (st (and b (buffer-state b)))
         (repo (or (and (hash-table? st) (hash-table-ref/default st 'repo #f))
                   (error "Open version control status first")))
         (log (or (buffer-named (process-buffer-name repo))
                  (make-generated-buffer! (process-buffer-name repo) (make-presentation) 'vc-process-mode #:state repo))))
    (render-process-log! log repo)
    (pop-to-buffer! s log)
    (let ((d (buffer-document log))) (move! s (lambda (_) (document-length d))))))

(define (chomp s) (if (string-suffix? "\n" s) (substring s 0 (- (string-length s) 1)) s))

;; append-map over several lists at once.


;; The repository DIR is in: Jujutsu's when there is one, else Git's. Its
;; root is a location on the machine DIR is on; the tools run there, in
;; it, given paths there.
(define (repository dir)
  ;; Connected first: failing to is said as itself, not as no repository.
  (location-endpoint dir)
  (let ((at (lambda (root) (location-at dir (chomp root))))
        (here (location-path dir)))
    (or (guard (e (#t #f)) (list 'jj (at (run dir "jj" (list "-R" here "root" "--ignore-working-copy")))))
        (guard (e (#t #f)) (list 'git (at (run dir "git" (list "-C" here "rev-parse" "--show-toplevel")))))
        (error "Not in a repository" dir))))

;; Run the tool of REPO in its root with ARGS.
(define (run-in repo args #:input [input #f] #:exit [on-exit #f])
  (run (cadr repo) (symbol->string (car repo)) args #:input input #:exit on-exit))

(define (nonempty-lines text)
  (filter (lambda (s) (not (string=? s ""))) (string-split text "\n")))

(define (git-summary repo)
  (let* ((fields (string-split (run-in repo '("--no-optional-locks" "status" "--porcelain=v1" "-z" "--branch" "--untracked-files=all"))
                               (string (integer->char 0))))
         (header (car fields)))
    (cons (if (string-prefix? "## " header) (substring header 3 (string-length header)) "")
          (let loop ((rest (if (string-prefix? "## " header) (cdr fields) fields)) (out '()))
            (if (or (null? rest) (< (string-length (car rest)) 3))
                (reverse out)
                (let* ((line (car rest)) (xy (substring line 0 2))
                       (renamed (or (memv (string-ref xy 0) '(#\R #\C)) (memv (string-ref xy 1) '(#\R #\C))))
                       (tail (cdr rest)))
                  (loop (if (and renamed (pair? tail)) (cdr tail) tail)
                        (cons (list xy (substring line 3 (string-length line))
                                    (and renamed (pair? tail) (car tail))) out))))))))

;; Neither snapshot the working copy nor integrate concurrent operations.
(define (jj-read repo args)
  (run-in repo (append '("--ignore-working-copy" "--no-integrate-operation" "--color" "never") args)))

;; The revset `jj log` shows, the user's setting or jj's default. It has
;; every change of a stack: one hidden could be neither moved nor picked.
(define (jj-log-revset repo) (chomp (jj-read repo '("config" "get" "revsets.log"))))

(define %jj-limit 60)

;; Graph lines: (prefix commit change conflict empty wc immutable bookmarks
;; remote-bookmarks tags author when change-id divergent description), or
;; (prefix) alone for a line of the graph between changes.
(define (jj-graph repo revset #:limit [limit %jj-limit])
  (map (lambda (line) (string-split line "\t"))
       (nonempty-lines
        (jj-read repo (list "log" (string-append "--revisions=" revset) "-n" (number->string limit) "-T" %jj-row-template)))))

;; Each entry ends with a field ~, so that empty fields before it count.
(define (jj-entry? fields) (and (>= (length fields) 16) (string=? (last fields) "~")))
(define (jj-entry-commit f) (list-ref f 1))
;; The change ID as shown, short; and whole, which names the change.
(define (jj-entry-change f) (list-ref f 2))
(define (jj-entry-change-id f) (list-ref f 12))
(define (jj-entry-divergent? f) (string=? (list-ref f 13) "divergent"))
(define (jj-entry-description f) (let ((d (drop f 14))) (string-join (take d (- (length d) 1)) "\t")))

(define %git-sections '((conflict . "Conflicts") (untracked . "Untracked") (worktree . "Unstaged") (index . "Staged")))

(define (file-sides xy)
  (cond ((string=? xy "??") '(untracked))
        ((conflicted? xy) '(conflict))
        (else (append (if (char=? #\space (string-ref xy 1)) '() '(worktree))
                      (if (char=? #\space (string-ref xy 0)) '() '(index))))))

(define (git-file repo entry side)
  (let* ((xy (car entry)) (i (if (eq? side 'index) 0 1)))
    ;; A rename in the index doesn't make its source an unstaged path.
    (vc-file repo (cadr entry) (string-trim xy) #:side side
             #:old (and (memv (string-ref xy i) '(#\R #\C)) (caddr entry)))))

(define (changes repo)
  (if (eq? (car repo) 'jj)
      (map (lambda (line) (vc-file repo (substring line 2 (string-length line)) (substring line 0 1) #:side 'recorded))
           (nonempty-lines (jj-read repo '("diff" "--summary"))))
      (append-map (lambda (entry) (map (lambda (side) (git-file repo entry side)) (file-sides (car entry))))
                  (cdr (git-summary repo)))))

;; --absolute-git-dir is per worktree, not the common directory.
(define (git-in-progress repo)
  (let* ((root (cadr repo))
         (dir (chomp (run-in repo '("rev-parse" "--absolute-git-dir"))))
         (path (lambda (part) (location-at root (string-append dir "/" part))))
         (read-state (lambda (part)
                       (let ((p (path part)))
                         (if (remote-path? p)
                             (let ((bytes (node-file-read (location-endpoint p) (location-path p))))
                               (if bytes (chomp (utf8->string bytes)) ""))
                             (if (path-exists? p) (chomp (file->string p)) "")))))
         (rebase (spawn (lambda () (cond ((path-exists? (path "rebase-merge")) "rebase-merge")
                                         ((path-exists? (path "rebase-apply/rebasing")) "rebase-apply")
                                         (else #f)))))
         (merge (spawn (lambda () (read-state "MERGE_HEAD"))))
         (pick (spawn (lambda () (read-state "CHERRY_PICK_HEAD"))))
         (revert (spawn (lambda () (read-state "REVERT_HEAD"))))
         (rebase-dir (task-join rebase)) (merge-heads (task-join merge))
         (picked (task-join pick)) (reverted (task-join revert))
         ;; The steps done and still to do, without the todo's comments.
         (steps (lambda (part)
                  (filter (lambda (line) (not (string-prefix? "#" line)))
                          (nonempty-lines (read-state (string-append rebase-dir "/" part)))))))
    (cond (rebase-dir
           (let ((branch (read-state (string-append rebase-dir "/head-name")))
                 (onto (read-state (string-append rebase-dir "/onto"))))
             (list 'rebase (if (string-prefix? "refs/heads/" branch) (substring branch 11) branch) onto
                   (if (string=? rebase-dir "rebase-merge") (steps "done") '())
                   (if (string=? rebase-dir "rebase-merge") (steps "git-rebase-todo") '()))))
          ((not (string=? merge-heads "")) (cons 'merge (nonempty-lines merge-heads)))
          ((not (string=? picked "")) (list 'cherry-pick picked))
          ((not (string=? reverted "")) (list 'revert reverted))
          (else '()))))

(define (optional thunk)
  (guard (e ((not (cancelled-condition? e)) #f)) (thunk)))

;; Commits of RANGE, newest first: (sha short refs subject author when).
(define (git-commits repo range limit #:extra [extra '()])
  (map (lambda (line) (string-split line (string (integer->char 31))))
       (nonempty-lines
        (run-in repo (append (list "--no-optional-locks" "log" (string-append "--max-count=" (number->string limit))
                                   "--decorate=full" "--format=%H%x1f%h%x1f%D%x1f%s%x1f%an%x1f%ar")
                             extra (list range "--"))))))

(define (git-workspace repo)
  (let* ((later (lambda (thunk) (spawn (lambda () (optional thunk)))))
         (summary (spawn (lambda () (git-summary repo))))
         (operation (spawn (lambda () (git-in-progress repo))))
         (head (later (lambda () (optional-git-ref repo '("log" "-1" "--format=%h%x09%s" "--")))))
         (upstream (later (lambda () (optional-git-ref repo '("rev-parse" "--abbrev-ref" "--symbolic-full-name" "@{upstream}")))))
         (upstream-head (later (lambda () (optional-git-ref repo '("log" "-1" "--format=%h%x09%s" "@{upstream}" "--")))))
         (unpulled (later (lambda () (git-commits repo "HEAD..@{upstream}" 50))))
         (unpushed (later (lambda () (git-commits repo "@{upstream}..HEAD" 50))))
         (recent (later (lambda () (git-commits repo "HEAD" 10))))
         (stashes (later (lambda () (git-stashes repo))))
         (tag (later (lambda () (optional-git-ref repo '("describe" "--tags" "--abbrev=0" "HEAD")))))
         (push (later (lambda () (optional-git-ref repo '("rev-parse" "--abbrev-ref" "--symbolic-full-name" "@{push}"))))))
    (list (cons 'summary (task-join summary)) (cons 'operation (task-join operation)) (cons 'head-commit (task-join head))
          (cons 'upstream (task-join upstream)) (cons 'upstream-head (task-join upstream-head))
          (cons 'unpulled (or (task-join unpulled) '())) (cons 'unpushed (or (task-join unpushed) '()))
          (cons 'recent (or (task-join recent) '())) (cons 'stashes (or (task-join stashes) '()))
          (cons 'tag (task-join tag)) (cons 'push (task-join push)))))

;; The working-copy change and its parents, as graph rows are.
(define %jj-row-template
  (string-append
   "\"\\t\" ++ commit_id ++ \"\\t\" ++ change_id.shortest(8) ++ \"\\t\" ++ if(conflict, \"!\", \"\")"
   " ++ \"\\t\" ++ if(empty, \"empty\", \"\") ++ \"\\t\" ++ if(current_working_copy, \"@\", \"\")"
   " ++ \"\\t\" ++ if(immutable, \"immutable\", \"\")"
   " ++ \"\\t\" ++ local_bookmarks.map(|b| b.name()).join(\" \") ++ \"\\t\" ++ remote_bookmarks.map(|b| b.name() ++ \"@\" ++ b.remote()).join(\" \")"
   " ++ \"\\t\" ++ tags.map(|t| t.name()).join(\" \")"
   " ++ \"\\t\" ++ author.name() ++ \"\\t\" ++ committer.timestamp().ago()"
   " ++ \"\\t\" ++ change_id ++ \"\\t\" ++ if(divergent, \"divergent\", \"\")"
   " ++ \"\\t\" ++ description.first_line() ++ \"\\t~\\n\""))

(define (jj-workspace repo revset #:limit [limit %jj-limit])
  (let* ((revset (or revset (jj-log-revset repo)))
         (graph (spawn (lambda () (jj-graph repo revset #:limit limit))))
         (files (spawn (lambda () (jj-file-entries repo "@"))))
         (info (spawn (lambda ()
                        (map (lambda (line) (string-split line "\t"))
                             (nonempty-lines (jj-read repo (list "log" "--no-graph" "-r" "@ | parents(@)" "-T" %jj-row-template)))))))
         (conflicts (spawn (lambda ()
                             (optional (lambda ()
                                         (nonempty-lines
                                          (jj-read repo (list "log" "--no-graph" "-r" "@" "-T"
                                                              "conflicted_files.map(|f| f.path() ++ \"\\n\").join(\"\")")))))))))
    (list (cons 'summary (task-join graph)) (cons 'operation '()) (cons 'head-commit #f) (cons 'shown-revset revset)
          (cons 'wc-files (task-join files)) (cons 'wc-info (task-join info))
          (cons 'wc-conflicts (or (task-join conflicts) '())))))

(define (workspace repo #:revset [revset #f])
  (if (eq? (car repo) 'jj) (jj-workspace repo revset) (git-workspace repo)))

(define (diff repo path side old)
  (if (eq? (car repo) 'jj)
      (jj-read repo (if (eq? side 'revision) (list "diff" "--git" "-r" path) (list "diff" "--git" "--" path)))
      (if (eq? side 'untracked)
          (run (cadr repo) "git" (list "--no-optional-locks" "diff" "--no-color" "--no-ext-diff" "--no-textconv"
                                       "--no-index" "--" "/dev/null" path)
               #:accept-exit '(0 1))
          (run-in repo (append '("--no-optional-locks" "--literal-pathspecs" "-c" "diff.suppressBlankEmpty=false"
                                  "diff" "--no-color" "--no-ext-diff" "--no-textconv" "--src-prefix=a/" "--dst-prefix=b/")
                               (case side ((index) '("--cached")) ((worktree conflict) '()) (else '("HEAD")))
                               (if old (list "--" old path) (list "--" path)))))))

;; Treat a missing completion as uncertainty, not a retry request.
(define (write-evidence repo)
  (if (eq? (car repo) 'jj)
      (string-append "jj operation " (jj-operation-id repo))
      (let* ((head (chomp (run-in repo '("rev-parse" "--revs-only" "HEAD"))))
             (branch (optional-git-ref repo '("symbolic-ref" "--quiet" "HEAD")))
             (entries (run-in repo '("--no-optional-locks" "ls-files" "--stage" "-z"))))
        (string-append "Git HEAD " (if (string=? head "") "(unborn)" head)
                       " (" (or branch "detached") "); index entries SHA-256 " (hex-encode (sha-256 entries))))))

;; Git-backed jj exposes its Git directory through its own CLI, including
;; for a non-colocated or linked workspace. Only inspect it through Git.
(define (push-git repo args)
  (let ((prefix (if (eq? (car repo) 'jj)
                    (list "--git-dir" (chomp (jj-read repo '("git" "root")))) '())))
    (run (cadr repo) "git" (append prefix args))))

;; Resolve the effective push URL (not the fetch URL). Never display or
;; persist the URL: it can contain credentials.
(define (single-push-url repo remote)
  (let ((urls (guard (e ((not (cancelled-condition? e)) '()))
                (nonempty-lines (push-git repo (list "remote" "get-url" "--push" "--all" "--" remote))))))
    (unless (= (length urls) 1) (error "Expected exactly one configured Git push URL"))
    (car urls)))

(define (push-url-id url) (hex-encode (sha-256 url)))

(define (reviewed-push-url repo destination)
  (and (= (length destination) 4)
       (let ((url (single-push-url repo (cadr destination))))
         (and (string=? (cadddr destination) (push-url-id url)) url))))

(define (ensure-push-destination repo destination)
  (unless (or (null? destination) (reviewed-push-url repo destination))
    (error "Git push destination changed; reopen the push confirmation")))

(define (write-observation repo destination)
  (let ((state (write-evidence repo)))
    (if (null? destination) state
        (let* ((source (car destination)) (remote (cadr destination)) (ref (caddr destination))
               (observed
                (guard (e ((not (cancelled-condition? e)) "unavailable"))
                  (let ((url (reviewed-push-url repo destination)))
                    (cond ((not url) "unavailable (push destination changed or was not recorded)")
                          ((not (string=? url (chomp (push-git repo (list "ls-remote" "--get-url" "--" url)))))
                           "unavailable (fetch URL rewriting would change the push endpoint)")
                          (else
                           (let ((match (find (lambda (pair) (and (= (length pair) 2) (string=? (cadr pair) ref)))
                                              (map (lambda (line) (string-split line "\t"))
                                                   (nonempty-lines (push-git repo (list "ls-remote" "--refs" "--" url ref)))))))
                             (if match (car match) "missing"))))))))
          (string-append "Push " source " → " (label remote) ":" (label ref) "; observed tip " observed
                         (if (string=? source observed) " (matches requested commit)" "") "; " state)))))

;; No tool may wait for an editor here: messages and plans are given. Git
;; keeps the message it has; jj, which only asks when it needs one, fails.
(define %no-editor-env '("GIT_EDITOR=true" "GIT_SEQUENCE_EDITOR=true" "GIT_TERMINAL_PROMPT=0" "JJ_EDITOR=false"))

(define (run-write! repo args title #:input [input #f] #:destination [destination '()] #:env [env %no-editor-env]
                    #:check [check #f] #:program [program (symbol->string (car repo))] #:said [said #f])
  (guard (e ((not (cancelled-condition? e))
             (log-process! repo title args 'fail (error-text e))
             (raise e)))
    (let* ((err "")
           (out (call-with-vc-write-lease repo
                  (lambda () (run-write-1! repo program args title input destination env check
                                           (lambda (text) (set! err text)))))))
      (log-process! repo title args 'ok (string-append (if (string? out) out "") err))
      (when said (said err))
      out)))

(define (run-write-1! repo program args title input destination env check said)
  (let ((st (vc-recovery-state repo)))
    (when (hash-table-ref/default st 'unresolved #f)
      (error "A remote write is unresolved; use C-x v ! before trying again"))
    (if (and (not (remote-path? (cadr repo))) (null? destination))
        (begin (when check (check))
               (run (cadr repo) program args #:input input #:env env #:said said))
        (let* ((before (write-observation repo destination))
               (attempt (begin (when check (check))
                               (ensure-push-destination repo destination)
                               (vc-recovery-begin! repo title before #:destination destination))))
          (hash-table-set! st 'write-running #t)
          (dynamic-wind
            (lambda () #f)
            (lambda ()
              (run (cadr repo) program args #:input input #:env env #:said said
                   #:exit (lambda (status)
                            (when (integer? status) (vc-recovery-complete! repo attempt)))))
            (lambda ()
              (hash-table-set! st 'write-running #f)
              (when (eq? attempt (hash-table-ref/default st 'unresolved #f))
                (for-each (lambda (b)
                            (when (equal? repo (hash-table-ref (buffer-state b) 'repo)) (render-status! b)))
                          (status-buffers)))))))))

(define (revert repo path status side)
  (cond ((and (eq? (car repo) 'git) (eq? side 'worktree))
         (run-write! repo (list "--literal-pathspecs" "restore" "--worktree" "--" path) "Discard unstaged file edits"))
        (else (error "Cannot discard edits from this target" path))))

;;; Targets: a changed file, as (repo path status).

(define (vc-file repo path status #:side [side #f] #:old [old #f])
  (target 'vc-file (list repo path status side old)))
(define (file-path f) (string-append (cadr (car f)) "/" (cadr f)))

(define-action vc-file (vc-visit s f) "Open the file." (show-document! s (file-document (file-path f))))

(define-action vc-file (vc-diff s f)
  "Show what changed in the file."
  (show-diff! s f))

(define-action vc-file (vc-revert s f)
  "Discard the Git file's unstaged edits after asking."
  (unless (eq? (cadddr f) 'worktree) (error "Discard is only for unstaged Git files"))
  (completing-read s (string-append "Discard unstaged edits to " (label (cadr f)) "? ") '("yes" "no")
                   #:accept (lambda (s c)
                              (when (string=? (candidate-text c) "yes")
                                (request! (make-request-slot)
                                          (lambda () (revert (car f) (cadr f) (caddr f) (cadddr f)))
                                          (lambda (_)
                                            (message! s (string-append "Reverted " (cadr f)))
                                            (refresh-repository! (car f)))
                                          #:fail (lambda (e) (message! s (error-text e))))))))

(define-action vc-file (vc-copy-path s f) "Save the file's path as a kill." (kill-save! s (file-path f) #f #f))

(define (comparison t)
  (let ((v (target-value t)))
    (case (target-kind t)
      ((vc-change) (string-append "jj parents → " (substring (cadr v) 0 8) " (recorded)"))
      ((vc-jj-file) (string-append "Recorded jj file · " (label (caddr v)) " @ " (substring (cadr v) 0 8)))
      ((vc-index-preview) "Commit preview · HEAD → index")
      ((vc-amend-preview) "Amend preview · HEAD → index")
      ((vc-reword-preview) "Reword preview · existing HEAD patch; index is excluded")
      ((vc-jj-operation) (string-append "Jujutsu operation · " (substring (cadr v) 0 12)))
      ((vc-reviewed) (string-append "Reviewed revision · " (cadr v)))
      ((vc-git-commit vc-git-ref) (string-append "Git commit · " (cadr v)))
      ((vc-stash) (string-append "Stash · " (cadr v)))
      ((vc-git-range) (caddr v))
      ((vc-file-commit) (string-append (label (caddr v)) " @ " (substring (cadr v) 0 12)))
      (else (string-append (case (cadddr v) ((index) "HEAD → index") ((worktree) "Index → working tree")
                                                  ((conflict) "Conflict") ((untracked) "Untracked")
                                                  (else "jj working copy (recorded)"))
                           "  " (label (cadr v)))))))

(define (before-hunk lines)
  (let loop ((rest lines) (out '()))
    (if (or (null? rest) (string-prefix? "@@ " (car rest))) (reverse out)
        (loop (cdr rest) (cons (car rest) out)))))

;; Split one ordinary Git text patch; rename, mode and binary patches are
;; displayed but aren't cut into independently applicable fragments.
(define (split-index-patch text)
  (let* ((lines (string-split (chomp text) "\n"))
         (header (before-hunk lines))
         (body (drop lines (length header))))
    (and (= (length header) 4)
         (every (lambda (pair) (string-prefix? (cdr pair) (car pair)))
                (map cons header '("diff --git " "index " "--- a/" "+++ b/")))
         (not (any (lambda (line) (string-prefix? "diff --git " line)) body))
         (cons header
               (let loop ((rest body))
                 (if (null? rest) '()
                     (let ((part (cons (car rest) (before-hunk (cdr rest)))))
                       (cons part (loop (drop rest (length part)))))))))))

(define (patch-display lines #:hunk [hunk #f] #:part [part 0] #:key [key 'patch] #:indent [indent ""]
                       #:path [path #f] #:skip [skip 0] #:stat [stat? #f])
  (map (lambda (runs i)
         (row (cons indent runs) #:key (list key part i)
              #:target (and hunk (target 'vc-hunk (append (target-value hunk) (list i))))))
       (drop (refine-patch-lines lines #:path path #:stat stat?) skip) (iota (- (length lines) skip) skip)))

(define-face diff.added-row "The background of an added patch line, behind its syntax." #:bg '("#22352d" 0) #:extend #t)
(define-face diff.removed-row "The background of a removed patch line, behind its syntax." #:bg '("#382731" 0) #:extend #t)

;; The first patch run retains the sign's diff face even when the rest
;; has been syntax-coloured. Draw a band from that sign past the last
;; token, then put the stronger word marks above the band.
(define (patch-row-bands r start end)
  (let* ((columns (and r (row-columns r)))
         (runs (and (pair? columns) (car columns)))
         (sign (and (pair? runs) (pair? (cdr runs)) (cadr runs)))
         (band (and (pair? sign)
                    (case (cadr sign) ((diff.added) 'diff.added-row) ((diff.removed) 'diff.removed-row)
                          (else #f)))))
    (if (not band) '()
        (let ((from (+ start (bytevector-length (string->utf8 (car runs))))))
          (cons (list from end band)
                (let loop ((runs (cdr runs)) (at from) (out '()))
                  (if (null? runs) (reverse out)
                      (let* ((run (car runs)) (next (+ at (bytevector-length (string->utf8 (car run))))))
                        (loop (cdr runs) next
                              (if (memq (cadr run) '(diff.refine-added diff.refine-removed))
                                  (cons (list at next (cadr run)) out) out))))))))))

(define (vc-patch-bands p from to)
  (let* ((st (buffer-state (document-buffer p)))
         (rows (and (hash-table? st) (hash-table-ref/default st 'rows #f)))
         (len (document-length p)))
    (if (not rows) '()
        (append-map (lambda (span)
                      (patch-row-bands (hash-table-ref/default rows (car span) #f)
                                       (cadr span) (min len (+ (caddr span) 1))))
                    (presentation-rows-between p from to)))))

(define (patch-path t)
  (case (target-kind t)
    ((vc-file) (cadr (target-value t)))
    ((vc-jj-file vc-file-commit) (caddr (target-value t)))
    (else #f)))

(define-mode vc-diff-mode
  "A version control patch, with its comparison and Git hunk actions."
  #:parent 'special-mode
  #:layer vc-patch-bands
  #:directory (lambda (b)
                (let* ((st (buffer-state b)) (t (and (hash-table? st) (hash-table-ref/default st 'target #f)))
                       (v (and t (target-value t))))
                  (and (pair? v) (pair? (car v)) (string? (cadr (car v))) (normal-directory (cadr (car v))))))
  #:keys '(("s" vc-stage) ("u" vc-unstage) ("k" vc-discard-at-point) ("RET" vc-visit-at-point) ("n" vc-next-item) ("p" vc-previous-item)
           ("?" vc-diff-help) ("q" vc-close-patch))
  #:normal '(("s" vc-stage) ("u" vc-unstage) ("k" vc-discard-at-point) ("RET" vc-visit-at-point) ("n" vc-next-item) ("p" vc-previous-item)
             ("?" vc-diff-help) ("q" vc-close-patch))
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r)))))

(define %jj-patch-keys
  '(("s" vc-jj-squash-menu) ("S" vc-jj-split-menu) ("F" vc-jj-files) ("?" vc-jj-patch-help)))

(define-mode vc-jj-patch-mode
  "Inspect a single recorded Jujutsu change or file."
  #:parent 'vc-diff-mode
  #:keys %jj-patch-keys #:normal %jj-patch-keys)

(define (jj-patch-subject s)
  (let ((b (session-buffer s)))
    (and b (eq? (buffer-mode b) 'vc-jj-patch-mode)
         (hash-table-ref/default (buffer-state b) 'target #f))))

(define-command (vc-jj-patch-help s n)
  "Show the rewrite and navigation commands for this Jujutsu patch."
  (vc-transient! s
    `("Jujutsu patch"
      (,(jj-scope-label s) (suffix "s" "Squash…" vc-jj-squash-menu) (suffix "S" "Split…" vc-jj-split-menu))
      ("Browse" (suffix "F" "Changed files" vc-jj-files) (suffix "n" "Next hunk" vc-next-item)
                (suffix "p" "Previous hunk" vc-previous-item) (suffix "q" "Back or close patch" vc-close-patch)))))

(define-command (vc-diff-help s n)
  "Show what can be done with the patch at point."
  (let* ((t (target-at (doc s) (point s)))
         (scope (cond ((region-active? s) "selected lines") ((and t (eq? (target-kind t) 'vc-hunk)) "hunk") (else "file"))))
    (vc-transient! s
      `("Patch"
        ("At point" (suffix "s" ,(string-append "Stage " scope) vc-stage ,(lambda (s) (git-index-action? (target-at (doc s) (point s)) #t)))
                    (suffix "u" ,(string-append "Unstage " scope) vc-unstage ,(lambda (s) (git-index-action? (target-at (doc s) (point s)) #f)))
                    (suffix "k" ,(string-append "Discard " scope) vc-discard-at-point ,(lambda (s) (and (file-target (target-at (doc s) (point s))) #t)))
                    (suffix "RET" "Visit the file there" vc-visit-at-point
                             ,(lambda (s) (let ((t (target-at (doc s) (point s)))) (and t (eq? (target-kind t) 'vc-hunk))))))
        ("Move" (suffix "n" "Next hunk" vc-next-item) (suffix "p" "Previous hunk" vc-previous-item) (suffix "q" "Back or close patch" vc-close-patch))))))

(define (hunk-rows t text patch key indent)
  (apply append
         (map (lambda (part i)
                (let ((fragment (string-append (string-join (append (car patch) part) "\n") "\n")))
                  (patch-display part #:part i #:key key #:indent indent #:path (patch-path t)
                                  #:hunk (target 'vc-hunk (list t text fragment)))))
              (cdr patch) (iota (length (cdr patch)) 1))))

(define (render-patch! b t text)
  (let* ((st (buffer-state b))
         (side (and (eq? (target-kind t) 'vc-file) (cadddr (target-value t))))
         (jj? (memq (target-kind t) '(vc-change vc-jj-file)))
         (editable (and (or (memq side '(worktree index))
                            (and (eq? (target-kind t) 'vc-jj-file) (list-ref (target-value t) 4)))
                        (split-index-patch text)))
         (rows (cond ((string=? text "") (list (row "No differences" #:key 'empty)))
                     (editable
                      (append (patch-display (car editable))
                              (hunk-rows t text editable 'patch "")))
                     (else (patch-display (string-split (chomp text) "\n") #:path (patch-path t)
                                           #:stat (memq (target-kind t) '(vc-git-commit vc-git-ref vc-reviewed vc-stash vc-git-range)))))))
    (hash-table-set! st 'target t)
    (hash-table-set! st 'rows
      (present! (buffer-document b)
                (append (list (row (list (list (comparison t) 'heading)) #:key 'comparison)
                              (row (list (list (cond ((and editable (eq? side 'worktree)) "n/p hunks  ·  s stage hunk or region  ·  k discard  ·  RET visit  ·  ? menu")
                                                     ((and editable (eq? side 'index)) "n/p hunks  ·  u unstage hunk or region  ·  RET visit  ·  ? menu")
                                                     (jj? (if editable "n/p hunks · s squash · S split · C-SPC selects lines · q back"
                                                               "F changed files · s squash · S split · q back"))
                                                      (else "n/p hunks  ·  ? menu  ·  q back/close")) 'vc.hint)) #:key 'keys))
                        rows)))))

;; The current change's patch, opened in place or previewed beside the pane.
(define %diff-slot (make-request-slot))
(define (target-diff t)
  (let ((v (target-value t)))
    (case (target-kind t)
      ((vc-file) (diff (car v) (cadr v) (cadddr v) (list-ref v 4)))
      ((vc-change) (jj-read (car v) (list "show" "--git" "-r" (cadr v))))
      ((vc-jj-file) (jj-read (car v) (append (list "diff" "--git" "-r" (cadr v) "--") (cadddr v))))
      ((vc-jj-operation) (jj-read (car v) (list "op" "diff" "--git" "--op" (cadr v))))
      ((vc-file-commit) (let ((repo (car v)) (sha (cadr v)) (path (caddr v)))
                          (if (eq? (car repo) 'jj)
                              (jj-read repo (list "diff" "--git" "-r" sha "--" (exact-jj-file path)))
                              (run-in repo (list "--no-lazy-fetch" "--literal-pathspecs" "show"
                                                 "--no-color" "--no-ext-diff" "--no-textconv" sha "--" path)))))
      ((vc-reviewed vc-git-commit vc-git-ref)
       (let ((repo (car v)) (sha (cadr v)))
         (if (eq? (car repo) 'jj) (jj-read repo (list "show" "--git" "-r" sha))
             (run-in repo (list "--no-lazy-fetch" "show" "--no-color" "--no-ext-diff" "--no-textconv" "--format=fuller"
                                "--stat" "--patch" "--decorate=short" sha "--")))))
      ((vc-stash)
       (run-in (car v) (list "stash" "show" "--no-color" "--no-ext-diff" "--include-untracked" "--stat" "--patch" (caddr v))))
      ((vc-git-range)
       (run-in (car v) (append '("--no-optional-locks" "diff" "--no-color" "--no-ext-diff" "--no-textconv" "--stat" "--patch")
                               (cadr v) '("--"))))
      (else (error "No diff at point")))))

(define-action vc-change (vc-show-change s change)
  "Inspect the recorded diff of this change."
  (show-target-diff! s (target 'vc-change change)))

(define (show-diff! s f) (show-target-diff! s (target 'vc-file f)))

(define (show-target-diff! s t #:open [open? #f])
  (let ((origin (pane-view s)))
  (request! %diff-slot
            (lambda () (target-diff t))
            (lambda (text)
              (let* ((name (string-append (cond ((eq? (target-kind t) 'vc-jj-file) (string-append (if open? "*jj file " "*jj preview ") (patch-path t) " · "))
                                                             ((eq? (target-kind t) 'vc-change) (if open? "*vc-change " "*jj preview "))
                                                             (open? "*vc-change ") (else "*vc-diff "))
                                                       (cadr (car (target-value t))) "*"))
                     (b (or (buffer-named name)
                            (make-generated-buffer! name (make-presentation)
                                                     (if (memq (target-kind t) '(vc-change vc-jj-file)) 'vc-jj-patch-mode 'vc-diff-mode)
                                                     #:state (make-hash-table)))))
                (guard (e (#t (message! s (error-text e))))
                  (render-patch! b t text)
                  (if open?
                      (when (view=? origin (pane-view s))
                        (let* ((view (show-buffer! s b)) (origins (or (sget s 'vc-patch-origins) (make-hash-table))))
                          (sset! s 'vc-patch-origins origins)
                          (hash-table-set! origins (view-id view) origin)
                          ;; A reused patch view remembers its scroll separately from point.
                          (view-set-ranges! view '((0 0)) 0)
                          (view-set-scroll! view 0)))
                      (show-patch-preview! s origin (buffer-document b))))))
            #:fail (lambda (e) (message! s (error-text e))))))

(define (show-patch-preview! s origin p)
  (display-buffer! s p)
  (when (and (view=? origin (pane-view s)) (eq? (buffer-mode (session-buffer s)) 'vc-log-mode))
    (let ((view (find (lambda (v) (and (not (view=? v origin)) (document=? (view-document v) p)))
                      (session-panes s))))
      (when view (sset! s 'vc-log-preview (cons origin view))))))

(define (log-preview-view s)
  (let ((pair (sget s 'vc-log-preview)))
    (and pair (view=? (car pair) (pane-view s))
         (find (lambda (v) (view=? v (cdr pair))) (session-panes s)))))

(define (page-log-preview! s screens)
  (let ((view (log-preview-view s)))
    (if view (request-view! s (list 'page screens next-screen-context-lines) #:view view)
        (message! s "No preview here; press SPC on a commit first"))))

(define-command (vc-log-preview-next-page s n)
  "Scroll the Git log preview down without leaving the log."
  (page-log-preview! s (if (< n 0) -1.0 1.0)))

(define-command (vc-log-preview-previous-page s n)
  "Scroll the Git log preview up without leaving the log."
  (page-log-preview! s (if (< n 0) 1.0 -1.0)))

(define-command (vc-close-patch s n)
  "Return to the view that opened this change, or close the preview."
  (let* ((view (pane-view s)) (origins (sget s 'vc-patch-origins))
         (origin (and origins (hash-table-ref/default origins (view-id view) #f))))
    (when origin (hash-table-delete! origins (view-id view)))
    (if (and origin (document-buffer (view-document origin)))
        (unless (focus-view! s origin) (set-pane-view! s origin))
        (if (> (length (session-panes s)) 1) (delete-pane! s (session-focus s)) (quit-window s n)))))

;;; Status buffers. Their state is plain data, a table, so the package's
;;; next generation reads it as this one does.

;; Keys every repository view has, Magit's: sections, items, levels.
(define %section-keys
  '(("RET" vc-visit-at-point) ("TAB" vc-toggle-section) ("n" vc-next-item) ("p" vc-previous-item)
    ("M-n" vc-next-section) ("M-p" vc-previous-section) ("^" vc-parent-section)
    ("1" vc-show-level-1) ("2" vc-show-level-2) ("3" vc-show-level-3) ("4" vc-show-level-4)
    ("=" vc-diff-at-point) ("?" vc-dispatch) ("q" quit-window) ("$" vc-process-log)
    ("N" vc-forge-menu) ("!" vc-run-menu) ("C-c C-r" vc-status-refresh)))

(define-mode vc-status-mode
  "Show a repository's state in sections that fold.
That is Git's index and working tree, or Jujutsu's working-copy change
and graph.
\\[vc-dispatch] shows every command; \\[vc-visit-at-point] visits the
item at point, \\[vc-toggle-section] folds or shows it, \\[vc-status-refresh]
refreshes."
  #:parent 'special-mode
  #:layer vc-patch-bands
  #:directory (lambda (b) (normal-directory (cadr (hash-table-ref (buffer-state b) 'repo))))
  #:keys (append %section-keys '(("g" vc-status-refresh)))
  #:normal (append %section-keys '(("g r" vc-status-refresh)))
  #:target-at (lambda (b pos)
                (let ((st (buffer-state b)))
                  (and (hash-table? st)
                       (let ((r (row-at (buffer-document b) (hash-table-ref st 'rows) pos)))
                         (and r (row-target r)))))))

(define %git-status-keys
  '(("s" vc-stage) ("S" vc-stage-all) ("u" vc-unstage) ("U" vc-unstage-all) ("k" vc-discard-at-point)
    ("c" vc-commit-menu) ("b" vc-branch-menu) ("f" vc-fetch-menu) ("F" vc-pull-menu) ("P" vc-push-menu)
    ("m" vc-merge-menu) ("r" vc-rebase-menu) ("A" vc-cherry-pick-menu) ("V" vc-revert-menu)
    ("X" vc-reset-menu) ("z" vc-stash-menu) ("t" vc-tag-menu) ("l" vc-log-menu) ("d" vc-diff-menu)
    ("e" vc-conflicts-at-point) ("y" vc-show-refs)))

(define-mode vc-git-status-mode
  "Show Git's status as Magit does.
That is the branch and its upstream, untracked,
unstaged and staged changes, stashes, and the commits to pull and push.
\\[vc-stage] stages the file, hunk or lines at point, \\[vc-unstage]
unstages them, \\[vc-discard-at-point] discards them; \\[vc-commit-menu]
commits, \\[vc-push-menu] pushes, \\[vc-dispatch] shows every command."
  #:parent 'vc-status-mode
  #:keys %git-status-keys
  #:normal %git-status-keys)

(define %jj-status-keys
  '(("SPC" vc-diff-at-point) ("w" vc-copy-history-id) ("d" vc-jj-describe) ("c" vc-jj-commit) ("o" vc-jj-new-menu) ("O" vc-jj-new) ("e" vc-jj-edit)
    ("s" vc-jj-squash-menu) ("S" vc-jj-split-menu) ("R" vc-jj-restore) ("r" vc-jj-rebase-menu)
    ("b" vc-jj-bookmark-menu) ("f" vc-jj-fetch-menu) ("P" vc-jj-push-menu) ("x" vc-jj-abandon) ("k" vc-jj-abandon)
    ("u" vc-jj-undo) ("U" vc-jj-redo) ("X" vc-jj-operations-menu) ("m" vc-jj-mark) ("M" vc-jj-unmark-all)
    ("v" vc-jj-evolog) ("A" vc-jj-absorb) ("y" vc-jj-duplicate-menu) ("V" vc-jj-revert-menu) ("C" vc-jj-conflicts)
    ("/" vc-jj-filter) ("l" vc-jj-log-menu) ("+" vc-jj-more) ("G" vc-snapshot-working-copy)
    ("F" vc-jj-files) ("[" vc-jj-prev) ("]" vc-jj-next)))

(define-mode vc-jj-status-mode
  "Show Jujutsu's workspace as Majutsu does.
That is the working-copy change and its
files, then the graph of changes, each opening onto its files and hunks.
Commands act on the change, file or hunk at point, or on the changes
marked with \\[vc-jj-mark]. \\[vc-jj-undo] undoes the last operation;
\\[vc-dispatch] shows every command."
  #:parent 'vc-status-mode
  #:keys %jj-status-keys
  #:normal %jj-status-keys)

(define (status-mode? m) (and m (derived-mode? m 'vc-status-mode)))
(define (status-buffer? b) (and b (status-mode? (buffer-mode b))))
(define (status-buffers) (filter status-buffer? (buffer-list)))

(define (label s)
  (string-map (lambda (c) (cond ((char=? c #\newline) #\↵) ((char=? c #\tab) #\⇥)
                                ((char<? c #\space) #\?) (else c))) s))

(define (conflicted? xy) (member xy '("DD" "AU" "UD" "UA" "DU" "AA" "UU")))


(include "status-rows.scm")
(include "jj-commands.scm")
(include "forge.scm")
(include "git-commands.scm")
(include "views-extra.scm")
