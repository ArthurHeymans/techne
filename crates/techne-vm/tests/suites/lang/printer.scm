;;; write produces text read gives back as an equal datum.

(define (round-trip x)
  (read (open-input-string (call-with-output-string (lambda (p) (write x p))))))

(test-begin "printer")

(test '(1 "two" #\3 4.5 sym) (round-trip '(1 "two" #\3 4.5 sym)))
(test "a\nb\t\"c\"\\" (round-trip "a\nb\t\"c\"\\"))
(test (string #\x0 #\x7f) (round-trip (string #\x0 #\x7f)))
(test "\"\\x0;\"" (call-with-output-string (lambda (p) (write (string #\x0) p))))
(test (string->symbol "a b") (round-trip (string->symbol "a b")))
(test (string->symbol "") (round-trip (string->symbol "")))
(test (string->symbol "1") (round-trip (string->symbol "1")))
(test '#(1 (2 . 3) #(4)) (round-trip '#(1 (2 . 3) #(4))))
(test (list #\space #\newline #\x3bb) (round-trip (list #\space #\newline #\x3bb)))
(test (expt 2 100) (round-trip (expt 2 100)))
(test -0.0 (round-trip -0.0))

;; Cycles are written with datum labels, and read back.
(define (circular . xs) (let ((l (list-copy xs))) (set-cdr! (last-pair l) l) l))
(test "#0=(1 2 . #0#)" (call-with-output-string (lambda (p) (write (circular 1 2) p))))
(test #t (equal? (circular 1 2) (round-trip (circular 1 2))))
(test #t (let ((v (vector 1 #f))) (vector-set! v 1 v) (equal? v (round-trip v))))
(test "((1) (1))" (call-with-output-string (lambda (p) (let ((s (list 1))) (write (list s s) p)))))
(test #f (list? (circular 1 2)))
;; A non-cyclic prefix need not end at a cycle detector's checkpoint.
(let ((xs (append (iota 17) (circular 1 2 3 4 5))))
  (test #f (list? xs))
  (test-error (length xs))
  (test-error (apply + xs)))
(test #f (list? (circular 1)))
(test 33 (length (make-list 33 'same)))
(test #t (equal? (circular 1 2) (circular 1 2 1 2)))

;; `#!fold-case` holds for the rest of the port, until `#!no-fold-case`.
(define (read-each text)
  (let ((p (open-input-string text)))
    (let loop ((d (read p)) (all '())) (if (eof-object? d) (reverse all) (loop (read p) (cons d all))))))
(test '(A b c (d |E|) F g) (read-each "A #!fold-case B C (D |E|) #!no-fold-case F g"))
;; Several values print as what they are.
(test "#<values 1 2>" (call-with-output-string (lambda (p) (write (values 1 2) p))))
;; What the end of a file that grows says holds for what is written after.
(define growing (string-append (car (command-line)) ".growing"))
(define (write-growing . texts) (call-with-output-file growing (lambda (p) (for-each (lambda (t) (display t p)) texts))))
(write-growing "#!fold-case X #!no-fold-case\n")
(define grown (open-input-file growing))
(test '(x #t) (let* ((a (read grown)) (b (read grown))) (list a (eof-object? b))))
(write-growing "#!fold-case X #!no-fold-case\n" "UPPER\n")
(test 'UPPER (read grown))
(delete-file growing)
(test #t (apply eq? (read-each "#!fold-case Straße STRASSE")))
(test '("|λ|" "λ" "|a b|") (map (lambda (w s) (let ((p (open-output-string))) (w s p) (get-output-string p))) (list write display write) (list 'λ 'λ '|a b|)))
(test '(a "bc" d) (read-each "a ; comment\r\"b\\\r  c\" d"))
(define lines (open-input-string "a\rb\r\nc\n\rd"))
(test '("a" "b" "c" "" "d" #t) (let* ((a (read-line lines)) (b (read-line lines)) (c (read-line lines)) (d (read-line lines)) (e (read-line lines))) (list a b c d e (eof-object? (read-line lines)))))
(test '(b c) (read-each "#!fold-case\nB\n#| more\nlines |# C"))

(test-end)
