;;; Generate an integer-contract client of the *actual* path macros. Each
;;; handler records its identity and argument positions in an affine term.
;;; The client specifies the expected trace directly from the edge sequence.
;;; Inputs are independent symbolic integers, not a few example payloads.
(import (techne) (srfi 1))
(require "declarations.scm")
(provide write-client)

(define (write-client port d paths)
  (define handlers (delete-duplicates (map cadddr (edges d))))
  (define (numbered prefix n) (string->symbol (string-append prefix (number->string n))))
  (define (emit form) (write form port) (newline port))
  (define (record handler input args)
    (let ((tag (+ 1 (list-index (lambda (h) (eq? h handler)) handlers))))
      (fold (lambda (arg t) `(+ (* 10 ,t) ,arg)) `(+ (* 10 ,input) ,tag) args)))
  (define (handler! h)
    (let* ((e (find (lambda (edge) (eq? h (cadddr edge))) (edges d)))
           (args (map (lambda (n) (numbered "arg" n)) (iota (length (cadr e)))))
           (body (record h 'seed args)))
      (emit `(define-verified-integer (,h seed ,@args) "Record an event."
               #:requires #t #:ensures (r) (= r ,body) ,body))))
  (define (client! es i)
    (let* ((next 0)
           (events (map (lambda (e)
                          (cons (car e) (map (lambda (_) (set! next (+ 1 next)) (numbered "p" next)) (cadr e)))) es))
           (args (append-map cdr events))
           (expected (fold (lambda (e event t) (record (cadddr e) t (cdr event))) 'seed es events))
           (name (numbered (string-append "trace-" (symbol->string (cadr d)) "-") i)))
      (emit `(define-verified-integer (,name seed ,@args) "Check a literal path."
               #:requires #t #:ensures (r) (= r ,expected) (,(cadr d) seed ,@events)))))
  (for-each handler! handlers)
  (emit d)
  (for-each client! paths (iota (length paths))))
