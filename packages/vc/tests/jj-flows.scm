;;; Jujutsu's history flows, by the keys that run them, on real
;;; repositories: what jj recorded is what is checked.
(import (techne test))
;; Mostly waiting for jj, some fifty runs a test: slow on a busy machine.
(test-file #:environment 'editor #:timeout 600)
(require "../../../lisp/editor/main.scm")
(require "../../../lisp/editor/session.scm")
(require "../../../lisp/editor/dispatch.scm")
(require "../../../lisp/editor/modes.scm")
(require "../../../lisp/editor/api.scm")
(require "../../../lisp/editor/builtins.scm")
(require "../../../lisp/editor/buffers.scm")
(require "../../../lisp/editor/host.scm")
(require "../../../lisp/editor/minibuffer.scm")

(define (screen s) (document-string (session-document s)))
(define (echo s) (or (echo-line s) ""))
(define (has? text part) (and (string-contains text part) #t))
(define (menu) (let ((b (buffer-named "*vc-menu*"))) (if b (document-string (buffer-document b)) "")))

(define (jj dir . args)
  (call-with-process "jj" args
    (lambda (p)
      (let* ((err (spawn (lambda () (process-read-all p 'stderr)))) (out (process-read-all p 'stdout)) (said (task-join err)))
        (unless (eqv? 0 (process-wait p)) (error "jj failed" args said))
        out))
    #:directory dir #:stdin 'null #:stdout 'pipe #:stderr 'pipe))

(define (until s what ok?)
  (let loop ((tries 400))
    (cond ((ok?) #t)
          ((= tries 0) (error "timed out waiting for" what (echo s) (screen s)))
          (else (sleep 25) (loop (- tries 1))))))

;; Put point on the row holding NEEDLE.
(define (go s needle)
  (let* ((lines (string-split (screen s) "\n"))
         (at (list-index (lambda (l) (string-contains l needle)) lines)))
    (unless at (error "no row has" needle (screen s)))
    (let ((pos (apply + (map (lambda (l) (+ 1 (bytevector-length (string->utf8 l)))) (take lines at)))))
      (view-set-ranges! (session-view s) (list (list pos pos)) 0))))
;; A row of the graph, not of the header.
(define (go-change s name) (go s (string-append (short-id s name) " ")))
(define (short-id s name)
  (let* ((log (cadr (string-split (screen s) "▾ Log")))
         (line (find (lambda (l) (string-contains l (string-append " " name "  "))) (string-split log "\n"))))
    (unless line (error "not in the graph" name (screen s)))
    ;; Point goes to the graph's row: its fold marker comes before the ID.
    (string-append "▸ " (car (string-split (cadr (string-split line "▸ ")) " ")))))

(define (named name) (string-append "subject(exact:" (call-with-output-string (lambda (p) (write name p))) ")"))
(define (parents dir name)
  (sort (filter (lambda (l) (not (string=? l "")))
                (string-split (jj dir "--ignore-working-copy" "log" "--no-graph" "-r" (string-append "parents(" (named name) ")")
                                  "-T" "description.first_line() ++ \"\\n\"") "\n")) string<?))
(define (count-of dir revset)
  (- (length (string-split (jj dir "--ignore-working-copy" "log" "--no-graph" "-r" revset "-T" "\"x\\n\"") "\n")) 1))
(define (write-text dir name text) (replace-file (string-append dir "/" name) text))
(define (record! s dir) (jj dir "status") (press-keys s "g"))
(define (shown s name) (until s name (lambda () (has? (screen s) (string-append " " name "  ")))))
(define (ran s verb) (until s verb (lambda () (string-prefix? (string-append "jj " verb) (echo s)))))


;; base - alpha - bravo - charlie (@), and mainline (main) on base; alpha
;; edits f.txt, bravo b.txt, charlie c.txt.
(define (with-stack f)
  (call-with-temporary-directory
    (lambda (dir)
      (jj dir "git" "init")
      (jj dir "config" "set" "--repo" "user.name" "Flow Test")
      (jj dir "config" "set" "--repo" "user.email" "flow@example.test")
      (write-text dir "f.txt" "1\n") (jj dir "commit" "-m" "base")
      (write-text dir "f.txt" "one\n") (jj dir "commit" "-m" "alpha")
      (write-text dir "b.txt" "b\n") (jj dir "commit" "-m" "bravo")
      (write-text dir "c.txt" "c\n") (jj dir "describe" "-m" "charlie")
      (jj dir "new" "--no-edit" "-m" "mainline" (named "base"))
      (jj dir "bookmark" "set" "main" "-r" (named "mainline"))
      (let ((s (start-session (make-view (file-document (string-append dir "/f.txt")) "user") "emacs")))
        (press-keys s "C-x g")
        (until s "the graph" (lambda () (and (has? (screen s) "▾ Log") (has? (screen s) "mainline"))))
        (f s dir)))))

(define-test "moving to the destination is enough to rebase a stack"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go-change s "alpha")
      (press-keys s "r")
      (assert-true (has? (screen s) " SOURCE  "))
      (press-keys s "RET")
      (assert-true (has? (echo s) "Move to the destination"))
      (press-keys s "n")
      (assert-true (has? (menu) "jj rebase -s "))
      (press-keys s "RET")
      (ran s "rebase")
      (assert-equal '("mainline") (parents dir "alpha"))
      (assert-equal '("bravo") (parents dir "charlie"))
      (assert-false (has? (screen s) " SOURCE  "))
      (press-keys s "u")
      (until s "undo" (lambda () (string=? (echo s) "Undone · U redoes")))
      (assert-equal '("base") (parents dir "alpha")))))

(define-test "one change moves alone, before another, or onto two as a merge"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go-change s "charlie")
      ;; r at the source turns -s to -r; the pick follows, not point.
      (press-keys s "r r n n B")
      (assert-true (has? (menu) "jj rebase -r "))
      (press-keys s "RET")
      (ran s "rebase")
      (assert-equal '("base") (parents dir "charlie"))
      (assert-equal '("charlie") (parents dir "alpha"))
      (until s "the new graph" (lambda () (not (has? (screen s) " BEFORE  "))))
      (press-keys s "g")
      (until s "charlie below alpha"
             (lambda ()
               (let ((log (cadr (string-split (screen s) "▾ Log"))))
                 (< (string-contains log " alpha  ") (string-contains log " charlie  ")))))
      (go-change s "bravo") (press-keys s "r") (go-change s "charlie") (press-keys s "o") (go-change s "mainline")
      (press-keys s "o RET")
      (ran s "rebase")
      (assert-equal '("charlie" "mainline") (parents dir "bravo")))))

(define-test "a rebase says which conflicts it made"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (jj dir "new" "-m" "clash" "main") (write-text dir "f.txt" "uno\n") (record! s dir) (shown s "clash")
      ;; The whole stack shows, though the working copy left it.
      (go-change s "alpha")
      (press-keys s "r") (go-change s "clash") (press-keys s "o RET")
      (ran s "rebase")
      (assert-true (has? (echo s) "New conflicts appeared in 3 commits")))))

(define-test "a destination outside the graph is read, a file saved meanwhile"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (press-keys s "/ C-a C-k") (type-text s "::@ ~ root()") (press-keys s "RET")
      (until s "no mainline" (lambda () (not (has? (screen s) "mainline"))))
      (go-change s "bravo")
      (press-keys s "r - o")
      (until s "the prompt" (lambda () (minibuffer-open? s)))
      (write-text dir "c.txt" "saved\n") (jj dir "status")
      (type-text s "main") (press-keys s "RET")
      (assert-true (has? (menu) "-o main"))
      (press-keys s "RET")
      (ran s "rebase")
      (assert-equal '("mainline") (parents dir "bravo"))
      (assert-equal "saved\n" (jj dir "file" "show" "-r" (named "charlie") "c.txt")))))

(define-test "marks follow a change that is rewritten"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go-change s "bravo") (press-keys s "m")
      (jj dir "describe" "-r" (named "alpha") "-m" "alpha again") (press-keys s "g") (shown s "alpha again")
      (go-change s "mainline")
      (press-keys s "r RET")
      (ran s "rebase")
      (assert-equal '("mainline") (parents dir "bravo")))))

(define-test "joining two described changes edits both descriptions"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go-change s "charlie")
      (press-keys s "s s")
      (until s "the message" (lambda () (string=? "bravo\n\ncharlie\n" (screen s))))
      ;; The change moves on while the message is written.
      (write-text dir "c.txt" "later\n") (jj dir "status")
      (press-keys s "C-c C-c")
      (ran s "squash")
      (assert-equal "bravo\n\ncharlie\n"
                    (jj dir "--ignore-working-copy" "log" "--no-graph" "-r" (named "bravo") "-T" "description"))
      (assert-equal "later\n" (jj dir "--ignore-working-copy" "file" "show" "-r" (named "bravo") "c.txt")))))

(define-test "marked changes are squashed into the change at point"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go-change s "charlie") (press-keys s "m") (go-change s "bravo") (press-keys s "m") (go-change s "alpha")
      (press-keys s "s - u s")
      (ran s "squash")
      (assert-equal "alpha\n" (jj dir "--ignore-working-copy" "log" "--no-graph" "-r" (named "alpha") "-T" "description"))
      (assert-equal "b\n" (jj dir "--ignore-working-copy" "file" "show" "-r" (named "alpha") "b.txt"))
      (assert-equal 0 (count-of dir (string-append (named "bravo") " | " (named "charlie")))))))

(define-test "taking a change's only file leaves its description"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go s "added  c.txt")
      (press-keys s "s s")
      (ran s "squash")
      (assert-equal "c\n" (jj dir "--ignore-working-copy" "file" "show" "-r" (named "bravo") "c.txt"))
      (assert-equal 1 (count-of dir (string-append (named "charlie") " & empty()"))))))

(define-test "duplicate, and revert before the working copy"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go-change s "alpha")
      (press-keys s "y") (go-change s "mainline") (press-keys s "o y")
      (ran s "duplicate")
      (assert-equal 2 (count-of dir (named "alpha")))
      (assert-equal 1 (count-of dir (string-append (named "alpha") " & children(main)")))
      (until s "the copy" (lambda () (= 3 (length (string-split (screen s) " alpha  ")))))
      (go-change s "bravo")
      (press-keys s "V V")
      (ran s "revert")
      (assert-equal '("Revert \"bravo\"") (parents dir "charlie")))))

(define (id-of dir name) (jj dir "--ignore-working-copy" "log" "--no-graph" "-r" (named name) "-T" "commit_id"))
(define (diverge! s dir)
  (let ((op (jj dir "op" "log" "-n" "1" "--no-graph" "-T" "id")))
    (jj dir "describe" "-r" (named "alpha") "-m" "alpha one")
    (jj dir "--at-op" op "describe" "-r" (named "alpha") "-m" "alpha two"))
  (record! s dir) (shown s "alpha two") (shown s "alpha one"))

(define-test "a mark never moves to the other side of a divergence"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      ;; Marked before: neither side is what was marked.
      (go-change s "alpha") (press-keys s "m")
      (diverge! s dir)
      (until s "the notice" (lambda () (has? (screen s) "1 mark dropped")))
      (assert-false (has? (screen s) "▸ * "))
      ;; Marked on one side, which is then rewritten.
      (go s " alpha two  ") (press-keys s "m")
      (assert-false (has? (screen s) "mark dropped"))
      (jj dir "describe" "-r" (id-of dir "alpha two") "-m" "alpha three")
      (press-keys s "g") (shown s "alpha three")
      (assert-false (has? (screen s) "▸ * "))
      (assert-true (has? (screen s) "1 mark dropped")))))

(define-test "a bookmark named as a commit is not that commit"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (jj dir "bookmark" "set" (id-of dir "alpha") "-r" (named "bravo"))
      (go-change s "alpha")
      (press-keys s "y y")
      (ran s "duplicate")
      (assert-equal 2 (count-of dir (named "alpha")))
      (assert-equal 1 (count-of dir (named "bravo"))))))

