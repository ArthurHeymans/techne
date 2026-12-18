;;; Changing TODO states in Org buffers as Arthur's Doom Emacs does:
;;; C-c C-t asks with one key when the keywords have fast keys (the
;;; default ones, Doom's, do) and cycles otherwise; S-<right> and S-<left>
;;; go through all the keywords; C-S-<right> and C-S-<left> switch
;;; sequences.

(import (techne test))
(test-file #:environment 'editor)
(require "../../../lisp/editor/main.scm")
(require "../../../lisp/editor/session.scm")
(require "../../../lisp/editor/dispatch.scm")
(require "../../../lisp/editor/modes.scm")
(require "../../../lisp/editor/api.scm")
(require "../../../lisp/editor/which-key.scm")
(require "../../../lisp/editor/builtins.scm")

(define (editing text)
  (let ((s (start-session (make-view (make-document text) "user") "emacs")))
    (unless (find-package '(techne org)) (activate-command-package! '(techne org)))
    (set-buffer-mode! (current-buffer s) 'org-mode)
    (set-option! 'org-log-done #f #:buffer (current-buffer s))
    s))

(define (text s) (document-string (session-document s)))
(define (run s keys) (press-keys s keys) s)

(define-test "C-c C-t asks for the state with one key"
  (let ((s (run (editing "* Task\n") "C-c C-t")))
    (let ((hints (editor-key-hints s)))
      (check "the keys are shown in the keywords' order"
             '("t" "p" "r" "s" "w" "h" "i" "d" "k" "e" "T" "S" "W" "D" "o" "y" "n" "SPC" "C-g")
             (map car hints))
      (check "with the keyword" "TODO" (cadr (assoc "t" hints))))
    (check "the prompt" "[a-z..]:Set [SPC]:clear" (sget s 'message))
    (check "nothing changed yet" "* Task\n" (text s))
    (run s "s")
    (check "s sets STRT" "* STRT Task\n" (text s))
    (check "the choices are gone" '() (editor-key-hints s))
    (run s "C-c C-t d")
    (check "d sets DONE" "* DONE Task\n" (text s))
    (run s "C-c C-t SPC")
    (check "SPC clears it" "* Task\n" (text s))
    (run s "C-/")
    (check "one undo per change" "* DONE Task\n" (text s))))

(define-test "C-g leaves the state, another key asks again"
  (let ((s (run (editing "* TODO Task\n") "C-c C-t x")))
    (check "x is not a choice" "* TODO Task\n" (text s))
    (check "still asking" #t (pair? (editor-key-hints s)))
    (run s "C-g")
    (check "quit" "Quit" (sget s 'message))
    (check "unchanged" "* TODO Task\n" (text s))
    (run s "C-e a")
    (check "keys type again" "* TODO Taska\n" (text s))))

(define-test "DONE by its key logs CLOSED"
  (let ((s (editing "* TODO Task\n")))
    (set-option! 'org-log-done 'time #:buffer (current-buffer s))
    (run s "C-c C-t d")
    (check-true "CLOSED" (string-contains (text s) "CLOSED: ["))))

(define-test "keywords with a space, as [ ]"
  (let ((s (run (editing "* Task\n") "C-c C-t T")))
    (check "T sets [ ]" "* [ ] Task\n" (text s))
    (run s "C-c C-t D")
    (check "[ ] is a keyword it replaces" "* [X] Task\n" (text s))))

(define-test "a file's own keywords"
  (let ((s (run (editing "#+TODO: A(a) B(b) | C(c)\n* Task\n") "C-n C-c C-t")))
    (check "its keys" '("a" "b" "c" "SPC" "C-g") (map car (editor-key-hints s)))
    (run s "b")
    (check "b sets B" "#+TODO: A(a) B(b) | C(c)\n* B Task\n" (text s)))
  (let ((s (run (editing "#+TODO: A B | C\n* Task\n") "C-n C-c C-t")))
    (check "without keys C-c C-t cycles" "#+TODO: A B | C\n* A Task\n" (text s))
    (run s "C-c C-t C-c C-t C-c C-t")
    (check "through the sequence to none" "#+TODO: A B | C\n* Task\n" (text s))))

(define-test "S-<right> and S-<left> go through every keyword"
  (let ((s (run (editing "* REVIEW Task\n") "S-<right>")))
    (check "past a sequence's last keyword" "* [ ] Task\n" (text s))
    (run s "S-<left> S-<left>")
    (check "back" "* KILL Task\n" (text s)))
  (check "from none back to the last" "* NO Task\n" (text (run (editing "* Task\n") "S-<left>")))
  (check "past the last to none" "* Task\n" (text (run (editing "* NO Task\n") "S-<right>"))))

(define-test "C-S-<right> switches sequences, a number picks a keyword"
  (let ((s (run (editing "* WAIT Task\n") "C-S-<right>")))
    (check "the next sequence's first" "* [ ] Task\n" (text s))
    (run s "C-S-<right>")
    (check "and the next" "* OKAY Task\n" (text s))
    (run s "C-S-<right>")
    (check "round to the first" "* TODO Task\n" (text s))
    (run s "C-S-<left>")
    (check "C-S-<left> goes back" "* OKAY Task\n" (text s)))
  (check "C-u 2 C-c C-t" "* PROJ Task\n" (text (run (editing "* Task\n") "C-u 2 C-c C-t"))))

(define-test "keywords without a key get one, as Org assigns them"
  (let ((s (run (editing "* TODO Task\n") "C-c C-t")))
    (check "REVIEW on e" "REVIEW" (cadr (assoc "e" (editor-key-hints s))))
    (run s "e")
    (check "e sets REVIEW" "* REVIEW Task\n" (text s)))
  (let ((s (run (editing "#+TODO: TODO(t) | DONE\n* Task\n") "C-n C-c C-t")))
    (check "DONE gets d" '("t" "d" "SPC" "C-g") (map car (editor-key-hints s)))))

(define-test "the picker changes the heading it was opened on"
  (let ((s (run (editing "* TODO First\n* TODO Second\n") "C-c C-t")))
    (view-set-ranges! (session-view s) '((13 13)) 0)
    (run s "w")
    (check "First is WAIT, Second untouched" "* WAIT First\n* TODO Second\n" (text s))))

(define-test "a choice key may not be another's prefix"
  (let ((s (editing "* Task\n")))
    (check-true "refused" (guard (e (#t #t)) (read-multiple-choice s "?" '(("k" "a" 1) ("k x" "b" 2)) (lambda (s v) #f)) #f))))

(define-test "a second prompt quits the first"
  (let ((s (run (editing "* TODO Task\n") "C-c C-t")))
    (read-multiple-choice s "Other: " '(("a" "A" a)) (lambda (s v) (message! s "took a")))
    (check "the second's keys" '("a" "C-g") (map car (editor-key-hints s)))
    (run s "a")
    (check "its choice" "took a" (sget s 'message))
    (check "the first changed nothing" "* TODO Task\n" (text s))
    (check "no prompt left" #f (sget s 'transient))))
