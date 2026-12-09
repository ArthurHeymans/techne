;;; Editor-environment tests for `(techne sequence)` over document ropes
;;; and regexp matches.
(import (techne) (techne sequence) (techne test) (srfi 115))
(test-file #:environment 'editor)

(define (make-test-doc text)
  (make-document text))

(define-suite "document rope sequences"
  (define-test "in-lines and in-document-lines handle LF, CRLF, Unicode, chunking, and mutation"
    (let ((doc (make-test-doc "alpha\r\nβeta\ngamma\nδelta")))
      (assert-equal '("alpha" "βeta" "gamma" "δelta")
        (for/list ((line (in-lines doc #:chunk-size 2)))
          line))
      (assert-equal '((0 "alpha" 1) (7 "βeta" 2) (13 "gamma" 3) (19 "δelta" 4))
        (for/list (((start text num) (in-document-lines doc #:chunk-size 2)))
          (list start text num)))
      (assert-equal '("gamma" "δelta")
        (for/list ((line (in-lines doc #:from 13 #:chunk-size 1)))
          line))
      ;; Mutating the document mid-iteration raises instead of yielding stale lines.
      (let ((v (make-view doc "test")))
        (assert-raises "changed during iteration"
          (for ((line (in-lines doc #:chunk-size 1)))
            (view-edit! v '((0 0 "inserted\n")) "new"))))))

  (define-test "rope lines cross chunk refill while suspended and run cleanup on early exit"
    (let* ((text (apply string-append
                        (for/list ((i (in-range 64)))
                          (string-append "line-" (number->string i) "\n"))))
           (doc (make-test-doc text))
           (ch (make-channel 1))
           (closed 0)
           (collected '())
           (t (spawn
                (lambda ()
                  (let ((inner (in-lines doc #:chunk-size 4)))
                    (for ((line (make-cursor (cursor-next! inner)
                                             (lambda ()
                                               ((cursor-close! inner))
                                               (set! closed (+ closed 1)))))
                          (i (in-range 100)))
                      (let ((cmd (channel-recv ch)))
                        (when (eq? cmd 'stop)
                          (error "stop-early"))
                        (set! collected (cons line collected)))))))))
      ;; Read 6 lines (crossing the chunk-size=4 refill) while suspending each step.
      (for ((i (in-range 6)))
        (channel-send ch 'next))
      (assert-equal 0 closed)
      (channel-send ch 'stop)
      (guard (e (#t #t)) (task-join t))
      (assert-equal 1 closed)
      (assert-equal '("line-5" "line-4" "line-3" "line-2" "line-1" "line-0") collected)))

  (define-test "in-matches over document rope handles Unicode, exact bounds, and empty matches"
    (let ((doc (make-test-doc "λ foo bar123 baz456")))
      (assert-equal '("bar123" "baz456")
        (for/list ((span (in-matches '(: (+ alphabetic) (+ numeric)) doc)))
          (document-substring doc (car span) (cadr span)))))
    ;; Bounded #:end truncates greedy matches and stays consistent with unbounded search.
    (let ((doc (make-test-doc "aaaa bb")))
      (assert-equal '((0 2))
        (for/list ((span (in-matches '(: (+ "a")) doc #:end 2))) span))
      (assert-equal '((2 4))
        (for/list ((span (in-matches '(: (+ "a") eos) doc #:start 2 #:end 4))) span))
      ;; bos anchors to document start 0, not nonzero #:start, with or without #:end.
      (assert-equal '()
        (for/list ((span (in-matches '(: bos (+ "a")) doc #:start 2))) span))
      (assert-equal '()
        (for/list ((span (in-matches '(: bos (+ "a")) doc #:start 2 #:end 4))) span)))
    ;; Empty matches step by grapheme consistently with and without #:end (combining marks).
    (let ((doc (make-test-doc "e\x301;a")))
      (assert-equal '((0 0) (3 3) (4 4))
        (for/list ((span (in-matches '(: (* "x")) doc))) span))
      (assert-equal '((0 0) (3 3) (4 4))
        (for/list ((span (in-matches '(: (* "x")) doc #:end (document-length doc)))) span)))))