(define-test "C-g leaves a value being read, then the menu"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (define (leaves menu-key flag title)
        (go-change s "bravo")
        (press-keys s menu-key) (press-keys s flag)
        (until s "the prompt" (lambda () (minibuffer-open? s)))
        (press-keys s "C-g")
        (assert-false (minibuffer-open? s))
        (assert-true (has? (menu) title))
        (press-keys s "C-g")
        (assert-equal "" (menu)))
      (leaves "r" "- o" "Rebase")
      (assert-false (has? (screen s) " SOURCE  "))
      (leaves "o" "- m" "New change")
      ;; Left before there was anything to read from: no prompt comes.
      (go-change s "bravo") (press-keys s "r - o C-g") (sleep 500)
      (assert-false (minibuffer-open? s)))))

(define-test "a revset of several changes is squashed as they are"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go-change s "alpha")
      (press-keys s "s c - f")
      (until s "the prompt" (lambda () (minibuffer-open? s)))
      (type-text s "subject(exact:\"bravo\") | subject(exact:\"charlie\")") (press-keys s "M-RET s")
      (until s "the message" (lambda () (string-prefix? "alpha\n\n" (screen s))))
      (press-keys s "C-c C-c")
      (ran s "squash")
      (assert-equal 0 (count-of dir (string-append (named "bravo") " | " (named "charlie"))))
      (assert-equal "c\n" (jj dir "--ignore-working-copy" "file" "show" "-r" (named "alpha") "c.txt")))))

