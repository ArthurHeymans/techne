;; The revision a write names for the change COMMIT was shown as. A
;; change ID, so that jj's own snapshot, or another rewrite since, is
;; followed: moving a change is about the change, not what it held. One of
;; several commits of a divergent change is itself, while it is visible.
;; What discards or picks edits asks for the REVIEWED commit. jj itself
;; refuses the revision if it is not one any more when the write runs.
;; IDs are never bare: a bookmark can have any name, a commit's ID too.
(define (jj-write-rev repo commit #:reviewed [reviewed #t])
  (let* ((shown (string-append "commit_id(" commit ")"))
         (id (jj-read repo (list "log" "--no-graph" "-r" shown "-T" "change_id")))
         (change (string-append "change_id(" id ")"))
         ;; No ID: a commit collected as garbage since.
         (now (if (string=? id "") '()
                  (nonempty-lines (jj-read repo (list "log" "--no-graph" "-r" change "-T" "commit_id ++ \"\\n\"")))))
         (exactly (lambda (revset) (string-append "exactly(" revset ", 1)"))))
    (cond ((null? now) (error "This change is gone; refresh the graph"))
          ((pair? (cdr now))
           (if (member commit now) (exactly (string-append "::visible_heads() & " shown))
               (error "This change diverged since it was shown; choose one of its commits")))
          ((or (not reviewed) (string=? commit (car now))) (exactly change))
          (else (error "This change was rewritten since it was shown; look at it again")))))

;; The recorded commit of the change at point: a change's row, or the
;; change of the file, hunk or conflict at point.
(define (jj-change-at s)
  (let ((t (or (target-at (doc s) (point s)) (jj-patch-subject s))))
    (and t (case (target-kind t)
             ((vc-change vc-jj-conflict) (cadr (target-value t)))
             ((vc-jj-file) (cadr (target-value t)))
             ((vc-hunk) (let ((f (jj-file-target t))) (and f (cadr (target-value f)))))
             (else #f)))))

;; Marks and picks are items, plain data: (COMMIT CHANGE LABEL), a change
;; as shown, its whole change ID, #f where that is not known, and what to
;; call it; `follow-items!` adds LOST. Or a revset typed, a string.
(define (entry-item f)
  (list (jj-entry-commit f) (jj-entry-change-id f)
        ;; The commits of a divergent change share its ID.
        (if (jj-entry-divergent? f) (substring (jj-entry-commit f) 0 8) (jj-entry-change f))))

(define (jj-item-at s)
  (let ((commit (jj-change-at s)))
    (and commit
         (let ((f (find (lambda (f) (string=? (jj-entry-commit f) commit)) (graph-of s))))
           (if f (entry-item f) (list commit #f (substring commit 0 8)))))))

(define (item-label item) (if (string? item) item (caddr item)))
(define (item-lost? item) (and (pair? item) (pair? (cdddr item))))
(define (item-rev repo item)
  (if (string? item) item (jj-write-rev repo (car item) #:reviewed #f)))

(define (jj-marked s)
  (let ((b (session-buffer s)))
    (if (status-buffer? b) (or (hash-table-ref/default (buffer-state b) 'marks #f) '()) '())))

(define (set-marks! b marks)
  (hash-table-set! (buffer-state b) 'marks marks)
  (hash-table-set! (buffer-state b) 'marks-lost 0))

;; The marked changes, else the change at point.
(define (jj-sources s)
  (let ((marked (jj-marked s)))
    (if (pair? marked) marked (list (or (jj-item-at s) (error "Move to a Jujutsu change first"))))))

(define (clear-marks! s)
  (let ((b (session-buffer s)))
    (when (status-buffer? b) (set-marks! b '()))))

;; Call (F repo commit before rev) for the change at point. BEFORE is the
;; operation the write must follow, for the commit REVIEWED, else #f.
(define (with-jj-change s f #:reviewed [reviewed #f])
  (let* ((repo (current-jj-repo s))
         (commit (or (jj-change-at s) (error "Move to a Jujutsu change first"))))
    (request! (make-request-slot)
              (lambda ()
                (cons (and reviewed (jj-operation-id repo)) (jj-write-rev repo commit #:reviewed reviewed)))
              (lambda (resolved) (f repo commit (car resolved) (cdr resolved)))
              #:fail (lambda (e) (message! s (error-text e))))))

;; Resolve the marked changes, else the change at point, to revisions,
;; then call (F repo before revs commits).
(define (with-jj-changes s f #:reviewed [reviewed #f])
  (let ((repo (current-jj-repo s)) (commits (map car (jj-sources s))))
    (request! (make-request-slot)
              (lambda () (cons (and reviewed (jj-operation-id repo))
                               (map (lambda (c) (jj-write-rev repo c #:reviewed reviewed)) commits)))
              (lambda (resolved) (f repo (car resolved) (cdr resolved) commits))
              #:fail (lambda (e) (message! s (error-text e))))))

;; The changes the repository's graph shows, from whatever view of it.
(define (graph-of s)
  (let ((b (status-buffer (current-jj-repo s))))
    (filter jj-entry? (or (hash-table-ref/default (buffer-state b) 'summary #f) '()))))

;; A template making a line of JSON, an object of FIELDS: (NAME .
;; TEMPLATE). jj before 0.46 has no map to give its json().
(define (json-template fields)
  (string-append "\"{\" ++ "
                 (string-join (map (lambda (f) (string-append "\"" "\\\"" (car f) "\\\":\" ++ json(" (cdr f) ")")) fields) " ++ \",\" ++ ")
                 " ++ \"}\\n\""))

;; NAME as a revset symbol, quoted when it has to be.
(define (revset-symbol name)
  (if (every (lambda (c) (or (char-alphabetic? c) (char-numeric? c) (memv c '(#\_ #\/)))) (string->list name)) name
      (json->string name)))

(define (jj-bookmark-revsets repo)
  (map (lambda (line)
         (let ((e (string->json line)))
           (if (string? (dict-ref e "remote"))
               (string-append (revset-symbol (dict-ref e "name")) "@" (revset-symbol (dict-ref e "remote")))
               (revset-symbol (dict-ref e "name")))))
       (nonempty-lines
        (jj-read repo (list "bookmark" "list" "--all-remotes" "-T"
                            (string-append "if(!remote || remote != \"git\", " (json-template '(("name" . "name") ("remote" . "remote"))) ")"))))))

;; Give DELIVER what a revision can be chosen from: the bookmarks, then
;; the changes of the graph, each with the item it stands for.
(define (revision-candidates s deliver)
  (let ((repo (current-jj-repo s)) (graph (graph-of s)))
    (request! (make-request-slot) (lambda () (jj-bookmark-revsets repo))
      (lambda (bookmarks)
        (deliver (append (map (lambda (b) (candidate b #:annotation "bookmark" #:target b)) bookmarks)
                         (map (lambda (r)
                                (candidate (string-append (jj-entry-change r) "  "
                                                          (let ((d (jj-entry-description r))) (if (string=? d "") "(no description)" (label d))))
                                           #:annotation (substring (jj-entry-commit r) 0 8) #:target (entry-item r)))
                              graph))))
      #:fail (lambda (e) (message! s (error-text e))))))

;;; Menus that pick changes in the graph: the graph stays live, each pick
;;; is tagged there, and the command to run is spelt out. What to act on
;;; starts as the marked changes, else the one at point.

;; The tag and face of what each flag picked.
(define %pick-tags
  '(("-s" "SOURCE" vc.source) ("-b" "BRANCH" vc.source) ("-r" "CHANGE" vc.source) ("-f" "FROM" vc.source)
    ("-o" "ONTO" vc.destination) ("-A" "AFTER" vc.destination) ("-B" "BEFORE" vc.destination) ("-t" "INTO" vc.destination)))

(define %pick-moves
  '(("n" . vc-next-item) ("p" . vc-previous-item) ("j" . vc-next-item) ("k" . vc-previous-item)
    ("<down>" . vc-next-item) ("<up>" . vc-previous-item) ("C-n" . vc-next-item) ("C-p" . vc-previous-item)
    ("M-n" . vc-next-section) ("M-p" . vc-previous-section) ("TAB" . vc-toggle-section)
    ("M-<" . beginning-of-buffer) ("M->" . end-of-buffer) ("G" . end-of-buffer)))

;; The runs that tag COMMIT in the graph with what PICKS has it as.
(define (pick-runs picks commit)
  (append-map (lambda (tag)
                (if (assoc commit (filter pair? (hash-table-ref/default picks (car tag) '())))
                    (list (list (string-append " " (cadr tag) " ") (caddr tag)) " ") '()))
              (if picks %pick-tags '())))

;; What FLAGS picked in PICKS, as (FLAG . ITEM).
(define (picked-as picks flags)
  (append-map (lambda (flag) (map (lambda (item) (cons flag item)) (hash-table-ref/default picks flag '()))) flags))

;; The same, or the change at point as FLAG's, unless it is one of TAKEN.
(define (picked-or-point s picks flags flag taken)
  (let ((picked (picked-as picks flags)) (at (jj-item-at s)))
    (cond ((pair? picked) picked)
          ((and at (not (assoc (car at) (filter pair? (map cdr taken))))) (list (cons flag at)))
          (else '()))))

;; Open the menu TITLE GROUPS. INITIAL is picks, (FLAG . ITEMS). (PLAN s
;; picks) is the picks a command would use, (FLAG . ITEM) each, or text
;; saying what is missing; (SHOWN plan) the command they make. A `run`
;; entry's action gets the session, the switches and the plan shown.
(define (jj-pick-menu! s title groups initial plan shown)
  (let* ((b (session-buffer s)) (picks (make-hash-table))
         (show! (lambda (value)
                  (when (status-buffer? b)
                    (hash-table-set! (buffer-state b) 'picks value)
                    (render-status! b)))))
    (for-each (lambda (pick) (hash-table-set! picks (car pick) (cdr pick))) initial)
    (show! picks)
    (vc-transient! s (cons title groups)
      #:picker (make-vc-picker picks
                 (lambda (s) (or (jj-item-at s) (error "Move to a change first")))
                 revision-candidates
                 item-label
                 (lambda (s args)
                   (let ((plan (plan s picks)) (lost (find item-lost? (append-map values (hash-table-values picks)))))
                     (cond (lost (cons #f (string-append (item-label lost) " left the log or diverged; pick again")))
                           ((string? plan) (cons #f plan))
                           (else (cons plan (string-join (cons (shown plan) args) " "))))))
                 (lambda () (show! picks))
                 (lambda () (show! #f))
                 %pick-moves
                 "a pick's flag, typed out, reads a bookmark or revset"))
    picks))

(define (shown-picks plan)
  (string-join (append-map (lambda (pick) (list (car pick) (item-label (cdr pick)))) plan) " "))

;; A menu whose command is jj VERB with its picks as arguments: those of
;; the flags WHAT, then WHERE. With DEFAULT, a flag, the change point
;; moved to is picked for it. NEEDED is for when nothing says where: text
;; asking for it, or the picks to run with, (FLAG . ITEM) each. RET runs
;; the command, and so does KEY, the menu's own, unless that is #f.
(define (jj-verb-menu! s verb title key groups initial what where #:default [default #f] #:needed [needed '()])
  (let* ((repo (current-jj-repo s))
         (run-plan (lambda (s args plan) (jj-run-picks! s repo verb plan args))))
    (jj-pick-menu! s title
      (append groups `(("Do" (run "RET" ,title ,run-plan) ,@(if key `((run ,key ,title ,run-plan)) '())
                             (clear "c" "Clear the picks"))))
      initial
      (lambda (s picks)
        (let* ((sources (picked-as picks what))
               (places (if default (picked-or-point s picks where default sources) (picked-as picks where))))
          (cond ((null? sources) "Pick what to act on")
                ((pair? places) (append sources places))
                ((string? needed) needed)
                (else (append sources needed)))))
      (lambda (plan) (string-append "jj " verb " " (shown-picks plan))))))

(define (jj-run-picks! s repo verb plan args)
  (jj-write! s repo #f
             (lambda ()
               (append (list verb)
                       (append-map (lambda (pick) (list (car pick) (item-rev repo (cdr pick)))) plan)
                       args))
             #:after (lambda () (clear-marks! s))))

(define %place-picks
  '("Where" (pick "o" "Onto" "-o" where #t) (pick "a" "After" "-A" where #t) (pick "B" "Before" "-B" where #t)))
(define %immutable-switch '(switch "-I" "Rewrite immutable changes" "--ignore-immutable"))

(define-command (vc-jj-filter s n)
  "Show the changes of a revset in the Jujutsu graph."
  (let ((b (current-status s)))
    (current-jj-repo s)
    (completing-read s "Jujutsu revset: " '() #:require-match #f #:history 'vc-jj-revset
      #:initial (or (hash-table-ref/default (buffer-state b) 'shown-revset #f) "")
      #:accept (lambda (_ c)
                 (let ((text (string-trim (candidate-text c))))
                   (refresh! b #:revset (if (string=? text "") 'default text)))))))

(define (set-revset! s revset)
  (refresh! (current-status s) #:revset revset))

(define-command (vc-jj-log-default s n) "Show the changes jj log shows, as you configured it." (set-revset! s 'default))
(define-command (vc-jj-log-all s n) "Show every visible change." (set-revset! s "all()"))
(define-command (vc-jj-log-mine s n) "Show the changes you authored." (set-revset! s "mine() | @"))
(define-command (vc-jj-log-trunk s n) "Show the changes from trunk to the working copy and its heads." (set-revset! s "trunk()::@ | trunk()::visible_heads() | trunk()"))
(define-command (vc-jj-log-bookmarks s n) "Show the bookmarked changes and the working copy." (set-revset! s "bookmarks() | remote_bookmarks() | @"))

(define-command (vc-jj-more s n)
  "Show twice as many changes in the graph."
  (let* ((b (current-status s)) (st (buffer-state b)))
    (hash-table-set! st 'limit (* 2 (hash-table-ref/default st 'limit %jj-limit)))
    (refresh! b)))

(define-command (vc-jj-log-menu s n)
  "Show the menu of revsets the graph shows."
  (vc-transient! s
    '("Jujutsu log"
      ("Revset" (suffix "l" "As jj log" vc-jj-log-default) (suffix "a" "All changes" vc-jj-log-all)
                (suffix "m" "Mine" vc-jj-log-mine) (suffix "t" "From trunk" vc-jj-log-trunk) (suffix "b" "Bookmarks" vc-jj-log-bookmarks))
      ("Other" (suffix "/" "A revset" vc-jj-filter) (suffix "+" "More changes" vc-jj-more)))))

(define-command (vc-jj-describe s n)
  "Edit the description of the change at point in a message buffer."
  (let ((origin (session-buffer s)))
    (with-jj-change s
      (lambda (repo commit before rev)
        (request! (make-request-slot)
                  (lambda () (cons (jj-read repo (list "log" "--no-graph" "-r" commit "-T" "description"))
                                   (target-diff (target 'vc-change (list repo commit)))))
                  (lambda (data)
                    (guard (e (#t (message! s (error-text e))))
                      (open-vc-draft! s repo origin 'describe rev (car data) (cons (car data) rev)
                                      (target 'vc-change (list repo commit)) (cdr data))))
                  #:fail (lambda (e) (message! s (error-text e))))))))

(define (jj-working-copy-id repo) (jj-read repo '("log" "--no-graph" "-r" "@" "-T" "commit_id")))

(define-command (vc-jj-commit s n)
  "Describe the working-copy change and start a new one on it."
  (let* ((repo (current-jj-repo s)) (origin (session-buffer s)))
    (request! (make-request-slot)
              (lambda ()
                (let* ((commit (jj-working-copy-id repo))
                       (rev (jj-write-rev repo commit)))
                  (list rev commit
                        (jj-read repo (list "log" "--no-graph" "-r" commit "-T" "description"))
                        (target-diff (target 'vc-change (list repo commit))))))
              (lambda (data)
                (guard (e (#t (message! s (error-text e))))
                  (open-vc-draft! s repo origin 'jj-commit (car data) (caddr data) (cadr data)
                                  (target 'vc-change (list repo (cadr data))) (cadddr data))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define (jj-new! s args-for)
  (with-jj-changes s
    (lambda (repo before revs commits)
      (clear-marks! s)
      (jj-write! s repo before (args-for revs)))))

(define (new-args s)
  (let ((message (vc-transient-value s "--message=")))
    (append (if (vc-transient-arg? s "--no-edit") '("--no-edit") '())
            (if message (list "-m" message) '()))))

(define-command (vc-jj-new s n)
  "Start a new change on the change at point, or on the marked ones.
On several marked changes, it merges them."
  (let ((args (new-args s)))
    (jj-new! s (lambda (revs) (append '("new") args revs)))))

(define-command (vc-jj-new-after s n)
  "Insert a new change after the change at point, before its children."
  (let ((args (new-args s)))
    (jj-new! s (lambda (revs) (append '("new") args (append-map (lambda (r) (list "--insert-after" r)) revs))))))

(define-command (vc-jj-new-before s n)
  "Insert a new change before the change at point, after its parents."
  (let ((args (new-args s)))
    (jj-new! s (lambda (revs) (append '("new") args (append-map (lambda (r) (list "--insert-before" r)) revs))))))

(define-command (vc-jj-new-merge s n)
  "Start a new change merging the marked changes and the change at point."
  (let ((args (new-args s)) (marks (jj-marked s)) (at (jj-item-at s)) (repo (current-jj-repo s)))
    (when (null? marks) (error "Mark the changes to merge with m first"))
    (let ((items (if (and at (not (assoc (car at) marks))) (append marks (list at)) marks)))
      (jj-write! s repo #f (lambda () (append '("new") args (map (lambda (i) (item-rev repo i)) items)))
                 #:after (lambda () (clear-marks! s))))))

(define-command (vc-jj-new-menu s n)
  "Show the menu for new changes."
  (vc-transient! s
    '("New change"
      ("Arguments" (switch "-n" "Don't edit the new change" "--no-edit")
                   (option "-m" "Description" "--message="))
      ("New change" (suffix "o" "On the change at point, or the marked" vc-jj-new)
                    (suffix "a" "Inserted after it" vc-jj-new-after)
                    (suffix "b" "Inserted before it" vc-jj-new-before)
                    (suffix "m" "Merging the marked and point" vc-jj-new-merge)))))

(define-command (vc-jj-edit s n)
  "Make the change at point the working-copy change; u undoes it."
  (with-jj-change s
    (lambda (repo commit before rev)
      (jj-write! s repo before (list "edit" rev)))))

(define-command (vc-jj-abandon s n)
  "Abandon the change at point, or the marked ones, after asking."
  (with-jj-changes s
    (lambda (repo before revs commits)
      (vc-y-or-n s (string-append "Abandon " (if (= 1 (length commits)) (substring (car commits) 0 8)
                                                 (string-append (number->string (length commits)) " changes"))
                                  " and rebase their descendants?")
        (lambda () (jj-write! s repo before (cons "abandon" revs)
                              #:check-files #t #:after (lambda () (clear-marks! s))))))
    #:reviewed #t))

(define-command (vc-jj-duplicate-menu s n)
  "Copy changes: onto the same parents, or where you pick in the graph."
  (jj-verb-menu! s "duplicate" "Duplicate" "y"
    `(("What" (pick "r" "Change" "-r" what #t)) ,%place-picks)
    `(("-r" . ,(jj-sources s))) '("-r") '("-o" "-A" "-B")))

(define-command (vc-jj-revert-menu s n)
  "Undo changes in new ones, before the working copy or where you pick."
  (jj-verb-menu! s "revert" "Revert" "V"
    `(("What" (pick "r" "Change" "-r" what #t)) ,%place-picks)
    `(("-r" . ,(jj-sources s))) '("-r") '("-o" "-A" "-B") #:needed '(("-B" . "@"))))

(define-command (vc-jj-absorb s n)
  "Move each edit of the change at point into an ancestor, as jj absorb.
That is the ancestor that last changed its lines."
  (with-jj-change s
    (lambda (repo commit before rev)
      (jj-write! s repo before (list "absorb" "--from" rev) #:check-files #t))
    #:reviewed #t))

(define-command (vc-jj-undo s n)
  "Undo the last Jujutsu operation; U redoes it."
  (let ((repo (current-jj-repo s)))
    (request! (make-request-slot) (lambda () (jj-operation-id repo))
              (lambda (before) (jj-write! s repo before '("undo") #:after (lambda () (message! s "Undone · U redoes"))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-redo s n)
  "Redo the Jujutsu operation last undone."
  (let ((repo (current-jj-repo s)))
    (request! (make-request-slot) (lambda () (jj-operation-id repo))
              (lambda (before) (jj-write! s repo before '("redo") #:after (lambda () (message! s "Redone"))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-mark s n)
  "Mark the change at point, or unmark it, for the next command."
  (let* ((b (current-status s)) (st (buffer-state b)) (t (target-at (doc s) (point s))))
    (unless (and t (eq? (target-kind t) 'vc-change)) (error "Move to a change in the graph"))
    (let* ((item (jj-item-at s)) (marks (jj-marked s)))
      (set-marks! b (if (assoc (car item) marks) (remove (lambda (i) (string=? (car i) (car item))) marks)
                        (append marks (list item))))
      (render-status! b)
      (step-item! s 1)
      (message! s (string-append (number->string (length (hash-table-ref st 'marks))) " marked · M unmarks all")))))

(define-command (vc-jj-unmark-all s n)
  "Unmark every change."
  (let ((b (current-status s)))
    (set-marks! b '())
    (render-status! b)
    (message! s "Nothing marked")))

;; Run (F path files options check) for the file, hunk or selected lines
;; at point: OPTIONS select the hunk for a diff editor, CHECK refuses a
;; patch that changed since it was shown. For a whole file, OPTIONS are
;; empty; for a change, F gets #f.
(define (jj-selection-from s base f) (jj-selection s f #:base base))

(define (jj-selection s f #:base [base 'left])
  (let* ((b (session-buffer s)) (selected (selected-patch-lines s b))
         (t (if selected (first-hunk selected) (or (target-at (doc s) (point s)) (jj-patch-subject s))))
         (file (jj-file-target t)))
    (cond ((not file) (if selected (error "Select lines in a single file patch") (f #f #f '() #f)))
          ((not (list-ref (target-value file) 4)) (error "Renames and copies are rewritten with their whole change"))
          ((and t (eq? (target-kind t) 'vc-hunk))
           (let* ((data (target-value t)) (shown (cadr data))
                  ;; A split or squash keeps the selection on the parent's
                  ;; side; a restore takes it out of the change's: jj shows
                  ;; restore -i the change as its left side.
                  (patch (if selected (partial-index-patch t selected (eq? base 'left)) (caddr data)))
                  (header (string-split (caddr data) "\n")))
             (unless (and (pair? (cdr header)) (or (string-suffix? " 100644" (cadr header)) (string-suffix? " 100755" (cadr header))))
               (error "Hunk selection needs a regular text file without a mode change"))
             (f (caddr (target-value file)) (cadddr (target-value file))
                (jj-hunk-options (caddr (target-value file)) patch #:base 'left #:reverse (and (eq? base 'right) (not selected)))
                (lambda () (unless (string=? shown (target-diff file)) (error "The patch changed; look at it again"))))))
          (else (f (caddr (target-value file)) (cadddr (target-value file)) '() #f)))))

(define (jj-patch-back-after-write s)
  (and (jj-patch-subject s)
       (let ((view (pane-view s)))
         (lambda () (when (view=? view (pane-view s)) (vc-close-patch s 1))))))

(define (jj-rewrite-target s)
  (or (target-at (doc s) (point s)) (jj-patch-subject s)))

(define (jj-rewrite-at-point? s)
  (let* ((target (jj-rewrite-target s)) (file (jj-file-target target)))
    (and (jj-change-at s) (or (not file) (list-ref (target-value file) 4)))))

(define (jj-scope-label s)
  (let* ((target (jj-rewrite-target s)) (file (jj-file-target target)) (source (jj-change-at s)))
    (cond ((and file (not (list-ref (target-value file) 4))) "Rename/copy: inspect only")
          ((and file (region-active? s)) (string-append "Selected lines · " (label (caddr (target-value file)))))
          ((and file (eq? (target-kind target) 'vc-hunk)) (string-append "Hunk at point · " (label (caddr (target-value file)))))
          (file (string-append "Whole file · " (label (caddr (target-value file)))))
          (source (string-append "Whole change · " (substring source 0 8)))
          (else "No Jujutsu change at point"))))

;;; Squash. Its targets are settled before anything is asked or written:
;;; (INTO FROM ...), items of single changes, whatever revset or bookmark
;;; named them. A message buffer keeps them, as data.

(define (jj-resolved repo rev)
  (map (lambda (line) (string-split line "\t"))
       (nonempty-lines (jj-read repo (list "log" "--no-graph" "-r" rev "-T"
                                           "commit_id ++ \"\\t\" ++ change_id ++ \"\\t\" ++ change_id.shortest(8) ++ \"\\n\"")))))

;; INTO is an item, or #f for the parent of what SOURCES are.
(define (squash-targets repo sources into)
  (let* ((from (delete-duplicates (append-map (lambda (item) (jj-resolved repo (item-rev repo item))) sources)))
         (revs (map (lambda (item) (string-append "(" (item-rev repo item) ")")) from))
         (to (cond ((null? from) (error "Nothing to squash"))
                   (into (jj-resolved repo (item-rev repo into)))
                   (else (jj-resolved repo (string-append "parents(roots(" (string-join revs " | ") "))"))))))
    (cond ((null? to) (error "There is no change to squash into"))
          ((pair? (cdr to)) (error (if into "The destination names several changes; pick one"
                                       "There are several parents; pick the one to squash into with t")))
          ((assoc (caar to) from) (error "A change cannot be squashed into itself")))
    (cons (car to) from)))

(define (squash-args repo targets args)
  (append '("squash") (append-map (lambda (item) (list "--from" (item-rev repo item))) (cdr targets))
          (list "--into" (item-rev repo (car targets))) args))

(define (jj-descriptions repo rev)
  (map string->json (nonempty-lines (jj-read repo (list "log" "--no-graph" "-r" rev "-T" "json(description) ++ \"\\n\"")))))

;; The descriptions of ITEMS, each once.
(define (item-messages repo items)
  (delete-duplicates (filter (lambda (d) (not (string=? d "")))
                             (append-map (lambda (item) (jj-descriptions repo (item-rev repo item))) items))))

(define (join-messages messages) (string-join messages "\n"))

;; Squash whole changes. Where jj would open an editor on the joined
;; descriptions, a message buffer does; none is dropped unasked.
(define (jj-squash-changes! s repo sources into args #:after [done #f])
  (let ((origin (if (jj-patch-subject s) (status-buffer repo) (session-buffer s)))
        ;; With either, jj has the message: no description is given up.
        (settled? (or (member "--use-destination-message" args) (member "--keep-emptied" args))))
    (request! (make-request-slot)
      (lambda ()
        (let* ((targets (squash-targets repo sources into)) (messages (if settled? '() (item-messages repo targets))))
          (if (and (pair? messages) (pair? (cdr messages)))
              (let ((source (target 'vc-change (list repo (car (cadr targets))))))
                (list targets (join-messages messages) source (target-diff source)))
              (append (squash-args repo targets args)
                      (cond (settled? '()) ((null? messages) '("-m" "")) (else (list "-m" (chomp (car messages)))))))))
      (lambda (found)
        (guard (e (#t (message! s (error-text e))))
          (if (pair? (car found))
              (open-vc-draft! s repo origin 'squash (car found) (cadr found) (list (cadr found) (car found) args) (caddr found) (cadddr found))
              (jj-write! s repo #f found #:after (lambda () (clear-marks! s) (when done (done)))))))
      #:fail (lambda (e) (message! s (error-text e)) (refresh-repository! repo)))))

;; Move the part SELECTION, (path files options check) of `jj-selection`,
;; of the change SOURCE. Its description stays with it, even once empty.
(define (jj-squash-part! s repo source into args selection #:after [done #f])
  (request! (make-request-slot)
    (lambda ()
      (let ((before (jj-operation-id repo)) (targets (squash-targets repo (list source) into))
            (unless-set (lambda (switch) (if (member switch args) '() (list switch)))))
        ;; Raises unless the change is what was shown.
        (jj-write-rev repo (car source))
        (cons before
              (append (squash-args repo targets args)
                      (if (null? (item-messages repo (cdr targets))) '() (unless-set "--keep-emptied"))
                      (unless-set "--use-destination-message")
                      (caddr selection) (cons "--" (cadr selection))))))
    (lambda (found)
      (jj-write! s repo (car found) (cdr found) #:check-files #t #:check (cadddr selection) #:after done))
    #:fail (lambda (e) (message! s (error-text e)) (refresh-repository! repo))))

(define-command (vc-jj-squash-menu s n)
  "Move edits into another change: the parent, or one picked in the graph.
What moves is the selected lines, hunk or file at point, else the marked
changes or the one at point. Moving point to another change picks it."
  (let* ((repo (current-jj-repo s)) (selection (jj-selection s list)) (part? (and (car selection) #t))
         (scope (jj-scope-label s)) (done (jj-patch-back-after-write s))
         (sources (if part? (list (or (jj-item-at s) (error "Move to a Jujutsu change first"))) (jj-sources s)))
         (squash (lambda (s args plan)
                   (let ((from (map cdr (remove (lambda (p) (string=? (car p) "-t")) plan)))
                         (into (let ((p (assoc "-t" plan))) (and p (cdr p)))))
                     (if part? (jj-squash-part! s repo (car from) into args selection #:after done)
                         (jj-squash-changes! s repo from into args #:after done))))))
    (jj-pick-menu! s "Squash"
      `((,(if part? scope "What") ,@(if part? '() '((pick "f" "From" "-f" what #t))))
        ("Where" (pick "t" "Into, else the parent" "-t" where #f))
        ("Options" (switch "-k" "Keep the emptied source" "--keep-emptied")
                   (switch "-u" "Use only the destination's message" "--use-destination-message") ,%immutable-switch)
        ("Do" (run "s" "Squash" ,squash) (run "RET" "Squash" ,squash) (clear "c" "Clear the picks")))
      `(("-f" . ,sources))
      (lambda (s picks)
        (let ((from (if part? (map (lambda (i) (cons "-f" i)) sources) (picked-as picks '("-f")))))
          (if (null? from) "Pick what to squash"
              (append from (picked-or-point s picks '("-t") "-t" from)))))
      (lambda (plan)
        (string-append "jj squash " (shown-picks plan)
                       (if (assoc "-t" plan) ""
                           (string-append " -t parents(roots(" (string-join (map (lambda (p) (item-label (cdr p))) plan) " | ") "))"))
                       (if part? (string-append "  " scope) ""))))))

(define-command (vc-jj-split-menu s n)
  "Review what would be split out before choosing a description."
  (vc-transient! s
    `("Split · put edits into a new change before this one"
      (,(jj-scope-label s) (suffix "s" ,(if (jj-file-target (jj-rewrite-target s)) "Split this selection…" "Choose whole files…")
                                   vc-jj-split ,jj-rewrite-at-point?))
      ("Browse" (suffix "F" "Browse files and hunks first" vc-jj-files ,jj-change-at)))))

(define-command (vc-jj-split s n)
  "Split the file, hunk or lines at point out of their change.
They go into a change before it, with a description read. On a change,
the files to split out are read, one after another."
  (let ((repo (current-jj-repo s)) (done (jj-patch-back-after-write s)))
    (jj-selection s
      (lambda (path files options check)
        (let* ((commit (or (jj-change-at s) (error "Move to a change, file or hunk first")))
               (split (lambda (files options check)
                        (read-name s (string-append "Description of the part split out of " (substring commit 0 8) ": ")
                          (lambda (message)
                            (request! (make-request-slot) (lambda () (cons (jj-operation-id repo) (jj-write-rev repo commit)))
                                      (lambda (r)
                                        (jj-write! s repo (car r) (append (list "split" "-r" (cdr r) "-m" message) options (cons "--" files))
                                                   #:check-files #t #:check check #:after done))
                                      #:fail (lambda (e) (message! s (error-text e)))))))))
          (if path (split files options check)
              (request! (make-request-slot) (lambda () (jj-file-entries repo commit))
                        (lambda (entries) (read-split-files s entries '() (lambda (chosen) (split chosen '() #f))))
                        #:fail (lambda (e) (message! s (error-text e))))))))))

;; Read files among ENTRIES until "Done"; (F files), exact paths.
(define %split-done "· Done: split these out")

(define (read-split-files s entries chosen f)
  (let ((left (filter (lambda (e) (not (member (exact-jj-file (dict-ref e "path")) chosen))) entries)))
    (if (null? left) (if (null? chosen) (message! s "No changed files to split") (f chosen))
        (completing-read s (if (null? chosen) "Split out file: "
                               (string-append "Also split out (" (number->string (length chosen)) " chosen): "))
          (append (if (null? chosen) '() (list %split-done)) (map (lambda (e) (dict-ref e "path")) left))
          #:accept (lambda (s c)
                     (let ((path (candidate-text c)))
                       (cond ((string=? path %split-done) (f chosen))
                             ((find (lambda (e) (string=? (dict-ref e "path") path)) left)
                              (read-split-files s entries (append chosen (list (exact-jj-file path))) f))
                             (else (message! s (string-append "Not a file of this change: " (label path)))))))))))

(define-command (vc-jj-restore s n)
  "Discard the file, hunk or lines at point from their change, if sure.
On a change, discard all its edits."
  (let ((repo (current-jj-repo s)))
    (jj-selection-from s 'right
      (lambda (path files options check)
        (let ((commit (or (jj-change-at s) (error "Move to a change, file or hunk first"))))
          (vc-y-or-n s (string-append "Discard " (cond ((not path) "every edit of")
                                                       ((null? options) (string-append (label path) " in"))
                                                       (else (string-append "the selection of " (label path) " in")))
                                      " " (substring commit 0 8) "?")
            (lambda ()
              (request! (make-request-slot) (lambda () (cons (jj-operation-id repo) (jj-write-rev repo commit)))
                        (lambda (r)
                          (jj-write! s repo (car r) (append (list "restore" "--changes-in" (cdr r)) options (if path (cons "--" files) '()))
                                     #:check-files #t #:check check))
                        #:fail (lambda (e) (message! s (error-text e)))))))))))

(define-command (vc-jj-rebase-menu s n)
  "Move changes: pick what and where in the graph.
Moving point to another change is enough to rebase onto it."
  (letrec* ((repo (current-jj-repo s))
            (onto-trunk (lambda (s args)
                          (let ((sources (map cdr (picked-as picks '("-s" "-r" "-b")))))
                            (if (null? sources) (message! s "Pick what to rebase")
                                (jj-run-picks! s repo "rebase" (append (map (lambda (i) (cons "-b" i)) sources) '(("-o" . "trunk()"))) args)))))
            (picks (jj-verb-menu! s "rebase" "Rebase" #f
                     `(("What" (pick "s" "Change and its descendants" "-s" what #t) (pick "r" "Change alone" "-r" what #t)
                               (pick "b" "Its whole branch" "-b" what #t))
                       ,%place-picks
                       ("Options" (switch "-e" "Skip changes it empties" "--skip-emptied")
                                  (switch "-p" "Simplify parents" "--simplify-parents") ,%immutable-switch)
                       ("Shortcut" (suffix "u" "Branch onto trunk" ,onto-trunk)))
                     `(("-s" . ,(jj-sources s))) '("-s" "-r" "-b") '("-o" "-A" "-B")
                     #:default "-o" #:needed "Move to the destination, or pick it: o onto, a after, B before")))
    picks))

(define (bookmarks-at repo rev)
  (nonempty-lines (jj-read repo (list "bookmark" "list" "-r" rev "-T" "if(remote, \"\", name ++ \"\\n\")"))))

(define-command (vc-jj-bookmark s n)
  "Set a bookmark, new or existing, to the change at point."
  (let ((backwards (vc-transient-arg? s "--allow-backwards")))
    (with-jj-change s
      (lambda (repo commit before rev)
        (request! (make-request-slot)
                  (lambda () (nonempty-lines (jj-read repo '("bookmark" "list" "-T" "if(remote, \"\", name ++ \"\\n\")"))))
                  (lambda (names)
                    (completing-read s (string-append "Bookmark at " (substring commit 0 8) ": ") names #:require-match #f
                      #:accept (lambda (s c)
                                 (let ((name (string-trim (candidate-text c))))
                                   (when (string=? name "") (error "Enter a bookmark name"))
                                   (jj-write! s repo before (append (list "bookmark" "set" "-r" rev)
                                                                    (if backwards '("--allow-backwards") '())
                                                                    (list "--" name)))))))
                  #:fail (lambda (e) (message! s (error-text e))))))))

(define (read-bookmark s prompt f #:remote [remote #f])
  (let ((repo (current-jj-repo s)) (at (jj-change-at s)))
    (request! (make-request-slot)
              (lambda ()
                (let ((all (nonempty-lines (jj-read repo (append '("bookmark" "list") (if remote '("--all-remotes") '())
                                                                 (list "-T" (if remote "if(remote && remote != \"git\", name ++ \"@\" ++ remote ++ \"\\n\", \"\")"
                                                                                "if(remote, \"\", name ++ \"\\n\")")))))))
                  (if at (let ((here (bookmarks-at repo at))) (append (filter (lambda (b) (member b all)) here) (remove (lambda (b) (member b here)) all)))
                      all)))
              (lambda (names)
                (if (null? names) (message! s "No bookmarks")
                    (completing-read s prompt names #:accept (lambda (s c) (f repo (candidate-text c))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define (read-bookmark-from s prompt remote f) (read-bookmark s prompt f #:remote remote))

(define (bookmark-command! s args-of prompt #:remote [remote #f])
  (read-bookmark-from s prompt remote
    (lambda (repo name)
      (request! (make-request-slot) (lambda () (jj-operation-id repo))
                (lambda (before) (jj-write! s repo before (args-of name)))
                #:fail (lambda (e) (message! s (error-text e)))))))

(define-command (vc-jj-bookmark-delete s n)
  "Delete a bookmark, here and, on the next push, on its remotes."
  (bookmark-command! s (lambda (name) (list "bookmark" "delete" "--" name)) "Delete bookmark: "))

(define-command (vc-jj-bookmark-forget s n)
  "Forget a bookmark here, leaving its remotes as they are."
  (bookmark-command! s (lambda (name) (list "bookmark" "forget" "--" name)) "Forget bookmark: "))

(define-command (vc-jj-bookmark-rename s n)
  "Rename a bookmark."
  (read-bookmark s "Rename bookmark: "
    (lambda (repo old)
      (read-name-initial s (string-append "Rename " (label old) " to: ") old
        (lambda (new)
          (request! (make-request-slot) (lambda () (jj-operation-id repo))
                    (lambda (before) (jj-write! s repo before (list "bookmark" "rename" "--" old new)))
                    #:fail (lambda (e) (message! s (error-text e)))))))))

(define-command (vc-jj-bookmark-track s n)
  "Track a remote bookmark, making a local one that follows it."
  (bookmark-command! s (lambda (name) (list "bookmark" "track" "--" name)) "Track remote bookmark: " #:remote #t))

(define-command (vc-jj-bookmark-untrack s n)
  "Stop tracking a remote bookmark."
  (bookmark-command! s (lambda (name) (list "bookmark" "untrack" "--" name)) "Untrack remote bookmark: " #:remote #t))

(define-command (vc-jj-bookmark-menu s n)
  "Show the bookmark menu."
  (vc-transient! s
    '("Bookmark"
      ("Arguments" (switch "-B" "Allow moving backwards or sideways" "--allow-backwards"))
      ("At point" (suffix "b" "Set, new or existing" vc-jj-bookmark) (suffix "s" "Set, new or existing" vc-jj-bookmark))
      ("Do" (suffix "d" "Delete" vc-jj-bookmark-delete) (suffix "f" "Forget" vc-jj-bookmark-forget)
            (suffix "r" "Rename" vc-jj-bookmark-rename))
      ("Remote" (suffix "t" "Track" vc-jj-bookmark-track) (suffix "u" "Untrack" vc-jj-bookmark-untrack)))))

(define (exact-jj-file path)
  (string-append "root-file:" (json->string path)))

(define (jj-file-entries repo commit)
  (map string->json
       (nonempty-lines
        (jj-read repo (list "diff" "-r" commit "-T"
                            (json-template '(("path" . "path") ("source" . "source.path()") ("status" . "status_char"))))))))

(define-mode vc-jj-files-mode
  "Browse the changed files of an exact recorded Jujutsu change."
  #:parent 'special-mode
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("n" vc-next-item) ("p" vc-previous-item) ("RET" vc-jj-file-diff) ("=" vc-jj-file-diff)
           ("s" vc-jj-squash-file) ("S" vc-jj-split-file) ("k" vc-jj-restore-file) ("h" vc-jj-hunks)
           ("?" vc-jj-files-dispatch) ("q" vc-jj-files-return))
  #:normal '(("n" vc-next-item) ("p" vc-previous-item) ("RET" vc-jj-file-diff) ("=" vc-jj-file-diff)
             ("s" vc-jj-squash-file) ("S" vc-jj-split-file) ("k" vc-jj-restore-file) ("h" vc-jj-hunks)
             ("?" vc-jj-files-dispatch) ("q" vc-jj-files-return)))

(define-command (vc-jj-files-dispatch s n)
  "Choose an action in the Jujutsu changed-file list."
  (let* ((t (target-at (doc s) (point s)))
         (commands (append (if t '(("RET  Inspect recorded patch" . vc-jj-file-diff)) '())
                           (if (and t (list-ref (target-value t) 4))
                               '(("s  Squash file into another change" . vc-jj-squash-file)
                                 ("S  Split file into its own change" . vc-jj-split-file)
                                 ("h  Select an individual text hunk" . vc-jj-hunks)
                                 ("k  Restore file from parents" . vc-jj-restore-file)) '())
                           '(("n  Next file" . vc-next-item) ("p  Previous file" . vc-previous-item)
                             ("q  Back to graph" . vc-jj-files-return)))))
    (vc-choose-command s "Jujutsu files: " commands)))

(define-command (vc-jj-files s n)
  "List changed files for the recorded Jujutsu change at point."
  (let ((origin (session-buffer s)) (repo (current-jj-repo s)))
    (let ((commit (or (jj-change-at s) (error "Move to a Jujutsu change first"))))
      (request! (make-request-slot) (lambda () (jj-file-entries repo commit))
                (lambda (files)
                  (let* ((name (string-append "*jj files " commit " " (cadr repo) "*"))
                         (b (or (buffer-named name)
                                (make-generated-buffer! name (make-presentation) 'vc-jj-files-mode #:state (make-hash-table))))
                         (st (buffer-state b)))
                    (hash-table-set! st 'origin origin)
                    (hash-table-set! st 'repo repo)
                    (hash-table-set! st 'rows
                      (present! (buffer-document b)
                        (append (list (row (list (list (string-append "Files of recorded change " (substring commit 0 8)) 'heading)) #:key 'head)
                                      (row (list (list "RET patch · h hunks · s squash file · S split file · k restore · ? commands · q graph" 'shadow)) #:key 'keys))
                                (if (null? files) (list (row "No changed files" #:key 'empty))
                                    (map (lambda (entry)
                                           (let* ((path (dict-ref entry "path")) (source (dict-ref entry "source"))
                                                  (status (dict-ref entry "status"))
                                                  (paired? (member status '("R" "C")))
                                                  (paths (if (and paired? (not (string=? path source))) (list source path) (list path))))
                                             (row (list (list status 'keyword) "  " (if paired? (string-append (label source) " → ") "") (label path)
                                                        (if paired? (list "  (inspect only)" 'shadow) "")) #:key path
                                                  #:target (target 'vc-jj-file (list repo commit path (map exact-jj-file paths) (not paired?)))))) files)))))
                    (when (eq? origin (session-buffer s)) (show-buffer! s b))))
                #:fail (lambda (e) (message! s (error-text e)))))))

(define-mode vc-jj-hunks-mode
  "Select a hunk of a recorded Jujutsu file, not an index entry."
  #:parent 'special-mode
  #:layer vc-patch-bands
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("n" vc-next-item) ("p" vc-previous-item) ("S" vc-jj-split-hunk) ("s" vc-jj-squash-hunk) ("q" vc-jj-hunks-return) ("?" vc-jj-hunks-help))
  #:normal '(("n" vc-next-item) ("p" vc-previous-item) ("S" vc-jj-split-hunk) ("s" vc-jj-squash-hunk) ("q" vc-jj-hunks-return) ("?" vc-jj-hunks-help)))

(define-command (vc-jj-hunks s n)
  "Select text hunks from the exact recorded file at point."
  (let* ((t (jj-file-at s)) (origin (session-buffer s)) (v (target-value t)))
    (unless (list-ref v 4) (error "Renames and copies cannot be selected by hunk"))
    (request! %diff-slot
      (lambda ()
        (let* ((text (target-diff t)) (patch (split-index-patch text)))
          (unless (and patch (pair? (cdr patch))
                       (or (string-suffix? " 100644" (cadar patch)) (string-suffix? " 100755" (cadar patch))))
            (error "Hunk selection needs a regular text file without a mode change"))
          (cons text patch)))
      (lambda (data)
        (guard (e (#t (message! s (error-text e))))
          (when (eq? origin (session-buffer s))
            (let* ((text (car data)) (patch (cdr data)) (header (car patch)))
            (let* ((name (string-append "*jj hunks " (caddr v) " · " (cadr (car v)) "*"))
                   (b (or (buffer-named name)
                          (make-generated-buffer! name (make-presentation) 'vc-jj-hunks-mode #:state (make-hash-table))))
                   (st (buffer-state b)))
              (hash-table-set! st 'origin origin)
              (hash-table-set! st 'repo (car v))
              (hash-table-set! st 'file t)
              (hash-table-set! st 'patch text)
              (hash-table-set! st 'rows
                (present! (buffer-document b)
                  (append (list (row (list (list (comparison t) 'heading)) #:key 'comparison)
                                (row (list (list "n/p hunk · S split selected hunk · s squash selected hunk · q files" 'shadow)) #:key 'keys))
                          (apply append (map (lambda (part i)
                                        (let ((fragment (string-append (string-join (append header part) "\n") "\n")))
                                          (cons (row (list (list (car part) 'diff.hunk)) #:key (list 'hunk i)
                                                     #:target (target 'vc-jj-hunk fragment))
                                                (patch-display part #:part i #:path (patch-path t) #:skip 1))))
                                      (cdr patch) (iota (length (cdr patch))))))))
              (show-buffer! s b)
              (move! s (lambda (_) 0)))))))
      #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-hunks-help s n)
  "Choose a command in the recorded hunk selector."
  (vc-choose-command s "Jujutsu hunks: "
    '(("n  Next hunk" . vc-next-item) ("p  Previous hunk" . vc-previous-item)
      ("S  Split the selected hunk" . vc-jj-split-hunk) ("s  Squash the selected hunk" . vc-jj-squash-hunk)
      ("q  Back to files" . vc-jj-hunks-return))))

(define-command (vc-jj-hunks-return s n)
  "Return to the recorded file list."
  (show-buffer! s (hash-table-ref (buffer-state (session-buffer s)) 'origin)))

(define (with-reviewed-jj-hunk s act)
  (let* ((b (session-buffer s)) (st (buffer-state b)) (h (target-at (doc s) (point s))))
    (unless (and h (eq? (target-kind h) 'vc-jj-hunk)) (error "Move to a hunk heading with n or p"))
    (let* ((t (hash-table-ref st 'file)) (v (target-value t)) (repo (car v)) (id (cadr v))
           (shown (hash-table-ref st 'patch)) (path (caddr v)) (options (jj-hunk-options path (target-value h)))
           (check (lambda () (unless (string=? shown (target-diff t)) (error "Hunks changed; reopen the patch")))))
      (request! (make-request-slot) (lambda () (cons (jj-operation-id repo) (jj-write-rev repo id)))
        (lambda (plan)
          (when (eq? b (session-buffer s)) (act repo id path (cadddr v) options check (car plan) (cdr plan))))
        #:fail (lambda (e) (message! s (error-text e)))))))

(define-command (vc-jj-split-hunk s n)
  "Split only the text hunk at point into a new Jujutsu change."
  (with-reviewed-jj-hunk s
    (lambda (repo id path files options check before rev)
      (completing-read s (string-append "Description for selected hunk of " (label path) ": ") '() #:require-match #f
        #:accept (lambda (s c)
                   (let ((message (string-trim (candidate-text c))))
                     (when (string=? message "") (error "Enter a description for the split"))
                     (jj-write! s repo before (append (list "split" "-r" rev "-m" message) options (cons "--" files))
                                #:check-files #t #:check check)))))))

(define-command (vc-jj-squash-hunk s n)
  "Move only the text hunk at point into a chosen Jujutsu change."
  (with-reviewed-jj-hunk s
    (lambda (repo id path files options check before rev)
      (jj-squash-file-into! s repo id (list path files options check)))))

(define (jj-squash-file-into! s repo commit selection)
  (revision-candidates s
    (lambda (candidates)
      (completing-read s (string-append "Squash " (label (car selection)) " into: ") candidates #:require-match #f
        #:accept (lambda (s c)
                   (let ((into (or (candidate-target c) (string-trim (candidate-text c)))))
                     (when (equal? into "") (error "Enter the change to squash into"))
                     (jj-squash-part! s repo (list commit #f (substring commit 0 8)) into '() selection)))))))

(define-mode vc-jj-conflict-mode
  "Inspect an exact recorded Jujutsu conflict before resolving it."
  #:parent 'special-mode
  #:keys '(("1" vc-jj-resolve-first) ("2" vc-jj-resolve-second) ("?" vc-jj-conflict-help) ("q" vc-jj-conflict-return))
  #:normal '(("1" vc-jj-resolve-first) ("2" vc-jj-resolve-second) ("?" vc-jj-conflict-help) ("q" vc-jj-conflict-return)))

(define (jj-conflict-help-actions b)
  (append (if (hash-table-ref/default (buffer-state b) 'can-resolve #f)
              '(("1  Take side 1 for this file" . vc-jj-resolve-first) ("2  Take side 2 for this file" . vc-jj-resolve-second)) '())
          '(("q  Back to graph" . vc-jj-conflict-return))))

(define-command (vc-jj-conflict-help s n)
  "Choose a command for the displayed Jujutsu conflict."
  (vc-choose-command s "Jujutsu conflict: " (jj-conflict-help-actions (session-buffer s))))

(define-command (vc-jj-conflict-return s n)
  "Return to the Jujutsu graph from the conflict inspector."
  (show-buffer! s (hash-table-ref (buffer-state (session-buffer s)) 'origin)))

(define (jj-conflict-preview! s origin repo commit path count)
  (request! %diff-slot
    (lambda () (jj-read repo (list "--config" "ui.conflict-marker-style=\"git\"" "file" "show" "-r" commit "--" (exact-jj-file path))))
    (lambda (text)
      (guard (e (#t (message! s (error-text e))))
        (when (eq? origin (session-buffer s))
          (let* ((name (string-append "*jj conflict " path " · " (cadr repo) "*"))
                 (b (or (buffer-named name)
                        (make-generated-buffer! name (make-presentation) 'vc-jj-conflict-mode #:state (make-hash-table))))
                 (st (buffer-state b))
                 (can-resolve (and (= count 2) (any (lambda (line) (string-prefix? "<<<<<<< " line)) (string-split text "\n")))))
            (hash-table-set! st 'origin origin)
            (hash-table-set! st 'plan (list repo commit path))
            (hash-table-set! st 'can-resolve can-resolve)
            (present! (buffer-document b)
              (append (list (row (list (list (string-append "Recorded jj conflict · " (label path) " @ " (substring commit 0 8)) 'heading)) #:key 'heading)
                            (row (list (list (if can-resolve "1 take top side · 2 take bottom side · ? commands · q graph"
                                                "Inspect only · edit the conflicted change to resolve manually · q graph") 'shadow)) #:key 'keys)
                            (row (list (list "A side choice replaces the entire conflicted file, not one marker block." 'shadow)) #:key 'scope))
                      (patch-display (string-split (chomp text) "\n"))))
            (show-buffer! s b)
            (move! s (lambda (_) 0))))))
    #:fail (lambda (e) (message! s (error-text e)))))

(define-command (vc-jj-conflicts s n)
  "Choose a conflicted file from the recorded Jujutsu change at point."
  (let* ((origin (session-buffer s)) (repo (current-jj-repo s))
         (commit (or (jj-change-at s) (error "Move to a recorded Jujutsu change first"))))
    (begin
      (request! (make-request-slot)
        (lambda () (jj-conflicted-files repo commit))
        (lambda (files)
          (when (eq? origin (session-buffer s))
            (if (null? files) (message! s "No recorded conflicts on this change")
                (completing-read s "Recorded conflict: "
                  (map (lambda (f) (candidate (label (dict-ref f "path")) #:target f)) files)
                  #:accept (lambda (s c)
                    (let ((f (candidate-target c)))
                      (jj-conflict-preview! s origin repo commit (dict-ref f "path") (dict-ref f "sides"))))))))
        #:fail (lambda (e) (message! s (error-text e)))))))

(define (jj-conflicted-files repo commit)
  (map string->json (nonempty-lines
    (jj-read repo (list "log" "--no-graph" "-r" commit "-T"
      (string-append "conflicted_files.map(|f| " (json-template '(("path" . "f.path()") ("sides" . "f.conflict_side_count()"))) ").join(\"\")"))))))

(define (jj-resolve-side! s number)
  (let* ((b (session-buffer s)) (st (buffer-state b)) (plan (hash-table-ref st 'plan)))
    (unless (hash-table-ref st 'can-resolve) (error "This conflict must be resolved manually"))
    (let ((repo (car plan)) (id (cadr plan)) (path (caddr plan)))
      (request! (make-request-slot) (lambda () (cons (jj-operation-id repo) (jj-write-rev repo id)))
        (lambda (basis)
          (when (eq? b (session-buffer s))
            (completing-read s (string-append "Replace all of " (label path) " with side " number " in " (substring id 0 8) "? ") '("no" "yes")
              #:accept (lambda (s c)
                (when (string=? (candidate-text c) "yes")
                  (jj-write! s repo (car basis)
                    (list "resolve" "-r" (cdr basis) "--tool" (if (string=? number "1") ":ours" ":theirs") "--" (exact-jj-file path))
                    #:check-files #t
                    #:after (lambda () (when (eq? b (session-buffer s)) (vc-jj-conflict-return s 1)))))))))
        #:fail (lambda (e) (message! s (error-text e)))))))

(define-command (vc-jj-resolve-first s n)
  "Resolve the whole file using Jujutsu's first side."
  (jj-resolve-side! s "1"))

(define-command (vc-jj-resolve-second s n)
  "Resolve the whole file using Jujutsu's second side."
  (jj-resolve-side! s "2"))

(define-command (vc-conflicts-at-point s n)
  "Inspect Git conflict blocks or a recorded Jujutsu change's conflicts."
  (let ((t (target-at (doc s) (point s))))
    (if (and t (eq? (target-kind t) 'vc-change)) (vc-jj-conflicts s n) (vc-git-conflicts s n))))

(define-command (vc-jj-files-return s n)
  "Return to the Jujutsu graph from its file list."
  (show-buffer! s (hash-table-ref (buffer-state (session-buffer s)) 'origin)))

(define (jj-file-at s)
  (let ((t (target-at (doc s) (point s))))
    (if (and t (eq? (target-kind t) 'vc-jj-file)) t (error "Move to a changed file first"))))

(define-command (vc-jj-file-diff s n)
  "Show the selected file's recorded patch."
  (show-target-diff! s (jj-file-at s) #:open #t))

(define (with-reviewed-jj-file s f)
  (let* ((v (target-value (jj-file-at s))) (repo (car v)) (commit (cadr v)))
    (unless (list-ref v 4) (error "Open the whole change to rewrite a rename or copy"))
    (request! (make-request-slot)
              (lambda () (cons (jj-operation-id repo) (jj-write-rev repo commit)))
              (lambda (plan) (f repo commit (caddr v) (cadddr v) (car plan) (cdr plan)))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-squash-file s n)
  "Move a selected file's edits into a different Jujutsu change."
  (let ((v (target-value (jj-file-at s))))
    (unless (list-ref v 4) (error "Open the whole change to rewrite a rename or copy"))
    (jj-squash-file-into! s (car v) (cadr v) (list (caddr v) (cadddr v) '() #f))))

(define-command (vc-jj-split-file s n)
  "Split the selected file out into its own Jujutsu change."
  (with-reviewed-jj-file s
    (lambda (repo commit path files before rev)
      (completing-read s (string-append "Description of split for " (label path) ": ") '() #:require-match #f
        #:accept (lambda (s c)
                   (let ((message (string-trim (candidate-text c))))
                     (when (string=? message "") (error "Enter a description for the new change"))
                     (jj-write! s repo before (append (list "split" "-r" rev "-m" message "--") files) #:check-files #t)))))))

(define-command (vc-jj-restore-file s n)
  "Discard the selected file's edits, restoring it from the parents."
  (with-reviewed-jj-file s
    (lambda (repo commit path files before rev)
      (completing-read s (string-append "Discard edits to " (label path) " in " (substring commit 0 8) "? ") '("no" "yes")
        #:accept (lambda (s c)
                   (when (string=? (candidate-text c) "yes")
                     (jj-write! s repo before (append (list "restore" "--changes-in" rev "--") files) #:check-files #t)))))))


(define-mode vc-operations-mode
  "Browse recorded Jujutsu operations."
  #:parent 'special-mode
  #:directory (lambda (b) (normal-directory (cadr (hash-table-ref (buffer-state b) 'repo))))
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("RET" vc-jj-operation-diff) ("=" vc-jj-operation-diff) ("g" vc-jj-operations)
           ("U" vc-jj-revert-operation) ("R" vc-jj-restore-operation) ("u" vc-jj-undo)
           ("?" vc-jj-operation-help) ("n" vc-next-item) ("p" vc-previous-item) ("q" vc-jj-operations-return))
  #:normal '(("RET" vc-jj-operation-diff) ("=" vc-jj-operation-diff) ("g r" vc-jj-operations)
             ("U" vc-jj-revert-operation) ("?" vc-jj-operation-help) ("n" vc-next-item) ("p" vc-previous-item) ("q" vc-jj-operations-return)))

(define-command (vc-jj-operations-return s n)
  "Return to the Jujutsu graph from the operation log."
  (show-buffer! s (status-buffer (current-jj-repo s))))

(define (operation-at-point s)
  (let ((t (target-at (doc s) (point s))))
    (if (and t (eq? (target-kind t) 'vc-jj-operation)) t (error "Move to a Jujutsu operation first"))))

(define-command (vc-jj-operations s n)
  "Show the repository's recent Jujutsu operations."
  (let ((repo (current-jj-repo s)))
    (request! (make-request-slot)
              (lambda ()
                (jj-read repo '("op" "log" "--no-graph" "-n" "40" "-T" "id ++ \"\\t\" ++ description.first_line() ++ \"\\n\"")))
              (lambda (out)
                (guard (e (#t (message! s (error-text e))))
                  (let* ((name (string-append "*vc-operations " (cadr repo) "*"))
                         (b (or (buffer-named name) (make-generated-buffer! name (make-presentation) 'vc-operations-mode #:state (make-hash-table))))
                         (st (buffer-state b)))
                    (hash-table-set! st 'repo repo)
                    (hash-table-set! st 'rows
                      (present! (buffer-document b)
                        (cons (row (list (list "Jujutsu operations   ·   RET diff   ·   U revert   ·   g refresh" 'heading)) #:key 'head)
                              (filter-map (lambda (line)
                                            (let* ((fields (string-split line "\t")) (id (car fields)))
                                              (and (>= (string-length id) 12) (pair? (cdr fields))
                                                   (row (list (list (substring id 0 12) 'keyword) "  " (label (cadr fields)))
                                                        #:key id #:target (target 'vc-jj-operation (list repo id))))))
                                          (nonempty-lines out)))))
                    (show-buffer! s b))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-operation-diff s n)
  "Show the selected Jujutsu operation's diff."
  (show-target-diff! s (operation-at-point s)))

(define-command (vc-jj-revert-operation s n)
  "Revert the selected Jujutsu operation after confirming its ID."
  (let* ((v (target-value (operation-at-point s))) (repo (car v)) (id (cadr v)))
    (request! (make-request-slot)
              (lambda () (jj-operation-id repo))
              (lambda (before)
                (completing-read s (string-append "Revert local repo changes from " (substring id 0 12) "? ") '("yes" "no")
                  #:accept (lambda (s c)
                             (when (string=? (candidate-text c) "yes")
                               (jj-write! s repo before (list "op" "revert" "--what" "repo" id)
                                          #:after (lambda ()
                                                    (let ((b (session-buffer s)))
                                                      (when (and b (eq? (buffer-mode b) 'vc-operations-mode))
                                                        (vc-jj-operations s 1)))))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-restore-operation s n)
  "Restore the repository to how the operation at point left it, if sure."
  (let* ((v (target-value (operation-at-point s))) (repo (car v)) (id (cadr v)))
    (request! (make-request-slot)
              (lambda () (jj-operation-id repo))
              (lambda (before)
                (vc-y-or-n s (string-append "Restore the repository to operation " (substring id 0 12) "?")
                  (lambda ()
                    (jj-write! s repo before (list "op" "restore" id)
                               #:after (lambda ()
                                         (let ((b (session-buffer s)))
                                           (when (and b (eq? (buffer-mode b) 'vc-operations-mode))
                                             (vc-jj-operations s 1))))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-jj-operation-help s n)
  "Show the menu for inspecting, reverting and restoring operations."
  (vc-choose-command s "Jujutsu operations"
    '(("RET  Show the operation's changes" . vc-jj-operation-diff) ("U  Revert the operation" . vc-jj-revert-operation)
      ("R  Restore the repository to it" . vc-jj-restore-operation) ("u  Undo the last operation" . vc-jj-undo)
      ("g  Refresh" . vc-jj-operations) ("q  Back to the workspace" . vc-jj-operations-return))))

(define (current-git-repo s)
  (let* ((b (session-buffer s)) (st (and b (buffer-state b)))
         (repo (and (hash-table? st) (hash-table-ref/default st 'repo #f))))
    (unless (and repo (eq? (car repo) 'git)) (error "Open Git status or history first"))
    repo))


(define-mode vc-history-mode
  "Browse recorded Git commits and their patches."
  #:parent 'special-mode
  #:directory (lambda (b) (normal-directory (cadr (hash-table-ref (buffer-state b) 'repo))))
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("RET" vc-history-diff) ("=" vc-history-diff) ("g" vc-git-history) ("n" vc-next-item)
           ("p" vc-previous-item) ("q" vc-history-return) ("?" vc-history-help))
  #:normal '(("RET" vc-history-diff) ("=" vc-history-diff) ("g r" vc-git-history) ("n" vc-next-item)
             ("p" vc-previous-item) ("q" vc-history-return) ("?" vc-history-help)))

(define (optional-git-ref repo query)
  (guard (e ((not (cancelled-condition? e)) #f))
    (let ((ref (chomp (run-in repo query)))) (and (not (string=? ref "")) ref))))

(define (git-history-log repo revision)
  (nonempty-lines (run-in repo (list "log" "-40" "--format=%H%x09%h%x09%D%x09%s" revision "--"))))

(define (git-history-rows repo section lines)
  (cons (row (list (list (string-append section (if (= (length lines) 40) " (up to 40 shown)" "")) 'heading)) #:key (list 'history-section section))
        (if (null? lines) (list (row (list (list "  None" 'shadow)) #:key (list section 'empty)))
            (map (lambda (line)
                   (let* ((fields (string-split line "\t")) (sha (car fields))
                          (short (cadr fields)) (refs (caddr fields)) (subject (string-join (drop fields 3) "\t")))
                     (row (list (list short 'keyword) "  " (label subject)
                                (if (string=? refs "") "" (list (string-append "  " (label refs)) 'shadow)))
                          #:key (list section sha) #:target (target 'vc-git-commit (list repo sha))))) lines))))

(define-command (vc-git-history s n)
  "Inspect incoming, outgoing and recent Git commits."
  (let ((repo (current-git-repo s)))
    (request! (make-request-slot)
              (lambda ()
                (let* ((branch (car (git-summary repo)))
                       (head (optional-git-ref repo '("rev-parse" "--verify" "HEAD")))
                       (upstream (optional-git-ref repo '("rev-parse" "--verify" "@{upstream}^{commit}"))))
                  (cons branch (append (if (and head upstream)
                                          (append (git-history-rows repo "Incoming from upstream" (git-history-log repo (string-append head ".." upstream)))
                                                  (git-history-rows repo "Outgoing to upstream" (git-history-log repo (string-append upstream ".." head))))
                                          (list (row (list (list "No recorded upstream comparison" 'shadow)) #:key 'no-upstream)))
                                      (git-history-rows repo "Recent commits" (if head (git-history-log repo head) '()))))))
              (lambda (data)
                (let* ((name (string-append "*vc-history " (cadr repo) "*"))
                       (b (or (buffer-named name) (make-generated-buffer! name (make-presentation) 'vc-history-mode #:state (make-hash-table))))
                       (st (buffer-state b)))
                  (hash-table-set! st 'repo repo)
                  (hash-table-set! st 'rows
                    (present! (buffer-document b)
                              (append (list (row (list (list "Git history" 'heading)) #:key 'head)
                                            (row (list (list (string-append "Branch: " (label (car data))) 'shadow)) #:key 'branch)
                                            (row "Recorded refs · RET patch · q return" #:key 'keys))
                                      (cdr data))))
                  (show-buffer! s b)))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-history-diff s n)
  "Show the exact Git commit at point."
  (let ((t (target-at (doc s) (point s))))
    (if (and t (eq? (target-kind t) 'vc-git-commit)) (show-target-diff! s t)
        (error "Move to a commit first"))))

(define-command (vc-history-return s n)
  "Return from the history to this repository's status."
  (let ((b (status-buffer (current-git-repo s))))
    (show-buffer! s b)
    (refresh! b)))

(define-command (vc-history-help s n)
  "Show the keys for browsing Git history."
  (message! s "n/p move · RET or = inspect exact commit · g refresh · q quit"))

;; Git must never wait for an editor here: messages and plans are given.
(define %git-env '("GIT_EDITOR=true" "GIT_SEQUENCE_EDITOR=true" "GIT_TERMINAL_PROMPT=0"))

(define (git-command! s repo args title #:destination [destination '()] #:after [after #f] #:check [check #f]
                      #:input [input #f] #:env [env %git-env])
  (message! s (string-append title "…"))
  (request! (make-request-slot)
            (lambda ()
              (run-write! repo args title #:destination destination #:input input #:env env #:check check))
            (lambda (_)
              (message! s (string-append title " finished"))
              (refresh-repository! repo)
              (when after (after)))
            #:fail (lambda (e) (message! s (error-text e)) (refresh-repository! repo))))

(define-command (vc-git-integrate s n)
  "Confirm a fast-forward-only merge of the recorded upstream tip."
  (let ((repo (current-git-repo s)))
    (request! (make-request-slot)
              (lambda () (git-integration-plan repo))
              (lambda (plan)
                (let ((tip (caddr plan)))
                  (completing-read s (git-integration-prompt "Fast-forward" " to upstream " plan) '("no" "yes")
                    #:accept (lambda (s c)
                               (when (string=? (candidate-text c) "yes")
                                 (git-command! s repo (list "merge" "--ff-only" "--" tip) "Fast-forward"
                                               #:check (lambda () (check-git-integration repo plan))))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define (git-integration-basis repo)
  (cons (chomp (run-in repo '("symbolic-ref" "--quiet" "HEAD")))
        (chomp (run-in repo '("rev-parse" "--verify" "HEAD")))))

(define (git-integration-plan repo)
  (let* ((basis (git-integration-basis repo))
         (upstream (chomp (run-in repo '("rev-parse" "--symbolic-full-name" "@{upstream}"))))
         (tip (chomp (run-in repo (list "rev-parse" "--verify" (string-append upstream "^{commit}"))))))
    (list basis upstream tip)))

(define (git-integration-prompt verb direction plan)
  (let* ((branch (caar plan)) (upstream (cadr plan))
         (short (lambda (ref)
                  (cond ((string-prefix? "refs/heads/" ref) (substring ref 11))
                        ((string-prefix? "refs/remotes/" ref) (substring ref 13))
                        (else ref)))))
    (string-append verb " " (label (short branch)) direction (label (short upstream))
                   " @ " (substring (caddr plan) 0 8) "? ")))

(define (check-git-integration repo plan)
  ;; The upstream may move; keep using the reviewed commit, not the new tip.
  (unless (equal? (car plan) (git-integration-basis repo))
    (error "Branch or HEAD changed; review the integration again")))

(define-command (vc-git-rebase s n)
  "Confirm rebasing the current Git branch onto its recorded upstream."
  (let ((repo (current-git-repo s)))
    (request! (make-request-slot)
              (lambda () (git-integration-plan repo))
              (lambda (plan)
                (completing-read s (git-integration-prompt "Rebase" " onto upstream " plan) '("no" "yes")
                  #:accept (lambda (s c)
                             (when (string=? (candidate-text c) "yes")
                               (git-command! s repo (list "rebase" "--no-autostash" "--no-update-refs" "--no-rebase-merges" "--" (caddr plan))
                                             "Rebase" #:check (lambda () (check-git-integration repo plan)))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-git-rebase-continue s n)
  "Continue an in-progress Git rebase using the existing message."
  (git-command! s (current-git-repo s) '("-c" "core.editor=true" "rebase" "--continue") "Continue rebase"))

(define-command (vc-git-rebase-abort s n)
  "Confirm discarding resolutions and aborting an in-progress Git rebase."
  (let ((repo (current-git-repo s)))
    (completing-read s "Abort Git rebase and discard resolutions? " '("no" "yes")
      #:accept (lambda (s c)
                 (when (string=? (candidate-text c) "yes")
                   (git-command! s repo '("rebase" "--abort") "Abort rebase"))))))

(define-command (vc-git-abort-merge s n)
  "Ask Git to abort its in-progress merge after confirmation."
  (let ((repo (current-git-repo s)))
    (completing-read s "Discard merge resolution and abort Git merge? " '("no" "yes")
      #:accept (lambda (s c)
                 (when (string=? (candidate-text c) "yes")
                   (git-command! s repo '("merge" "--abort") "Abort merge"))))))



(define-mode vc-conflicts-mode
  "Review alternatives for each text conflict in a visiting Git file."
  #:parent 'special-mode
  #:target-at (lambda (b pos)
                (let ((r (row-at (buffer-document b) (hash-table-ref (buffer-state b) 'rows) pos)))
                  (and r (row-target r))))
  #:keys '(("RET" vc-conflict-visit) ("n" vc-next-item) ("p" vc-previous-item) ("g" vc-conflict-refresh)
           ("1" vc-conflict-use-top) ("2" vc-conflict-use-bottom) ("3" vc-conflict-use-both) ("?" vc-conflict-help) ("q" vc-conflict-return))
  #:normal '(("RET" vc-conflict-visit) ("n" vc-next-item) ("p" vc-previous-item) ("g r" vc-conflict-refresh)
             ("1" vc-conflict-use-top) ("2" vc-conflict-use-bottom) ("3" vc-conflict-use-both) ("?" vc-conflict-help) ("q" vc-conflict-return)))

(define-command (vc-conflict-help s n)
  "Choose an action in the Git conflict guide."
  (vc-choose-command s "Git conflicts: "
    '(("n  Next block" . vc-next-item) ("p  Previous block" . vc-previous-item)
      ("RET  Edit this block manually" . vc-conflict-visit)
      ("1  Keep top" . vc-conflict-use-top) ("2  Keep bottom" . vc-conflict-use-bottom)
      ("3  Keep top then bottom" . vc-conflict-use-both)
      ("g  Refresh from buffer" . vc-conflict-refresh) ("q  Back to file" . vc-conflict-return))))

(define (conflict-preview heading text face)
  (let ((lines (string-split (chomp text) "\n")))
    (cons (row (list (list heading 'shadow)))
          (append (if (string=? text "") (list (row (list (list "  (empty)" 'shadow))))
                      (map (lambda (line) (row (list "  " (list line face)))) (take lines (min 10 (length lines)))))
                  (if (> (length lines) 10) (list (row "  … RET to see the full block")) '())))))

(define (render-conflicts! b)
  (let* ((st (buffer-state b)) (file (hash-table-ref st 'file)) (d (buffer-document file))
         (blocks (git-conflict-blocks d)))
    (hash-table-set! st 'revision (document-revision d))
    (hash-table-set! st 'rows
      (present! (buffer-document b)
        (append (list (row (list (list (string-append "Resolve text conflicts · " (label (hash-table-ref st 'path))) 'heading)) #:key 'heading)
                      (row (list (list "n/p block · 1 top · 2 bottom · 3 both in order · RET edit manually · g refresh" 'shadow)) #:key 'keys)
                      (row (list (list "Edits stay in the file buffer. q return, save, then m s in status to stage." 'shadow)) #:key 'hint))
                (if (null? blocks) (list (row "No complete text conflict blocks remain" #:key 'empty))
                    (append-map (lambda (block)
                                  (let ((top (list-ref block 5)) (base (list-ref block 6)) (bottom (list-ref block 7)))
                                    (append (list (row (list (list (string-append "Conflict at line " (number->string (caddr block))) 'warning))
                                                       #:key (list 'conflict (car block)) #:target (target 'vc-conflict block)))
                                            (conflict-preview (string-append "1  Top · " (cadddr block)) top 'diff.added)
                                            (if base (conflict-preview "   Common ancestor" base 'default) '())
                                            (conflict-preview (string-append "2  Bottom · " (list-ref block 4)) bottom 'diff.removed)))) blocks)))))))

(define (open-git-conflicts! s file path)
  (let ((d (buffer-document file)))
    (unless (document-dirty? d) (reload-document! d)))
  (let* ((name (string-append "*Resolve " (document-path (buffer-document file)) "*"))
         (b (or (buffer-named name)
                (make-generated-buffer! name (make-presentation) 'vc-conflicts-mode #:state (make-hash-table))))
         (st (buffer-state b)))
    (hash-table-set! st 'file file)
    (hash-table-set! st 'path path)
    (render-conflicts! b)
    (pop-to-buffer! s b)))

(define (git-conflict-target? t)
  (and t (eq? (target-kind t) 'vc-file) (eq? (cadddr (target-value t)) 'conflict)))

(define-command (vc-git-conflicts s n)
  "Inspect and resolve each Git conflict block, without saving or staging."
  (let ((t (target-at (doc s) (point s))))
    (if (git-conflict-target? t)
        (let* ((v (target-value t)) (d (file-document (file-path v))))
          (open-git-conflicts! s (or (document-buffer d) (add-buffer! d)) (cadr v)))
        (with-vc-file s
          (lambda (repo path)
            (unless (and (eq? (car repo) 'git)
                         (any (lambda (t) (and (git-conflict-target? t) (string=? path (cadr (target-value t))))) (changes repo)))
              (error "Visit a conflicted Git file or its status row")))
          (lambda (file repo path _) (open-git-conflicts! s file path))))))

(define-command (vc-conflict-refresh s n)
  "Refresh conflict blocks from the visiting file buffer."
  (render-conflicts! (session-buffer s)))

(define (conflict-file! s file)
  (let ((shown (list-index (lambda (p) (document=? (view-document p) (buffer-document file))) (session-panes s))))
    (if shown (sset! s 'focus shown) (pop-to-buffer! s file))))

(define-command (vc-conflict-return s n)
  "Return to the visiting file buffer."
  (conflict-file! s (hash-table-ref (buffer-state (session-buffer s)) 'file)))

(define (with-conflict-block s action)
  (let* ((b (session-buffer s)) (st (buffer-state b)) (file (hash-table-ref st 'file))
         (t (target-at (doc s) (point s))))
    (unless (and t (eq? (target-kind t) 'vc-conflict)) (error "Move to a conflict heading with n or p"))
    (unless (= (document-revision (buffer-document file)) (hash-table-ref st 'revision))
      (error "File buffer changed; press g to refresh conflict blocks"))
    (action b file (target-value t))))

(define-command (vc-conflict-visit s n)
  "Visit this block in the file for manual editing."
  (with-conflict-block s (lambda (_ file block) (conflict-file! s file) (move! s (lambda (_) (car block))))))

(define (use-conflict-side! s choose)
  (with-conflict-block s
    (lambda (b file block)
      (conflict-file! s file)
      (edit! s (list (list (car block) (cadr block) (choose (list-ref block 5) (list-ref block 7)))) "new")
      (render-conflicts! b)
      (pop-to-buffer! s b)
      (message! s "Resolved in buffer; not saved or staged"))))

(define-command (vc-conflict-use-top s n)
  "Keep the top alternative in this block."
  (use-conflict-side! s (lambda (top bottom) top)))

(define-command (vc-conflict-use-bottom s n)
  "Keep the bottom alternative in this block."
  (use-conflict-side! s (lambda (top bottom) bottom)))

(define-command (vc-conflict-use-both s n)
  "Keep top then bottom, without the ancestor or conflict markers."
  (use-conflict-side! s string-append))

(define (conflicted-path? repo path)
  (any (lambda (item) (and (git-conflict-target? item) (string=? (cadr (target-value item)) path))) (changes repo)))

(define (check-saved-git-resolution! repo path name)
  (when (any (lambda (b)
               (let ((d (buffer-document b)))
                 (and (equal? (document-path d) name) (document-dirty? d))))
             (buffer-list))
    (error "Save the resolved file buffer before staging"))
  (check-git-resolution! repo path name))

(define (check-git-resolution! repo path name)
  (when (path-exists? name)
    ;; The empty base makes Git check every saved line, not just lines added
    ;; since the conflict. No-index exit bits: 1 differs, 2 check failed.
    (let ((status #f))
      (run (cadr repo) "git"
           (list "--no-lazy-fetch" "-c" "core.whitespace=-blank-at-eol,-blank-at-eof,-space-before-tab,-indent-with-non-tab,-tab-in-indent"
                 "diff" "--no-index" "--no-ext-diff" "--no-textconv" "--check" "--" "/dev/null" path)
           #:accept-exit '(0 1 2 3) #:exit (lambda (code) (set! status code)))
      (when (memv status '(2 3))
        (error "Saved file failed Git's conflict marker check; inspect it before staging")))))

(define-command (vc-git-resolve s n)
  "Stage the manually resolved contents of the conflicted Git file."
  (let* ((t (target-at (doc s) (point s))) (repo (current-git-repo s)))
    (unless (and t (eq? (target-kind t) 'vc-file) (eq? (cadddr (target-value t)) 'conflict))
      (error "Visit and resolve a conflicted file first"))
    (let* ((v (target-value t)) (path (cadr v)) (name (absolute-path (file-path v))))
      (completing-read s (string-append "Mark " (label path) " resolved with its on-disk contents? ") '("no" "yes")
        #:accept (lambda (s c)
                   (when (string=? (candidate-text c) "yes")
                     (git-command! s repo (list "--literal-pathspecs" "add" "--" path) "Stage resolution"
                       #:check (lambda ()
                                 (unless (conflicted-path? repo path)
                                   (error "File is no longer conflicted; refresh status"))
                                 (check-saved-git-resolution! repo path name)))))))))

(define-command (vc-git-branch s n)
  "Switch to an existing local Git branch without forcing it."
  (let ((repo (current-git-repo s)))
    (request! (make-request-slot)
              (lambda () (nonempty-lines (run-in repo '("for-each-ref" "--format=%(refname:lstrip=2)" "refs/heads/"))))
              (lambda (branches)
                (completing-read s "Switch branch: " branches
                  #:accept (lambda (s c)
                             (let ((name (candidate-text c)))
                               (git-command! s repo (list "switch" "--no-guess" "--" name) (string-append "Switch to " (label name)))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-git-create-branch s n)
  "Create and switch to a new Git branch starting at the recorded HEAD."
  (let ((repo (current-git-repo s)))
    (request! (make-request-slot)
              (lambda () (chomp (run-in repo '("rev-parse" "--verify" "HEAD"))))
              (lambda (tip)
                (completing-read s (string-append "New branch at " (substring tip 0 8) ": ") '() #:require-match #f
                  #:accept (lambda (s c)
                             (let ((name (string-trim (candidate-text c))))
                               (when (or (string=? name "") (string-prefix? "-" name)) (error "Enter a branch name"))
                               (git-command! s repo (list "switch" (string-append "--create=" name) "--" tip)
                                             (string-append "Create and switch to " (label name)))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-git-fetch s n)
  "Fetch Git refs from a configured remote after selecting it."
  (let ((repo (current-git-repo s)))
    (request! (make-request-slot)
              (lambda () (nonempty-lines (run-in repo '("remote"))))
              (lambda (remotes)
                (completing-read s "Fetch from: " remotes
                  #:accept (lambda (s c)
                             (let ((name (candidate-text c)))
                               (git-command! s repo (list "fetch" "--" name) (string-append "Fetch from " (label name)))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define (git-upstream repo branch)
  (let ((fields (string-split (chomp (run-in repo (list "for-each-ref"
           "--format=%(upstream:remotename)%09%(upstream:remoteref)" branch))) "\t")))
    (and (= (length fields) 2) (not (member (car fields) '("" ".")))
         (string-prefix? "refs/heads/" (cadr fields)) fields)))

(define (track-published-branch! s repo branch remote)
  (let ((name (substring branch 11 (string-length branch))))
    (request! (make-request-slot)
              (lambda ()
                (if (git-upstream repo branch) #f
                    (begin
                      (run-write! repo (list "branch" (string-append "--set-upstream-to=" remote "/" name) "--" name)
                                  "Set Git upstream after publishing")
                      #t)))
              (lambda (set?)
                (message! s (if set? "Published branch and set upstream" "Published branch; existing upstream kept"))
                (refresh-repository! repo))
              #:fail (lambda (_) (message! s "Push succeeded; could not set upstream. Check the local tracking ref.")))))

(define (confirm-git-push! s repo tip remote ref branch-to-track #:lease [lease #f])
  (request! (make-request-slot)
            (lambda () (list tip remote ref (push-url-id (single-push-url repo remote))))
            (lambda (plan)
              (completing-read s (string-append (cond (lease "Replace published tip with ") (branch-to-track "Publish ") (else "Push "))
                                                (substring tip 0 8) " to " (label remote) ":" (label ref)
                                                (cond (lease (string-append " only if it still points to " (substring lease 0 8) "? "))
                                                      (branch-to-track " and set upstream? ") (else "? "))) '("no" "yes")
                #:accept (lambda (s c)
                           (when (string=? (candidate-text c) "yes")
                             (git-command! s repo (append '("push" "--no-follow-tags")
                                                                         (if lease (list (string-append "--force-with-lease=" ref ":" lease)) '())
                                                                         (list "--" remote (string-append tip ":" ref)))
                                            (cond (lease "Push with lease") ((string-prefix? "refs/tags/" ref) "Push tag") (else "Push branch"))
                                            #:destination plan
                                           #:after (and branch-to-track
                                                        (lambda () (track-published-branch! s repo branch-to-track remote))))))))
            #:fail (lambda (e) (message! s (error-text e)))))

(define-command (vc-git-push s n)
  "Confirm a Git push to the upstream or publish the branch to a remote."
  (let ((repo (current-git-repo s)))
    (request! (make-request-slot)
              (lambda ()
                (let* ((branch (optional-git-ref repo '("symbolic-ref" "--quiet" "HEAD")))
                       (tip (and branch (optional-git-ref repo (list "rev-parse" "--verify" branch)))))
                  (unless (and tip (string-prefix? "refs/heads/" branch)) (error "Push requires a local branch with a commit"))
                  (let ((upstream (git-upstream repo branch)))
                    (list branch tip upstream (if upstream '() (nonempty-lines (run-in repo '("remote"))))))))
              (lambda (data)
                (let ((branch (car data)) (tip (cadr data)) (upstream (caddr data)) (remotes (cadddr data)))
                  (cond (upstream (confirm-git-push! s repo tip (car upstream) (cadr upstream) #f))
                        ((null? remotes) (message! s "Add a Git remote before publishing this branch"))
                        (else (completing-read s "Publish branch to remote: " remotes
                                #:accept (lambda (s c) (confirm-git-push! s repo tip (candidate-text c) branch branch)))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define-command (vc-git-push-with-lease s n)
  "Replace the Git upstream only if its tip matches the recorded ref."
  (let ((repo (current-git-repo s)))
    (request! (make-request-slot)
              (lambda ()
                (let* ((branch (optional-git-ref repo '("symbolic-ref" "--quiet" "HEAD")))
                       (tip (and branch (optional-git-ref repo (list "rev-parse" "--verify" branch))))
                       (upstream (and branch (git-upstream repo branch)))
                       (lease (and upstream (optional-git-ref repo '("rev-parse" "--verify" "@{upstream}^{commit}")))))
                  (unless (and tip lease) (error "Fetch and review a configured upstream before pushing with a lease"))
                  (list tip (car upstream) (cadr upstream) lease)))
              (lambda (plan) (confirm-git-push! s repo (car plan) (cadr plan) (caddr plan) #f #:lease (cadddr plan)))
              #:fail (lambda (e) (message! s (error-text e))))))

(define (pick-jj-remote s repo prompt accept)
  (request! (make-request-slot)
            (lambda () (map (lambda (line) (car (string-split line " ")))
                            (nonempty-lines (jj-read repo '("git" "remote" "list")))))
            (lambda (remotes)
              (if (null? remotes) (message! s "No Jujutsu remotes configured")
                  (completing-read s prompt remotes #:accept (lambda (s c) (accept s (candidate-text c))))))
            #:fail (lambda (e) (message! s (error-text e)))))

(define-command (vc-jj-fetch s n)
  "Fetch from a configured Git remote of the Jujutsu workspace."
  (let ((repo (current-jj-repo s)))
    (request! (make-request-slot) (lambda () (jj-operation-id repo))
              (lambda (before)
                (pick-jj-remote s repo "Fetch jj refs from: "
                  (lambda (s remote)
                    (jj-write! s repo before (list "--ignore-working-copy" "git" "fetch" (string-append "--remote=" remote))))))
              #:fail (lambda (e) (message! s (error-text e))))))

(define (confirm-jj-publish s repo before commit bookmark remote dry?)
  (request! (make-request-slot)
            (lambda ()
              (list commit remote (string-append "refs/heads/" bookmark) (push-url-id (single-push-url repo remote))))
            (lambda (plan)
              (completing-read s (string-append (if dry? "Preview push of " "Push ") (label bookmark) " @ "
                                                (substring commit 0 8) " to " (label remote) "? ") '("no" "yes")
                #:accept (lambda (s c)
                           (when (string=? (candidate-text c) "yes")
                             (jj-write! s repo before
                                        (append (list "--ignore-working-copy" "git" "push" (string-append "--remote=" remote)
                                                      (string-append "--bookmark=exact:" bookmark))
                                                (if dry? '("--dry-run") '())) #:destination plan)))))
            #:fail (lambda (e) (message! s (error-text e)))))

(define-command (vc-jj-publish s n)
  "Confirm a push of one local bookmark on the selected recorded change."
  (let ((dry? (vc-transient-arg? s "--dry-run")))
    (with-jj-change s
      (lambda (repo commit before rev)
        (request! (make-request-slot)
                  (lambda () (nonempty-lines (jj-read repo (list "bookmark" "list" "-r" rev
                                                               "-T" "if(remote, \"\", name ++ \"\\n\")"))))
                  (lambda (bookmarks)
                    (if (null? bookmarks) (message! s "No local bookmark at point; use B to set one")
                        (completing-read s "Publish bookmark: " bookmarks
                          #:accept (lambda (s c)
                                     (let ((bookmark (candidate-text c)))
                                       (pick-jj-remote s repo "Push to: "
                                         (lambda (s remote) (confirm-jj-publish s repo before commit bookmark remote dry?))))))))
                  #:fail (lambda (e) (message! s (error-text e)))))
      #:reviewed #t)))

