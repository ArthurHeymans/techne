(import (techne test))
(test-file #:environment 'editor)
(require "../main.scm")
(require "../minibuffer.scm")

(define-test "a one-shot source starts before the first redisplay"
  (let ((s (start-session (make-view (make-document "") "user") "emacs")))
    (completing-read s "Choose: " (async-source (lambda (_) '("First" "Second")) #:once #t))
    ;; Like the runtime, run ready tasks before taking the first snapshot.
    ;; The user hasn't typed anything to wake the editor again.
    (yield)
    (assert-equal 2 (minibuffer-match-count s))
    (abort-minibuffer! s)))