(define-test "a squash message keeps the destination it was opened for"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      ;; A sibling with the same description takes the bookmark meanwhile.
      (jj dir "new" "--no-edit" "-m" "mainline" (named "base"))
      (let ((there (jj dir "log" "--no-graph" "-r" "main" "-T" "change_id"))
            (other (jj dir "log" "--no-graph" "-r" (string-append (named "mainline") " ~ main") "-T" "change_id")))
        (record! s dir) (go-change s "charlie")
        (press-keys s "s - t")
        (until s "the prompt" (lambda () (minibuffer-open? s)))
        (type-text s "main") (press-keys s "RET s")
        (until s "the message" (lambda () (string=? "mainline\n\ncharlie\n" (screen s))))
        (jj dir "bookmark" "set" "--allow-backwards" "main" "-r" other)
        (press-keys s "C-c C-c")
        (ran s "squash")
        (assert-equal "c.txt\n" (jj dir "--ignore-working-copy" "diff" "--name-only" "-r" there))
        (assert-equal "" (jj dir "--ignore-working-copy" "diff" "--name-only" "-r" other))))))

(define-test "a merge has no parent to squash into unasked"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (jj dir "new" "-m" "merged" (named "charlie") "main") (write-text dir "m.txt" "m\n") (record! s dir) (shown s "merged")
      (go-change s "merged")
      (press-keys s "s s")
      (until s "the refusal" (lambda () (has? (echo s) "several parents")))
      (assert-true (has? (screen s) "Jujutsu workspace")))))

