;;; The region in the Emacs profile as Arthur's Doom Emacs has it:
;;; deleting a character deletes an active region (`delete-active-region`),
;;; typing, yanking and RET replace it (`delete-selection-mode`), and
;;; shifted motions select (`shift-select-mode`).

(import (techne test))
(test-file #:environment 'editor)
(require "../main.scm")
(require "../session.scm")
(require "../dispatch.scm")
(require "../commands.scm")
(require "../modes.scm")
(require "../buffers.scm")
(require "../minibuffer.scm")

(define (emacs text)
  (start-session (make-view (make-document text) "user") "emacs"))
(define (text s) (document-string (session-document s)))
(define (sel s) (view-ranges (session-view s)))
(define (run s keys) (press-keys s keys) s)

(define-test "DEL deletes the active region"
  (let ((s (run (emacs "one two three") "C-SPC M-f M-f DEL")))
    (check "the region is gone" " three" (text s))
    (check "the mark is not active" #f (sget s 'extend))
    (check "nothing was killed" #f (member "one two" (map car (kill-ring s))))
    (run s "C-/")
    (check "one undo brings it back" "one two three" (text s))))

(define-test "<delete> deletes the region, C-d a character"
  (check "<delete>" " two" (text (run (emacs "one two") "C-SPC M-f <delete>")))
  (check "C-d deletes it too, as delsel supersedes delete-char" "oe two" (text (run (emacs "one two") "C-f C-SPC C-f C-d")))
  (let ((s (emacs "one two")))
    (set-option! (quote delete-selection-mode) #f #:buffer (current-buffer s))
    (check "without delete-selection-mode C-d deletes a character" "on two" (text (run s "C-f C-SPC C-f C-d")))))

(define-test "DEL without a region or with a count deletes characters"
  (check "no region" "on two" (text (run (emacs "one two") "M-f DEL")))
  (check "an empty region" "on two" (text (run (emacs "one two") "M-f C-SPC DEL")))
  (check "a count" "one t" (text (run (emacs "one two") "C-e C-SPC C-a C-e C-u 2 DEL"))))

(define-test "delete-active-region kill and off"
  (let ((s (emacs "one two")))
    (set-option! 'delete-active-region 'kill #:buffer (current-buffer s))
    (run s "C-SPC M-f DEL")
    (check "kill: deleted" " two" (text s))
    (check "kill: saved" "one" (car (yank-text s))))
  (let ((s (emacs "one two")))
    (set-option! 'delete-active-region #f #:buffer (current-buffer s))
    (run s "C-SPC M-f DEL")
    (check "off: one character" "on two" (text s))))

(define-test "typing, yanking and RET replace the region"
  (check "typing" "x two" (text (run (emacs "one two") "C-SPC M-f x")))
  (check "RET" "\ntwo" (text (run (emacs "one two") "C-SPC M-f RET")))
  (check "yank" " two" (text (run (emacs "one two") "M-f M-d C-a C-SPC C-e C-y")))
  (let ((s (emacs "one two")))
    (set-option! 'delete-selection-mode #f #:buffer (current-buffer s))
    (run s "C-SPC M-f x")
    (check "without delete-selection-mode typing inserts at point" "onex two" (text s))
    (check "and the region is gone" #f (sget s 'extend))))

(define-test "shifted motions select"
  (let ((s (run (emacs "one two three") "S-<right> S-<right>")))
    (check "S-<right> selects" '((0 2)) (sel s))
    (check "the mark is active" #t (sget s 'extend))
    (run s "DEL")
    (check "and DEL deletes it" "e two three" (text s)))
  (check "C-S-<right> by words" '((0 3)) (sel (run (emacs "one two") "C-S-<right>")))
  (check "M-F by words" '((0 3)) (sel (run (emacs "one two") "M-F")))
  (check "S-<end>" '((0 7)) (sel (run (emacs "one two") "S-<end>")))
  (let ((s (run (emacs "one two three") "S-<right> S-<right> <right>")))
    (check "an unshifted motion deactivates it" #f (sget s 'extend))
    (check "and moves from point" '((3 3)) (sel s)))
  (let ((s (run (emacs "one two three") "C-SPC C-f C-f")))
    (check "C-SPC's region stays with unshifted motions" '((0 2)) (sel s)))
  (let ((s (run (emacs "one two three") "C-f C-SPC C-f S-<right> C-f")))
    (check "a shifted motion starts its own region" #f (sget s 'extend)))
  (let ((s (emacs "one two")))
    (set-option! 'shift-select-mode #f #:buffer (current-buffer s))
    (run s "S-<right> S-<right>")
    (check "without shift-select-mode it only moves" '((2 2)) (sel s))))

(define-test "a dragged region goes with the next motion"
  (let ((s (emacs "one two three")))
    (editor-click s (session-view s) 0 #f)
    (editor-click s (session-view s) 3 #t)
    (check "dragged" '((0 3)) (sel s))
    (run s "C-f")
    (check "deactivated" #f (sget s 'extend))))

(define-test "C-x k asks which buffer to kill, the focused one first"
  (let* ((s (emacs "one"))
         (other (make-generated-buffer! "*other*" (make-document "two") 'text-mode))
         (here (current-buffer s)))
    (run s "C-x k")
    (check-true "the minibuffer asks" (and (sget s 'minibuffer) #t))
    (check "nothing killed yet" #t (and (memq here (buffer-list)) #t))
    (check "the focused buffer is offered first" (buffer-name here) (candidate-text (minibuffer-selected s)))
    (run s "RET")
    (check "RET kills it" #f (memq here (buffer-list)))
    (let ((now (current-buffer s)))
      (run s "C-x k C-g")
      (check "C-g kills nothing" #t (and (memq now (buffer-list)) #t)))))

(define-test "C-SPC after a shifted selection starts a region of its own"
  (let ((s (run (emacs "abc") "S-<right> C-SPC C-f")))
    (check "the region runs from the mark" '((1 2)) (sel s))))
