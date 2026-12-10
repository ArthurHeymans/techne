;;; Unit tests for `(techne sequence)` in a plain VM world.
(import (techne) (techne checkdoc) (techne sequence) (techne test) (srfi 115))

(define-record-type countdown
  (make-countdown n)
  countdown?
  (n countdown-n))

(define-method (sequence-start (cd countdown))
  (let ((i (countdown-n cd)))
    (make-cursor
      (lambda ()
        (if (> i 0)
            (let ((v i))
              (set! i (- i 1))
              v)
            sequence-end)))))

(define-suite "sequence protocol"
  (define-test "custom record type extends sequence-start"
    (assert-equal '(3 2 1)
      (for/list ((x (make-countdown 3))) x)))

  (define-test "sequence-end does not collide with #f, empty list, or eof"
    (let ((xs (list #f '() (eof-object) 0)))
      (assert-equal xs
        (for/list ((x xs)) x))))

  (define-test "cursor cleanup runs at most once even if closed manually"
    (let* ((calls 0)
           (c (make-cursor (lambda () sequence-end)
                           (lambda () (set! calls (+ calls 1))))))
      ((cursor-close! c))
      ((cursor-close! c))
      (assert-equal 1 calls))))

(define-suite "built-in sequences"
  (define-test "lists, vectors, bytevectors, and Unicode strings"
    (assert-equal '(10 20 30) (for/list ((x '(10 20 30))) x))
    (assert-equal '() (for/list ((x '())) x))
    (assert-raises "improper list" (for/list ((x '(1 . 2))) x))
    (assert-equal '(2 3) (for/list ((x (in-vector #(1 2 3 4) 1 3))) x))
    (assert-equal '(65 66 67) (for/list ((b #u8(65 66 67))) b))
    (assert-equal '(#\a #\λ #\😀 #\z) (for/list ((c "aλ😀z")) c))
    (assert-equal '(#\λ #\😀) (for/list ((c (in-string "aλ😀z" 1 3))) c)))

  (define-test "in-range supports 1, 2, and 3 arguments and rejects non-progressing steps"
    (assert-equal '(0 1 2 3) (for/list ((i (in-range 4))) i))
    (assert-equal '(2 3 4) (for/list ((i (in-range 2 5))) i))
    (assert-equal '(10 7 4 1) (for/list ((i (in-range 10 0 -3))) i))
    (assert-equal '() (for/list ((i (in-range 5 2))) i))
    (assert-raises "step must not be zero" (in-range 0 5 0))
    (assert-raises "non-NaN" (in-range 1.0 0.0 +nan.0))
    (assert-raises "non-NaN" (in-range +nan.0 5.0 1.0))
    (assert-raises "step does not advance"
      (for ((x (in-range 1e20 2e20 1))) x)))

  (define-test "hash tables (strong and weak) iterate, check arity, and detect mutation"
    (let ((ht (make-hash-table equal?)))
      (hash-table-set! ht "a" 1)
      (hash-table-set! ht "b" 2)
      (hash-table-set! ht "c" 3)
      (assert-equal 6
        (for/fold ((sum 0)) (((k v) ht))
          (+ sum v)))
      (assert-equal 6
        (for/fold ((sum 0)) ((v (in-hash-values ht)))
          (+ sum v)))
      (assert-equal 3
        (length (for/list ((k (in-hash-keys ht))) k)))
      (assert-equal 6
        (for/fold ((sum 0)) ((p (in-hash-pairs ht)))
          (+ sum (cdr p))))
      ;; Single-variable clause over multi-value in-hash raises an arity error.
      (assert-raises error-object?
        (for/list ((x ht)) x))
      (assert-raises "changed during iteration"
        (for (((k v) ht))
          (hash-table-set! ht "d" 4))))
    ;; Weak hash tables iterate without crashing.
    (let ((weak (make-weak-hash-table eq?))
          (k1 (list 'a))
          (k2 (list 'b)))
      (hash-table-set! weak k1 10)
      (hash-table-set! weak k2 20)
      (assert-equal 30
        (for/fold ((sum 0)) (((k v) weak))
          (+ sum v)))))

  (define-test "in-lines over strings and input ports"
    (assert-equal '("one" "two" "three")
      (for/list ((line (in-lines "one\ntwo\r\nthree\n"))) line))
    (assert-equal '("one" "two")
      (for/list ((line (in-lines "one\ntwo"))) line))
    (assert-equal '()
      (for/list ((line (in-lines ""))) line))
    (let ((p (open-input-string "alpha\nbeta\ngamma\n")))
      (assert-equal '("alpha" "beta")
        (for/list ((line (in-lines p #:close? #t))
                   (i (in-range 2)))
          line))
      (assert-raises error-object? (read-char p))))

  (define-test "in-matches over strings with submatches, Unicode, and empty matches"
    (assert-equal '(("a1" "1") ("b22" "22"))
      (for/list ((m (in-matches '(: ($ alphabetic) ($ (+ numeric))) "λ a1 — b22!")))
        (list (regexp-match-submatch m 0) (regexp-match-submatch m 2))))
    ;; ^ anchors to #:start, not each subsequent search position.
    (assert-equal '("ab")
      (for/list ((m (in-matches '(: bos (+ alphabetic)) "12ab cd" #:start 2)))
        (regexp-match-submatch m 0)))
    ;; Empty matches advance without looping forever.
    (assert-equal '("" "" "")
      (for/list ((m (in-matches '(: (* "x")) "λa")))
        (regexp-match-submatch m 0)))))

(define-suite "iteration forms and cleanup"
  (define-test "parallel iteration, guards, zero-clause loops, and accumulator shadowing"
    (assert-equal '((0 . a) (1 . b))
      (for/list ((i (in-range 10)) (x '(a b)))
        (cons i x)))
    (assert-equal '((2 . b) (4 . d))
      (for/list ((x '(1 2 3 4 5)) (y '(a b c d e)) #:when (even? x))
        (cons x y)))
    (assert-equal '(1 3 5)
      (for/list ((x (in-range 1 7)) #:unless (even? x)) x))
    (assert-equal '(0 1 2)
      (for/list ((x (in-range 10)) #:break (= x 3)) x))
    ;; Zero-clause loops execute once (matching Racket) and enforce accumulator arity.
    (assert-equal '(42) (for/list () 42))
    (assert-equal '() (for/list (#:when #f) 42))
    (assert-equal 15 (for/fold ((s 10)) () (+ s 5)))
    (assert-equal 10 (for/fold ((s 10)) (#:break #t) (+ s 5)))
    (assert-raises error-object?
      (for/fold ((acc 0)) () (values 1 2)))
    ;; Loop variable with the same name as an accumulator does not shadow exit value.
    (assert-equal 12
      (for/fold ((x 0)) ((x (in-range 3)))
        (+ x 10)))
    (assert-equal 11
      (for/fold ((x 0)) ((x (in-range 5)) #:break (= x 2))
        (+ x 10)))
    (call-with-values
      (lambda ()
        (for/fold ((sum 0) (count 0)) ((x '(2 4 6)))
          (values (+ sum x) (+ count 1))))
      (lambda (sum count)
        (assert-equal 12 sum)
        (assert-equal 3 count))))

  (define-test "cleanup runs on exit, preserves body errors, and propagates close errors on normal exit"
    (define (tracked-range n on-close)
      (let ((inner (in-range n)))
        (make-cursor (cursor-next! inner) on-close)))
    (let ((closed 0))
      (for ((x (tracked-range 3 (lambda () (set! closed (+ closed 1)))))) x)
      (assert-equal 1 closed))
    (let ((closed 0))
      (for ((x (tracked-range 10 (lambda () (set! closed (+ closed 1)))))
            #:break (= x 2))
        x)
      (assert-equal 1 closed))
    ;; Cleanup error does not mask the body's error, and all closers still run.
    (let ((closed 0))
      (assert-raises "body-boom"
        (for ((x (tracked-range 10 (lambda () (set! closed (+ closed 1)))))
              (y (tracked-range 10 (lambda () (error "close-boom")))))
          (when (= x 1) (error "body-boom"))))
      (assert-equal 1 closed))
    ;; On normal exit, a cleanup error is propagated after all closers run.
    (let ((closed 0))
      (assert-raises "close-boom"
        (for ((x (tracked-range 2 (lambda () (set! closed (+ closed 1)))))
              (y (tracked-range 2 (lambda () (error "close-boom")))))
          x))
      (assert-equal 1 closed))
    (let ((closed 0))
      (assert-equal 'escaped
        (call/cc
          (lambda (exit)
            (for ((x (tracked-range 10 (lambda () (set! closed (+ closed 1))))))
              (when (= x 2) (exit 'escaped))))))
      (assert-equal 1 closed))
    ;; If one closer escapes via call/cc, remaining closers still run.
    (let ((closed 0))
      (call/cc
        (lambda (outer)
          (for ((x (tracked-range 3 (lambda () (set! closed (+ closed 1)))))
                (y (tracked-range 3 (lambda () (outer 'escaped)))))
            x)))
      (assert-equal 1 closed))
    ;; If opening the 2nd sequence fails, the 1st cursor is still closed.
    (let ((closed 0))
      (assert-raises "open-fail"
        (for ((x (tracked-range 5 (lambda () (set! closed (+ closed 1)))))
              (y (error "open-fail")))
          x))
      (assert-equal 1 closed)))

  (define-test "task suspension mid-iteration does not close cursor early"
    (let* ((ch (make-channel 1))
           (closed 0)
           (seen '())
           (t (spawn
                (lambda ()
                  (let ((inner (in-range 4)))
                    (for ((x (make-cursor (cursor-next! inner)
                                          (lambda () (set! closed (+ closed 1))))))
                      (let ((delta (channel-recv ch)))
                        (set! seen (cons (+ x delta) seen)))))))))
      (channel-send ch 10)
      (channel-send ch 20)
      ;; Still suspended inside the loop: cursor must not be closed yet.
      (assert-equal 0 closed)
      (channel-send ch 30)
      (channel-send ch 40)
      (task-join t)
      (assert-equal 1 closed)
      (assert-equal '(43 32 21 10) seen))))

(define-suite "documentation"
  (define-test "module-documentation-problems reports zero issues on (techne sequence)"
    (assert-equal '() (module-documentation-problems '(techne sequence)))))