(define-test "squash says what it takes wherever point goes, and leaves a stale patch"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go s "added  c.txt") (press-keys s "s")
      (go-change s "alpha") (press-keys s "n")
      (assert-true (has? (menu) "Whole file · c.txt"))
      (press-keys s "C-g")
      (go-change s "charlie") (press-keys s "RET")
      (until s "the patch" (lambda () (has? (screen s) "F changed files")))
      (press-keys s "s - u s")
      (until s "the graph" (lambda () (has? (screen s) "Jujutsu workspace")))
      (assert-equal 0 (count-of dir (named "charlie"))))))

(define-test "g reads a changed default revset"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (jj dir "config" "set" "--repo" "revsets.log" "main")
      (press-keys s "g")
      (until s "only main" (lambda () (has? (screen s) "Log · main (1)"))))))

(define-test "a place picked for a revert replaces the default one"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go-change s "charlie")
      (press-keys s "V")
      (assert-true (has? (menu) " -B @"))
      (go-change s "alpha") (press-keys s "B")
      (assert-false (has? (menu) " -B @"))
      (press-keys s "RET")
      (ran s "revert")
      (assert-equal '("Revert \"charlie\"") (parents dir "alpha")))))

(define-test "a commit takes only what its preview showed, and keeps the message"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (define (refused part)
        (press-keys s "C-c C-c")
        (until s part (lambda () (has? (echo s) part)))
        (assert-equal 1 (count-of dir (string-append (named "charlie") " & @"))))
      (go-change s "charlie") (press-keys s "c")
      (until s "the message" (lambda () (string=? "charlie\n" (screen s))))
      (type-text s "New ")
      (write-text dir "c.txt" "later\n")
      (refused "Working copy changed")
      (refused "since this preview")
      (press-keys s "C-c C-k")
      (until s "the graph" (lambda () (has? (screen s) "Jujutsu workspace")))
      (press-keys s "c")
      (until s "the message kept" (lambda () (string=? "New charlie\n" (screen s))))
      (press-keys s "C-c C-c")
      (ran s "commit")
      (assert-equal 1 (count-of dir (string-append (named "New charlie") " & @-")))
      (assert-equal "later\n" (jj dir "--ignore-working-copy" "file" "show" "-r" "@-" "c.txt")))))

(define-test "the abandon that ends a divergence is not refused for it"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (diverge! s dir)
      (go s " alpha two  ")
      (press-keys s "x")
      (until s "the question" (lambda () (has? (echo s) "(y or n)")))
      (press-keys s "y")
      (ran s "abandon")
      (assert-equal 0 (count-of dir (named "alpha two")))
      (assert-equal 1 (count-of dir (named "alpha one"))))))

(define-test "saving a file keeps an open description and bookmark prompt good"
  #:timeout 60
  (with-stack
    (lambda (s dir)
      (go-change s "charlie")
      (press-keys s "b b")
      (until s "the bookmark prompt" (lambda () (minibuffer-open? s)))
      (write-text dir "c.txt" "first\n") (jj dir "status")
      (type-text s "topic") (press-keys s "RET")
      (ran s "bookmark set")
      (assert-equal 1 (count-of dir (string-append (named "charlie") " & topic")))
      (press-keys s "d")
      (until s "the description" (lambda () (string=? "charlie\n" (screen s))))
      (type-text s "New ")
      (write-text dir "c.txt" "second\n") (jj dir "status")
      (press-keys s "C-c C-c")
      (ran s "describe")
      (assert-equal 1 (count-of dir (named "New charlie"))))))
