(import (techne test) (techne protocol))

;; The producer and consumer share only the path, not the handlers.
(define-library (test output)
  (import (techne) (techne protocol))
  (export output)
  (begin
    (define (append-text p text) (write-string text p) p)
    (define (slice p text start end) (write-string text p start end) p)
    (define (finish p)
      (let ((text (get-output-string p))) (close-output-port p) text))
    (define-protocol output (closed)
      (writing (#:write (text) writing append-text)
               (#:slice (text start end) writing slice)
               (#:close () closed finish)))))
(import (test output))

(define-test "an imported path writes a real port and can pause before a self-loop"
  (let ((write #f) (close #f) (append-text #f))
    (assert-equal "one two" (output (open-output-string) (#:write "one") (#:slice "< two>" 1 5) #:close))
    (let* ((a (output (open-output-string) (#:write "one") #:suspend))
           (b (advance! a #:slice "< two>" 1 5)))
      (assert-true (protocol-handle? b))
      (assert-raises "already consumed" (advance! a #:close))
      (assert-equal "one two" (protocol-value (advance! b #:close))))))

(define (parse source) (eval-source source (current-module) "declaration.scm"))
(define-test "a rejected declaration cannot leave a callable macro behind"
  (assert-raises "duplicate" (parse "(define-protocol ambiguous (done)
    (open (#:finish () done car) (#:finish () done cdr)))"))
  (assert-raises "unbound" (parse "(ambiguous '(1 2) #:finish)"))
  (assert-raises "known-state" (parse "(lambda () (define-protocol bad (done)
    (open (#:finish () missing car))) #f)"))
  (assert-raises "duplicate" (parse "(define-protocol bad (done)
    (open (#:finish () done car)) (done (#:more () done cdr)))")))

;; A parameter must not capture the action or become a literal state name.
(define-syntax difference (syntax-rules () ((_ x y z) (- x y z))))
(define-protocol calculate (done) (open (#:subtract (difference open) done difference)))

(define-test "inline actions use the same arguments on either side of suspension"
  (assert-equal 3 (calculate 10 (#:subtract 2 5)))
  (let ((h (calculate 10 #:suspend)))
    (assert-equal 3 (protocol-value (advance! h #:subtract 2 5)))))

(define (invoke-task thunk) (thunk))
(define-protocol run-task (done) (pending (#:run () done invoke-task)))

(define-test "a handler cannot re-enter its own step or confuse a returned handle with a continuation"
  (let* ((p #f) (inner (run-task (lambda () 3) #:suspend)))
    (set! p (run-task (lambda () (assert-raises "already consumed" (advance! p #:run)) inner) #:suspend))
    (let ((out (advance! p #:run)))
      (assert-true (protocol-result? out))
      (assert-equal 3 (protocol-value (advance! (protocol-value out) #:run))))))

(define-test "two tasks cannot both take one handle"
  (let* ((calls 0) (p (run-task (lambda () (set! calls (+ calls 1)) 'ok) #:suspend))
         (attempt (lambda () (guard (e (#t (error-object-message e))) (protocol-value (advance! p #:run)))))
         (a (spawn attempt)) (b (spawn attempt)) (x (task-join a)) (y (task-join b)))
    (assert-equal 1 calls)
    (assert-equal '(ok "protocol handle already consumed") (if (eq? x 'ok) (list x y) (list y x)))))

(define-test "a suspended path sees the same replacement handler as a direct path"
  (let ((saved invoke-task) (h (run-task (lambda () 'old) #:suspend)))
    (dynamic-wind
      (lambda () (set! invoke-task (lambda (work) 'new)))
      (lambda ()
        (assert-equal 'new (run-task (lambda () 'old) #:run))
        (assert-equal 'new (protocol-value (advance! h #:run))))
      (lambda () (set! invoke-task saved)))))
