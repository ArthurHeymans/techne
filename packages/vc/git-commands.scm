;;; Commands of the menus. A command acts on what point is on: the commit,
;;; branch or stash at point; else it asks.

(define (status-repo s)
  (let* ((b (session-buffer s)) (st (and b (buffer-state b))))
    (or (and (hash-table? st) (hash-table-ref/default st 'repo #f))
        (error "Open version control status first"))))

(define (git-repo? s) (eq? (car (status-repo s)) 'git))

;; The commit at point in a status, log or refs view, or #f.
(define (commit-at s)
  (let ((t (target-at (doc s) (point s))))
    (and t (case (target-kind t)
             ((vc-git-commit) (cadr (target-value t)))
             ((vc-git-ref) (cadr (target-value t)))
             (else #f)))))

;; Call (F commit) with the commit at point, or one read from the recent
;; history.
(define (with-commit s prompt f #:range [range "HEAD"])
  (let ((at (commit-at s)))
    (if at (f at)
        (let ((repo (current-git-repo s)))
          (request! (make-request-slot) (lambda () (git-commits repo range 200))
                    (lambda (commits)
                      (completing-read s prompt
                        (map (lambda (c) (candidate (string-append (cadr c) "  " (label (cadddr c)))
                                                    #:target (target 'vc-git-commit (list repo (car c)))))
                             commits)
                        #:require-match #f
                        #:accept (lambda (s c)
                                   (let ((t (candidate-target c)))
                                     (f (if t (cadr (target-value t)) (string-trim (candidate-text c))))))))
                    #:fail (lambda (e) (message! s (error-text e))))))))

(define (git-refs repo patterns)
  (nonempty-lines (run-in repo (append '("for-each-ref" "--format=%(refname:short)") patterns))))

;; Read a branch or revision; the branch at point is offered first.
(define (read-ref s prompt f #:patterns [patterns '("refs/heads/" "refs/remotes/")] #:require-match [require-match #f])
  (let ((repo (current-git-repo s)) (t (target-at (doc s) (point s))))
    (request! (make-request-slot) (lambda () (git-refs repo patterns))
              (lambda (refs)
                (let* ((at (and t (eq? (target-kind t) 'vc-git-ref) (caddr (target-value t))))
                       (refs (if (and at (member at refs)) (cons at (remove (lambda (r) (string=? r at)) refs)) refs)))
                  (completing-read s prompt refs #:require-match require-match #:history 'vc-git-ref
                                   #:accept (lambda (s c) (f (string-trim (candidate-text c)))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define (read-name s prompt f #:initial [initial ""])
  (completing-read s prompt '() #:require-match #f #:initial initial
                   #:accept (lambda (s c)
                              (let ((name (string-trim (candidate-text c))))
                                (when (or (string=? name "") (string-prefix? "-" name)) (error "Enter a name"))
                                (f name)))))

;; Keyword arguments go after the positional ones: these take them
;; positionally, before the procedure, as the calls read best.
(define (read-name-initial s prompt initial f) (read-name s prompt f #:initial initial))
(define (read-ref-from s prompt patterns require-match f)
  (read-ref s prompt f #:patterns patterns #:require-match require-match))

(define (short-sha sha) (substring sha 0 (min 8 (string-length sha))))

(define (capitalize word)
  (if (string=? word "") word
      (string-append (string (char-upcase (string-ref word 0))) (substring word 1 (string-length word)))))



;;; Commit

(define-command (vc-git-extend s n)
  "Amend HEAD with the staged changes, keeping its message."
  (let ((repo (current-git-repo s)))
    (git-command! s repo (append '("commit" "--amend" "--no-edit") (filter (lambda (a) (member a '("--no-verify" "--all"))) (vc-transient-args s)))
                  "Extend HEAD")))

(define-command (vc-git-fixup s n)
  "Commit the staged changes as a fixup of the commit at point.
It is squashed into it later by \\[vc-git-autosquash], or at once by
\\[vc-git-instant-fixup]."
  (let ((args (vc-transient-args s)))
    (with-commit s "Fixup commit: "
      (lambda (sha)
        (git-command! s (current-git-repo s)
                      (append (list "commit" (string-append "--fixup=" sha)) (filter (lambda (a) (member a '("--no-verify" "--all"))) args))
                      (string-append "Fixup " (short-sha sha)))))))

(define-command (vc-git-squash-into s n)
  "Commit the staged changes as a squash! commit for the commit at point."
  (let ((args (vc-transient-args s)))
    (with-commit s "Squash into commit: "
      (lambda (sha)
        (git-command! s (current-git-repo s)
                      (append (list "-c" "core.editor=true" "commit" (string-append "--squash=" sha))
                              (filter (lambda (a) (member a '("--no-verify" "--all"))) args))
                      (string-append "Squash into " (short-sha sha)))))))

(define-command (vc-git-instant-fixup s n)
  "Fold the staged changes into the commit at point now.
That is a fixup commit, then an autosquash rebase from it."
  (let ((args (vc-transient-args s)))
    (with-commit s "Fold staged changes into: "
      (lambda (sha)
        (let ((repo (current-git-repo s)))
          (git-command! s repo (append (list "commit" (string-append "--fixup=" sha))
                                       (filter (lambda (a) (member a '("--all" "--no-verify"))) args))
                        (string-append "Fixup " (short-sha sha))
                        #:after (lambda () (git-autosquash! s repo sha))))))))

(define (git-autosquash! s repo sha)
  (request! (make-request-slot) (lambda () (git-rebase-base repo sha))
            (lambda (base)
              (git-command! s repo (append '("-c" "sequence.editor=true" "rebase" "-i" "--autosquash" "--autostash")
                                           (if base (list base) '("--root")))
                            "Autosquash"))
            #:fail (lambda (e) (message! s (error-text e)))))

;; The base a rebase from SHA (itself included) starts at: its parent, or
;; #f for a root commit.
(define (git-rebase-base repo sha)
  (optional-git-ref repo (list "rev-parse" "--verify" "--quiet" (string-append sha "^"))))

(define-command (vc-commit-menu s n)
  "Show the commit menu: commit, amend, extend, reword, fixup."
  (vc-transient! s
    '("Commit"
      ("Arguments" (switch "-a" "Stage all modified and deleted" "--all")
                   (switch "-e" "Allow empty commit" "--allow-empty")
                   (switch "-n" "Disable hooks" "--no-verify")
                   (switch "-s" "Add Signed-off-by line" "--signoff"))
      ("Create" (suffix "c" "Commit" vc-commit))
      ("Edit HEAD" (suffix "e" "Extend" vc-git-extend) (suffix "a" "Amend" vc-git-amend) (suffix "w" "Reword" vc-git-reword))
      ("Edit commit at point" (suffix "f" "Fixup" vc-git-fixup) (suffix "s" "Squash" vc-git-squash-into)
                              (suffix "F" "Instant fixup" vc-git-instant-fixup)))))

;;; Branch

(define-command (vc-git-checkout s n)
  "Check out a branch or revision read in the minibuffer.
A remote branch makes a local one tracking it."
  (let ((repo (current-git-repo s)))
    (read-ref s "Checkout: "
      (lambda (ref)
        (request! (make-request-slot)
                  (lambda ()
                    (let ((local (optional-git-ref repo (list "rev-parse" "--verify" "--quiet" (string-append "refs/heads/" ref))))
                          (remote (optional-git-ref repo (list "rev-parse" "--verify" "--quiet" (string-append "refs/remotes/" ref)))))
                      (cond (local (list "switch" "--no-guess" "--" ref))
                            ((and remote (string-contains ref "/"))
                             (let ((name (substring ref (+ 1 (string-index ref #\/)) (string-length ref))))
                               (if (optional-git-ref repo (list "rev-parse" "--verify" "--quiet" (string-append "refs/heads/" name)))
                                   (list "switch" "--no-guess" "--" name)
                                   (list "switch" "--track" "-c" name (string-append "refs/remotes/" ref)))))
                            (else (list "switch" "--detach" ref)))))
                  (lambda (args) (git-command! s repo args (string-append "Checkout " (label ref))))
                  #:fail (lambda (e) (message! s (error-text e))))))))

;; Where a new branch starts: the commit at point, else HEAD; with a
;; prefix argument, a revision read.
(define (branch-start s f)
  (let ((at (commit-at s)))
    (cond (at (f at))
          ((current-prefix s) (read-ref s "Start the branch at: " f))
          (else (f "HEAD")))))

(define-command (vc-git-branch-create-checkout s n)
  "Create a branch at the commit at point, or one read, and check it out."
  (branch-start s
    (lambda (start)
      (read-name s (string-append "New branch at " (label (short-sha start)) ": ")
        (lambda (name)
          (git-command! s (current-git-repo s) (list "switch" "-c" name start) (string-append "Create and switch to " (label name))))))))

(define-command (vc-git-branch-create s n)
  "Create a branch at the commit at point, without checking it out."
  (branch-start s
    (lambda (start)
      (read-name s (string-append "New branch at " (label (short-sha start)) ": ")
        (lambda (name)
          (git-command! s (current-git-repo s) (list "branch" "--" name start) (string-append "Create " (label name))))))))

(define-command (vc-git-branch-rename s n)
  "Rename a local branch."
  (read-ref-from s "Rename branch: " '("refs/heads/") #t
    (lambda (old)
      (read-name-initial s (string-append "Rename " (label old) " to: ") old
        (lambda (new)
          (git-command! s (current-git-repo s) (list "branch" "-m" "--" old new) (string-append "Rename " (label old))))))))

(define-command (vc-git-branch-delete s n)
  "Delete a local branch after asking; it must be merged unless forced."
  (let ((force (vc-transient-arg? s "--force")))
    (read-ref-from s "Delete branch: " '("refs/heads/") #t
      (lambda (name)
        (vc-y-or-n s (string-append (if force "Force-delete" "Delete") " branch " (label name) "?")
          (lambda ()
            (git-command! s (current-git-repo s) (list "branch" (if force "-D" "-d") "--" name) (string-append "Delete " (label name)))))))))

(define-command (vc-git-branch-upstream s n)
  "Set the current branch's upstream."
  (read-ref-from s "Upstream: " '("refs/remotes/" "refs/heads/") #t
    (lambda (upstream)
      (git-command! s (current-git-repo s) (list "branch" (string-append "--set-upstream-to=" upstream))
                    (string-append "Track " (label upstream))))))

(define-command (vc-branch-menu s n)
  "Show the branch menu: checkout, create, rename, delete, upstream."
  (vc-transient! s
    '("Branch"
      ("Arguments" (switch "-f" "Force deletion of unmerged branches" "--force"))
      ("Checkout" (suffix "b" "Branch or revision" vc-git-checkout)
                  (suffix "c" "New branch" vc-git-branch-create-checkout))
      ("Create" (suffix "n" "New branch" vc-git-branch-create))
      ("Do" (suffix "m" "Rename" vc-git-branch-rename) (suffix "x" "Delete" vc-git-branch-delete)
            (suffix "u" "Set upstream" vc-git-branch-upstream)))))

;;; Fetch, pull, push

(define (fetch-args s) (filter (lambda (a) (member a '("--prune" "--tags"))) (vc-transient-args s)))

(define-command (vc-git-fetch-upstream s n)
  "Fetch from the current branch's upstream remote, or from origin."
  (let ((repo (current-git-repo s)) (args (fetch-args s)))
    (request! (make-request-slot)
              (lambda () (or (optional-git-ref repo '("config" "--get" "branch.@{0}.remote"))
                             (let* ((branch (optional-git-ref repo '("symbolic-ref" "--quiet" "--short" "HEAD")))
                                    (remote (and branch (optional-git-ref repo (list "config" "--get" (string-append "branch." branch ".remote"))))))
                               (or remote (let ((remotes (nonempty-lines (run-in repo '("remote")))))
                                            (cond ((member "origin" remotes) "origin")
                                                  ((pair? remotes) (car remotes))
                                                  (else (error "No Git remote configured"))))))))
              (lambda (remote)
                (git-command! s repo (append '("fetch") args (list "--" remote)) (string-append "Fetch from " (label remote))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-git-fetch-all s n)
  "Fetch from every remote."
  (git-command! s (current-git-repo s) (append '("fetch" "--all") (fetch-args s)) "Fetch from all remotes"))

(define-command (vc-git-fetch-elsewhere s n)
  "Fetch from a remote read in the minibuffer."
  (let ((repo (current-git-repo s)) (args (fetch-args s)))
    (request! (make-request-slot)
              (lambda () (nonempty-lines (run-in repo '("remote"))))
              (lambda (remotes)
                (completing-read s "Fetch from: " remotes
                  #:accept (lambda (s c)
                             (let ((name (candidate-text c)))
                               (git-command! s repo (append '("fetch") args (list "--" name)) (string-append "Fetch from " (label name)))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-fetch-menu s n)
  "Show the fetch menu."
  (if (git-repo? s)
      (vc-transient! s
        '("Fetch"
          ("Arguments" (switch "-p" "Prune deleted branches" "--prune") (switch "-t" "Fetch all tags" "--tags"))
          ("Fetch from" (suffix "f" "Upstream remote" vc-git-fetch-upstream) (suffix "u" "Upstream remote" vc-git-fetch-upstream)
                        (suffix "a" "All remotes" vc-git-fetch-all) (suffix "e" "Elsewhere" vc-git-fetch-elsewhere))))
      (vc-jj-fetch-menu s n)))

(define-command (vc-git-pull s n)
  "Pull from the upstream: fetch, then merge or rebase as the menu says."
  (let ((repo (current-git-repo s))
        (args (filter (lambda (a) (member a '("--rebase" "--ff-only" "--autostash" "--no-rebase"))) (vc-transient-args s))))
    (git-command! s repo (append '("pull" "--no-edit") args) "Pull")))

(define-command (vc-pull-menu s n)
  "Show the pull menu."
  (vc-transient! s
    '("Pull"
      ("Arguments" (choice "-r" "Integrate by" ("--rebase" "--no-rebase" "--ff-only"))
                   (switch "-A" "Autostash" "--autostash"))
      ("Pull into the current branch" (suffix "F" "From upstream" vc-git-pull) (suffix "u" "From upstream" vc-git-pull))
      ("Without fetching" (suffix "f" "Fast-forward to fetched upstream" vc-git-integrate)))))

(define-command (vc-git-push-elsewhere s n)
  "Push the current branch to a branch of a remote, both read."
  (let ((repo (current-git-repo s)))
    (request! (make-request-slot)
              (lambda ()
                (let* ((branch (optional-git-ref repo '("symbolic-ref" "--quiet" "HEAD")))
                       (tip (and branch (optional-git-ref repo (list "rev-parse" "--verify" branch)))))
                  (unless (and tip (string-prefix? "refs/heads/" branch)) (error "Push requires a local branch with a commit"))
                  (list branch tip (nonempty-lines (run-in repo '("remote"))))))
              (lambda (data)
                (completing-read s "Push to remote: " (caddr data)
                  #:accept (lambda (s c)
                             (let ((remote (candidate-text c)) (name (substring (car data) 11 (string-length (car data)))))
                               (read-name-initial s (string-append "Push " name " to branch of " (label remote) ": ") name
                                 (lambda (target-branch)
                                   (confirm-git-push! s repo (cadr data) remote (string-append "refs/heads/" target-branch) #f)))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-git-push-tag s n)
  "Push one tag to a remote, after asking."
  (let ((repo (current-git-repo s)))
    (read-ref-from s "Push tag: " '("refs/tags/") #t
      (lambda (tag)
        (let ((ref (string-append "refs/tags/" tag)))
          (request! (make-request-slot)
                    (lambda ()
                      (cons (chomp (run-in repo (list "rev-parse" "--verify" ref)))
                            (nonempty-lines (run-in repo '("remote")))))
                    (lambda (plan)
                      (completing-read s (string-append "Push " (label tag) " to: ") (cdr plan)
                        #:accept (lambda (s c) (confirm-git-push! s repo (car plan) (candidate-text c) ref #f))))
                    #:fail (lambda (e) (message! s (error-text e)))))))))

(define-command (vc-push-menu s n)
  "Show the push menu."
  (if (git-repo? s)
      (vc-transient! s
        '("Push"
          ("Push the current branch" (suffix "p" "To its upstream, or publish it" vc-git-push)
                                     (suffix "u" "To its upstream, or publish it" vc-git-push)
                                     (suffix "e" "Elsewhere" vc-git-push-elsewhere)
                                     (suffix "f" "Replace upstream, with a lease" vc-git-push-with-lease))
          ("Push" (suffix "t" "A tag" vc-git-push-tag))))
      (vc-jj-push-menu s n)))

;;; Merge, rebase, cherry-pick, revert, reset

(define (sequence-kind s)
  (let* ((b (session-buffer s)) (st (and (status-buffer? b) (buffer-state b)))
         (op (and st (hash-table-ref/default st 'operation '()))))
    (and (pair? op) (car op))))

(define-command (vc-git-merge s n)
  "Merge a branch or the commit at point into the current branch."
  (let ((args (filter (lambda (a) (member a '("--no-ff" "--ff-only" "--squash" "--no-commit"))) (vc-transient-args s)))
        (at (commit-at s)))
    (let ((go (lambda (ref) (git-command! s (current-git-repo s) (append '("merge" "--no-edit") args (list ref))
                                          (string-append "Merge " (label ref))))))
      (if at (go at) (read-ref s "Merge: " go)))))

(define-command (vc-git-continue s n)
  "Continue the rebase, cherry-pick or revert, or commit the merge."
  (case (sequence-kind s)
    ((rebase) (vc-git-rebase-continue s n))
    ((cherry-pick) (git-command! s (current-git-repo s) '("-c" "core.editor=true" "cherry-pick" "--continue") "Continue cherry-pick"))
    ((revert) (git-command! s (current-git-repo s) '("-c" "core.editor=true" "revert" "--continue") "Continue revert"))
    ((merge) (vc-commit s n))
    (else (message! s "Nothing in progress"))))

(define-command (vc-git-skip s n)
  "Skip the commit a rebase, cherry-pick or revert stopped at."
  (let ((kind (sequence-kind s)))
    (if (memq kind '(rebase cherry-pick revert))
        (git-command! s (current-git-repo s) (list (symbol->string kind) "--skip") (string-append "Skip"))
        (message! s "Nothing to skip"))))

(define-command (vc-git-abort s n)
  "Abort the merge, rebase, cherry-pick or revert in progress, if sure."
  (let ((kind (sequence-kind s)))
    (if kind
        (vc-y-or-n s (string-append "Abort the " (symbol->string kind) " and lose its resolutions?")
          (lambda () (git-command! s (current-git-repo s) (list (symbol->string kind) "--abort")
                                   (string-append "Abort " (symbol->string kind)))))
        (message! s "Nothing in progress"))))

(define-command (vc-merge-menu s n)
  "Show the merge menu."
  (vc-transient! s
    `("Merge"
      ("Arguments" (switch "-n" "No fast-forward" "--no-ff") (switch "-f" "Fast-forward only" "--ff-only")
                   (switch "-s" "Squash" "--squash") (switch "-c" "Don't commit" "--no-commit"))
      ("Merge" (suffix "m" "Merge" vc-git-merge))
      ("In progress" (suffix "c" "Commit the merge" vc-commit ,(lambda (s) (eq? (sequence-kind s) 'merge)))
                     (suffix "a" "Abort" vc-git-abort ,(lambda (s) (eq? (sequence-kind s) 'merge)))))))

(define-command (vc-git-rebase-elsewhere s n)
  "Rebase the current branch onto a branch or the commit at point."
  (let ((args (filter (lambda (a) (member a '("--autostash" "--autosquash" "--rebase-merges"))) (vc-transient-args s)))
        (at (commit-at s)))
    (let ((go (lambda (onto) (git-command! s (current-git-repo s)
                                           (append '("-c" "sequence.editor=true" "rebase") (if (member "--autosquash" args) '("-i") '())
                                                   args (list onto))
                                           (string-append "Rebase onto " (label onto))))))
      (if at (go at) (read-ref s "Rebase onto: " go)))))

(define-command (vc-git-autosquash s n)
  "Squash fixup! and squash! commits into their targets.
The rebase starts at the commit at point."
  (with-commit s "Autosquash from commit: " (lambda (sha) (git-autosquash! s (current-git-repo s) sha))))

(define (todo-action! s action)
  (with-commit s (string-append (capitalize action) " commit: ")
    (lambda (sha)
      (let ((repo (current-git-repo s)))
        (request! (make-request-slot) (lambda () (cons (git-full repo sha) (git-rebase-plan repo sha)))
                  (lambda (found)
                    (let* ((full (car found)) (plan (cdr found))
                           (entries (map (lambda (e) (if (string=? (cadr e) full) (cons action (cdr e)) e))
                                         (cadr plan))))
                      (if (string=? action "reword")
                          (let ((e (find (lambda (e) (string=? (car e) "reword")) entries)))
                            (read-name-initial s "New message: " (cadddr e)
                              (lambda (message)
                                (run-rebase-todo! s repo (car plan)
                                                  (map (lambda (x) (if (eq? x e) (append (take x 4) (list message)) x)) entries)))))
                          (run-rebase-todo! s repo (car plan) entries))))
                  #:fail (lambda (e) (message! s (error-text e))))))))

(define (git-full repo sha) (or (optional-git-ref repo (list "rev-parse" "--verify" (string-append sha "^{commit}"))) sha))

(define-command (vc-git-rebase-edit-commit s n)
  "Stop a rebase at the commit at point, to change it."
  (todo-action! s "edit"))

(define-command (vc-git-rebase-reword-commit s n)
  "Change the message of the commit at point, rebasing what follows it."
  (todo-action! s "reword"))

(define-command (vc-git-rebase-remove-commit s n)
  "Remove the commit at point from history, after asking."
  (vc-y-or-n s "Remove the commit at point and rebase what follows it?" (lambda () (todo-action! s "drop"))))

(define-command (vc-rebase-menu s n)
  "Show the rebase menu."
  (if (git-repo? s)
      (vc-transient! s
        `("Rebase"
          ("Arguments" (switch "-A" "Autostash" "--autostash") (switch "-a" "Autosquash" "--autosquash")
                       (switch "-r" "Rebase merges" "--rebase-merges"))
          ("Rebase the current branch" (suffix "u" "Onto its upstream" vc-git-rebase)
                                       (suffix "e" "Onto elsewhere" vc-git-rebase-elsewhere))
          ("Rewrite from commit at point" (suffix "i" "Interactively" vc-git-rebase-interactive)
                                          (suffix "f" "Autosquash fixups" vc-git-autosquash)
                                          (suffix "m" "Edit a commit" vc-git-rebase-edit-commit)
                                          (suffix "w" "Reword a commit" vc-git-rebase-reword-commit)
                                          (suffix "k" "Remove a commit" vc-git-rebase-remove-commit))
          ("In progress" (suffix "r" "Continue" vc-git-continue ,(lambda (s) (eq? (sequence-kind s) 'rebase)))
                         (suffix "s" "Skip" vc-git-skip ,(lambda (s) (eq? (sequence-kind s) 'rebase)))
                         (suffix "a" "Abort" vc-git-abort ,(lambda (s) (eq? (sequence-kind s) 'rebase))))))
      (vc-jj-rebase-menu s n)))

(define (pick-command! s verb args)
  (with-commit s (string-append (capitalize verb) " commit: ")
    (lambda (sha)
      (git-command! s (current-git-repo s) (append (list "-c" "core.editor=true" verb) args (list sha))
                    (string-append (capitalize verb) " " (short-sha sha))))))

(define-command (vc-git-cherry-pick s n)
  "Apply the commit at point to the current branch as a new commit."
  (pick-command! s "cherry-pick" (filter (lambda (a) (member a '("-x" "--ff"))) (vc-transient-args s))))

(define-command (vc-git-cherry-apply s n)
  "Apply the changes of the commit at point without committing them."
  (pick-command! s "cherry-pick" '("--no-commit")))

(define-command (vc-cherry-pick-menu s n)
  "Show the cherry-pick menu."
  (vc-transient! s
    `("Cherry-pick"
      ("Arguments" (switch "-x" "Reference the original commit" "-x") (switch "-F" "Fast-forward when possible" "--ff"))
      ("Apply commit at point" (suffix "A" "Pick" vc-git-cherry-pick) (suffix "a" "Apply, without committing" vc-git-cherry-apply))
      ("In progress" (suffix "r" "Continue" vc-git-continue ,(lambda (s) (eq? (sequence-kind s) 'cherry-pick)))
                     (suffix "s" "Skip" vc-git-skip ,(lambda (s) (eq? (sequence-kind s) 'cherry-pick)))
                     (suffix "x" "Abort" vc-git-abort ,(lambda (s) (eq? (sequence-kind s) 'cherry-pick)))))))

(define-command (vc-git-revert-commit s n)
  "Revert the commit at point with a new commit."
  (pick-command! s "revert" '("--no-edit")))

(define-command (vc-git-revert-no-commit s n)
  "Revert the changes of the commit at point without committing."
  (pick-command! s "revert" '("--no-commit")))

(define-command (vc-revert-menu s n)
  "Show the revert menu."
  (vc-transient! s
    `("Revert"
      ("Revert commit at point" (suffix "V" "Revert" vc-git-revert-commit) (suffix "v" "Revert, without committing" vc-git-revert-no-commit))
      ("In progress" (suffix "r" "Continue" vc-git-continue ,(lambda (s) (eq? (sequence-kind s) 'revert)))
                     (suffix "s" "Skip" vc-git-skip ,(lambda (s) (eq? (sequence-kind s) 'revert)))
                     (suffix "a" "Abort" vc-git-abort ,(lambda (s) (eq? (sequence-kind s) 'revert)))))))

(define (reset! s mode)
  (with-commit s (string-append "Reset (" mode ") to: ")
    (lambda (sha)
      (let ((go (lambda () (git-command! s (current-git-repo s) (list "reset" (string-append "--" mode) sha "--")
                                         (string-append "Reset " mode " to " (short-sha sha))))))
        (if (string=? mode "hard")
            (vc-y-or-n s (string-append "Discard every uncommitted change and reset to " (short-sha sha) "?") go)
            (go))))))

(define-command (vc-git-reset-mixed s n) "Reset HEAD and the index to the commit at point." (reset! s "mixed"))
(define-command (vc-git-reset-soft s n) "Reset HEAD to the commit at point, keeping the index." (reset! s "soft"))
(define-command (vc-git-reset-hard s n) "Reset HEAD, the index and the working tree, after asking." (reset! s "hard"))
(define-command (vc-git-reset-keep s n) "Reset HEAD and the index, keeping uncommitted changes." (reset! s "keep"))

(define-command (vc-reset-menu s n)
  "Show the reset menu."
  (vc-transient! s
    '("Reset to the commit at point"
      ("Reset" (suffix "m" "Mixed: HEAD and index" vc-git-reset-mixed) (suffix "s" "Soft: HEAD only" vc-git-reset-soft)
               (suffix "h" "Hard: HEAD, index and files" vc-git-reset-hard) (suffix "k" "Keep: HEAD and index, keep edits" vc-git-reset-keep)))))

;;; Stash

(define (git-stashes repo)
  (map (lambda (line)
         (let ((fields (string-split line "\t")))
           (list (car fields) (cadr fields) (string-join (cddr fields) "\t"))))
       (nonempty-lines (run-in repo '("--no-optional-locks" "stash" "list" "--format=%gd%x09%H%x09%s")))))

(define (with-stash s prompt f)
  (let* ((t (target-at (doc s) (point s))) (repo (current-git-repo s)))
    (if (and t (eq? (target-kind t) 'vc-stash))
        (apply f (target-value t))
        (request! (make-request-slot) (lambda () (git-stashes repo))
                  (lambda (stashes)
                    (if (null? stashes) (message! s "No stashes")
                        (let ((choices (map (lambda (item) (cons (string-append (car item) "  " (label (caddr item))) item)) stashes)))
                          (completing-read s prompt (map car choices)
                            #:accept (lambda (s c)
                                       (let ((item (cdr (assoc (candidate-text c) choices))))
                                         (f repo (car item) (cadr item))))))))
                  #:fail (lambda (e) (message! s (error-text e)))))))

(define (check-stash! repo name oid)
  (unless (equal? oid (optional-git-ref repo (list "rev-parse" "--verify" name)))
    (error "Stash list changed; select the stash again")))

(define (drop-stash! s repo name oid)
  (git-command! s repo (list "stash" "drop" name) (string-append "Drop " name)
                #:check (lambda () (check-stash! repo name oid))))

(define (stash-save! s what)
  (let ((args (filter (lambda (a) (member a '("--include-untracked" "--all"))) (vc-transient-args s))))
    (read-name-initial s "Stash message: " "WIP"
      (lambda (message)
        (git-command! s (current-git-repo s)
                      (append '("stash" "push") (case what ((index) '("--staged")) ((worktree) '("--keep-index")) (else '()))
                              args (list "-m" message))
                      "Stash")))))

(define-command (vc-stash-both s n) "Stash the staged and unstaged changes." (stash-save! s 'both))
(define-command (vc-stash-index s n) "Stash the staged changes only." (stash-save! s 'index))
(define-command (vc-stash-worktree s n) "Stash the unstaged changes, keeping the index." (stash-save! s 'worktree))

(define-command (vc-stash-apply s n)
  "Apply the stash at point, keeping it."
  (with-stash s "Apply stash: "
    (lambda (repo name oid) (git-command! s repo (list "stash" "apply" "--index" oid) (string-append "Apply " name)))))

(define-command (vc-stash-pop s n)
  "Apply the stash at point and drop it."
  (with-stash s "Pop stash: "
    (lambda (repo name oid)
      ;; Apply the selected object, not a moving reflog entry. Only drop
      ;; after a successful apply, and only if the same entry is still there.
      (git-command! s repo (list "stash" "apply" "--index" oid) (string-append "Apply " name)
                    #:check (lambda () (check-stash! repo name oid))
                    #:after (lambda () (drop-stash! s repo name oid))))))

(define-command (vc-stash-drop s n)
  "Drop the stash at point, after asking."
  (with-stash s "Drop stash: "
    (lambda (repo name oid)
      (vc-y-or-n s (string-append "Drop " name "?")
        (lambda () (drop-stash! s repo name oid))))))

(define-command (vc-stash-show s n)
  "Show the stash at point's patch."
  (with-stash s "Show stash: " (lambda (repo name oid) (show-target-diff! s (target 'vc-stash (list repo name oid))))))

(define-command (vc-stash-branch s n)
  "Make a branch from the stash at point and apply it there."
  (with-stash s "Branch from stash: "
    (lambda (repo name oid)
      (read-name s "Branch name: "
        (lambda (branch)
          (when (string-prefix? "-" branch) (error "Enter a branch name"))
          (git-command! s repo (list "stash" "branch" branch oid) (string-append "Branch " (label branch))
                        #:check (lambda () (check-stash! repo name oid))
                        #:after (lambda () (drop-stash! s repo name oid))))))))

(define-command (vc-stash-menu s n)
  "Show the stash menu."
  (vc-transient! s
    '("Stash"
      ("Arguments" (switch "-u" "Also save untracked files" "--include-untracked") (switch "-a" "Also save untracked and ignored files" "--all"))
      ("Stash" (suffix "z" "Both" vc-stash-both) (suffix "i" "Index" vc-stash-index) (suffix "w" "Worktree" vc-stash-worktree))
      ("Use" (suffix "a" "Apply" vc-stash-apply) (suffix "p" "Pop" vc-stash-pop) (suffix "k" "Drop" vc-stash-drop))
      ("Inspect" (suffix "v" "Show" vc-stash-show) (suffix "b" "Branch" vc-stash-branch)))))

;;; Tags

(define-command (vc-git-tag-create s n)
  "Tag the commit at point, or HEAD."
  (let ((at (or (commit-at s) "HEAD")) (annotate (vc-transient-arg? s "--annotate")) (force (vc-transient-arg? s "--force")))
    (read-name s (string-append "Tag " (short-sha at) " as: ")
      (lambda (name)
        (let ((go (lambda (message)
                    (git-command! s (current-git-repo s)
                                  (append '("tag") (if force '("--force") '()) (if message (list "-a" "-m" message) '()) (list name at))
                                  (string-append "Tag " (label name))))))
          (if annotate (read-name s "Tag message: " go) (go #f)))))))

(define-command (vc-git-tag-delete s n)
  "Delete a tag, after asking."
  (read-ref-from s "Delete tag: " '("refs/tags/") #t
    (lambda (name)
      (vc-y-or-n s (string-append "Delete tag " (label name) "?")
        (lambda () (git-command! s (current-git-repo s) (list "tag" "-d" name) (string-append "Delete " (label name))))))))

(define-command (vc-tag-menu s n)
  "Show the tag menu."
  (vc-transient! s
    '("Tag"
      ("Arguments" (switch "-a" "Annotate" "--annotate") (switch "-f" "Force" "--force"))
      ("Create" (suffix "t" "Tag commit at point" vc-git-tag-create))
      ("Do" (suffix "k" "Delete" vc-git-tag-delete) (suffix "p" "Push a tag" vc-git-push-tag)))))

;;; Run

(define (split-arguments text)
  (filter (lambda (w) (not (string=? w ""))) (string-split (string-trim text) " ")))

(define-command (vc-run-tool s n)
  "Run a subcommand of the repository's tool, git or jj, in its root.
What it says is in the process log ($)."
  (let ((repo (status-repo s)))
    (completing-read s (string-append "Run " (symbol->string (car repo)) " ") '() #:require-match #f #:history 'vc-run
      #:accept (lambda (s c)
                 (let ((args (split-arguments (candidate-text c))))
                   (when (null? args) (error "Enter a subcommand"))
                   (message! s (string-append "Running " (symbol->string (car repo)) " " (string-join args " ") "…"))
                   (request! (make-request-slot)
                             (lambda ()
                               (let* ((err "")
                                      (out (run-write! repo args (string-append (symbol->string (car repo)) " " (car args))
                                                        ;; As typed: the user's own editor, too.
                                                        #:env #f #:said (lambda (text) (set! err text)))))
                                 (string-append out err)))
                             (lambda (out)
                               (let ((lines (nonempty-lines out)))
                                 (message! s (if (null? lines) "Done; $ shows the process log" (string-append (last lines) "  ($ log)"))))
                               (refresh-repository! repo))
                             #:fail (lambda (e) (message! s (error-text e)) (refresh-repository! repo))))))))

(define-command (vc-run-shell s n)
  "Run a shell command in the repository's root.
What it says is in the process log, \\[vc-process-log]."
  (let ((repo (status-repo s)))
    (completing-read s "Shell command in repository: " '() #:require-match #f #:history 'vc-shell
      #:accept (lambda (s c)
                 (let ((command (string-trim (candidate-text c))))
                   (request! (make-request-slot)
                             (lambda () (run-write! repo (list "-c" command) "Run shell command" #:program "sh" #:env #f))
                             (lambda (out)
                               (let ((lines (nonempty-lines out)))
                                 (message! s (if (null? lines) "Done" (string-append (last lines) "  ($ log)"))))
                               (refresh-repository! repo))
                             #:fail (lambda (e) (message! s (error-text e)))))))))

(define-command (vc-run-menu s n)
  "Show the run menu: a subcommand of git or jj, or a shell command."
  (vc-transient! s
    '("Run"
      ("Run in the repository's root" (suffix "!" "A git or jj subcommand" vc-run-tool) (suffix "s" "A shell command" vc-run-shell)
                                      (suffix "$" "Show the process log" vc-process-log)))))

;;; Dispatch: every menu, as magit-dispatch shows them.

(define-command (vc-dispatch s n)
  "Show every version control command that applies here, by key."
  (let ((repo (status-repo s)))
    (if (eq? (car repo) 'git)
        (vc-transient! s
          `("Git"
            ("Menus" (suffix "A" "Cherry-pick" vc-cherry-pick-menu) (suffix "b" "Branch" vc-branch-menu)
                     (suffix "c" "Commit" vc-commit-menu) (suffix "d" "Diff" vc-diff-menu) (suffix "f" "Fetch" vc-fetch-menu)
                     (suffix "F" "Pull" vc-pull-menu) (suffix "l" "Log" vc-log-menu) (suffix "m" "Merge" vc-merge-menu))
            ("" (suffix "P" "Push" vc-push-menu) (suffix "r" "Rebase" vc-rebase-menu) (suffix "t" "Tag" vc-tag-menu)
                (suffix "V" "Revert" vc-revert-menu) (suffix "X" "Reset" vc-reset-menu) (suffix "z" "Stash" vc-stash-menu)
                (suffix "!" "Run" vc-run-menu) (suffix "N" "Forge" vc-forge-menu))
            ("Changes at point" (suffix "s" "Stage" vc-stage) (suffix "u" "Unstage" vc-unstage) (suffix "k" "Discard" vc-discard-at-point)
                                (suffix "S" "Stage all" vc-stage-all) (suffix "U" "Unstage all" vc-unstage-all)
                                (suffix "e" "Resolve conflict" vc-conflicts-at-point
                                        ,(lambda (s) (let ((t (target-at (doc s) (point s)))) (git-conflict-target? (file-target t))))))
            ("View" (suffix "g" "Refresh" vc-status-refresh) (suffix "TAB" "Fold or show" vc-toggle-section)
                    (suffix "RET" "Visit" vc-visit-at-point) (suffix "=" "Patch at point" vc-diff-at-point)
                    (suffix "y" "Branches and tags" vc-show-refs) (suffix "$" "Process log" vc-process-log)
                    (suffix "q" "Quit" quit-window))))
        (vc-jj-dispatch s n))))

