;;; Exception handlers run as frames of the raising task: they can wait,
;;; and a handler that waits still has the live restarts of the raise.

(test-begin "handlers")

(define (wait-then v) (sleep 1) v)

;; raise-continuable: the handler's value is the raise's, after a wait.
(test 43 (task-join (spawn (lambda ()
  (with-exception-handler (lambda (c) (wait-then 42))
    (lambda () (+ 1 (raise-continuable 'x))))))))

;; A VM error and a raise that cannot continue: the handler waits, then
;; invokes a restart of the raise.
(define (risky x)
  (restart-case (+ 1 (car x))
    (use-value (v) v)))
(test 7 (task-join (spawn (lambda ()
  (with-exception-handler (lambda (c) (sleep 1) (invoke-restart 'use-value 7))
    (lambda () (risky 5)))))))
(test 'from-handler (task-join (spawn (lambda ()
  (handler-bind ((symbol? (lambda (c) (sleep 1) (invoke-restart 'use-value 'from-handler))))
    (restart-case (raise 'oops) (use-value (v) v)))))))

;; Two tasks wait in their handlers for a choice while a third finishes;
;; a redefinition made meanwhile is what `retry` runs.
(define (compute n) (if (> n 1) (error "too big" n) n))
(define (attempt n)
  (let loop ()
    (restart-case (compute n)
      (retry () (loop))
      (use-value (v) v))))
(define waiting (make-channel 2))
(define (debugged n choices)
  (spawn (lambda ()
    (with-exception-handler
     (lambda (c)
       (channel-send waiting n)
       (apply invoke-restart (channel-recv choices)))
     (lambda () (attempt n))))))
(define a-choice (make-channel 1))
(define b-choice (make-channel 1))
(define a (debugged 2 a-choice))
(define b (debugged 3 b-choice))
(define c (spawn (lambda () (wait-then 'third))))
(test '(2 3) (list-sort < (list (channel-recv waiting) (channel-recv waiting))))
(test 'third (task-join c))
(set! compute (lambda (n) (* n 10)))
(channel-send a-choice '(retry))
(channel-send b-choice '(use-value -1))
(test '(20 -1) (list (task-join a) (task-join b)))

;; A `guard` none of whose clauses match raises again where the condition
;; was raised, having left it: an outer handler may return there.
(define trail '())
(define (note x) (set! trail (cons x trail)) x)
(define (trace thunk) (set! trail '()) (let ((v (thunk))) (list v (reverse trail))))
(define (in-wind thunk) (dynamic-wind (lambda () (note 'in)) thunk (lambda () (note 'out))))
(test '(43 (in out test in handler out))
      (trace (lambda ()
        (with-exception-handler (lambda (e) (note 'handler) 42)
          (lambda () (guard (e ((begin (note 'test) (string? e)) 'no) ((assq e '((y . 1))) => cdr)) (in-wind (lambda () (+ 1 (raise-continuable 'x))))))))))
(test '(outer (in out in out))
      (trace (lambda () (guard (e ((symbol? e) 'outer)) (guard (e ((string? e) 'inner)) (in-wind (lambda () (raise 'x))))))))
;; Tests are evaluated at the guard: its parameters, and what was left.
(define where (make-parameter 1))
(test 'here (guard (e ((= (where) 1) 'here)) (parameterize ((where 2)) (raise 'x))))
(test 'closed (let ((open #t)) (guard (e ((not open) 'closed)) (dynamic-wind (lambda () #f) (lambda () (raise 'x)) (lambda () (set! open #f))))))
;; What is raised again is the condition, whatever the variable is by then;
;; and the variable shadows the syntax of clauses.
(test 'first (guard (o (#t o)) (guard (i ((begin (set! i 'other) #f) 2)) (raise 'first))))
(test 'ok (guard (=> ((symbol? =>) => 'ok)) (raise 'x)))
(test 43 (with-exception-handler (lambda (e) 42) (lambda () (guard (else (else 9)) (+ 1 (raise-continuable #f))))))
;; Cleanup runs once: an `unwind-protect` is not entered again to raise.
(test '(outer (cleanup))
      (trace (lambda () (guard (e ((symbol? e) 'outer)) (guard (e ((string? e) 'inner)) (unwind-protect (lambda () (raise 'x)) (lambda () (note 'cleanup))))))))
(test '(done (cleanup)) (trace (lambda () (unwind-protect (lambda () 'done) (lambda () (note 'cleanup))))))
(test '(left (cleanup)) (trace (lambda () (call/ec (lambda (k) (unwind-protect (lambda () (k 'left)) (lambda () (note 'cleanup))))))))
(test "continuation of an unwind-protect that is over"
      (let ((k #f)) (unwind-protect (lambda () (call/cc (lambda (c) (set! k c)))) (lambda () #f))
        (guard (e ((error-object? e) (error-object-message e))) (k #f))))
;; Raised in an after thunk run by an escape: that is over, the guard raises.
(test 'x (guard (e ((symbol? e) e))
  (guard (e ((string? e) e)) (call/ec (lambda (out) (dynamic-wind (lambda () #f) (lambda () (out 1)) (lambda () (raise 'x))))))))

;; A clause's body is evaluated outside what raised, and in tail position.
(test '((left x) (in out left))
      (trace (lambda () (guard (e ((symbol? e) (note 'left) (list 'left e))) (in-wind (lambda () (raise 'x)))))))
(define (guarded-loop n) (guard (e ((symbol? e) (if (= n 0) 'done (guarded-loop (- n 1))))) (raise 'again)))
(test 'done (guarded-loop 1000))
(test '(2 #t (x) 5)
      (list (guard (e ((assq e '((x . 2))) => cdr)) (raise 'x))
            (guard (e ((symbol? e))) (raise 'x))
            (guard (e ((pair? e) e)) (raise '(x)))
            (guard (e ((pair? e) e)) (define five 5) five)))
(test '(1 2) (call-with-values (lambda () (guard (e ((pair? e) e)) (values 1 2))) list))
(test "car: expected pair, got 5"
      (guard (e ((error-object? e) (error-object-message e))) (guard (e ((symbol? e) e)) (car 5))))
(test 'no (guard (e ((string? e) 'yes) (else 'no)) (raise 'x)))

;; A handler returning from a raise that cannot continue: the handlers
;; outside it hear of it, and the handler itself is not called again.
(define calls 0)
(test "exception handler returned from non-continuable raise: uncaught exception: inner"
      (task-join (spawn (lambda ()
        (guard (e (#t (condition/report-string e)))
          (with-exception-handler (lambda (c) (set! calls (+ calls 1)) (sleep 1) 'ignored)
            (lambda () (raise 'inner))))))))
(test 1 calls)

;; What a handler raises goes to the handlers outside it, which also run
;; as frames and can wait.
(test '(outer inner) (task-join (spawn (lambda ()
  (with-exception-handler
   (lambda (c) (sleep 1) (list 'outer c))
   (lambda ()
     (with-exception-handler
      (lambda (c) (raise-continuable 'inner))
      (lambda () (raise-continuable 'first)))))))))

;; A handler that escapes leaves its handler entries visible again.
(test '(escaped again)
      (with-exception-handler
       (lambda (c) (if (eq? c 'second) 'again 'unexpected))
       (lambda ()
         (list (call/cc (lambda (k)
                 (with-exception-handler (lambda (c) (k 'escaped))
                   (lambda () (raise 'first)))))
               (raise-continuable 'second)))))

;; A task waiting in its handler is cancelled: the handler's cleanup runs.
(define cleaned #f)
(define stuck (spawn (lambda ()
  (with-exception-handler
   (lambda (c) (dynamic-wind (lambda () #f) (lambda () (sleep 100000)) (lambda () (set! cleaned #t))))
   (lambda () (raise 'stuck))))))
(sleep 1)
(task-cancel stuck)
(test-error (task-join stuck))
(test #t cleaned)

;; How the VM calls handlers is set once, by the prelude; the masks a
;; handler runs under name a handler procedure.
(test-error (%set-raise-handler! (lambda (handler condition index) 'returned)))
(test-error (%push-mask 0.0))
(test-error (%push-mask 100000))
(test 'still-caught (guard (e (#t 'still-caught)) (raise 'x)))

;; Errors raised in handlers called outside tasks still work as before.
(test 'outside (with-exception-handler (lambda (c) 'outside) (lambda () (raise-continuable 'x))))
(test "boom" (guard (e (#t (error-object-message e)))
  (with-exception-handler (lambda (c) (raise c)) (lambda () (error "boom")))))

;; Violations, mistakes in the program the language raises, are told apart
;; from errors the program raises; both are error objects.
(define (kind-of thunk)
  (guard (e ((violation? e) 'violation) ((error-object? e) 'error) (#t 'other)) (thunk)))
(define (two a b) a)
(test 'violation (kind-of (lambda () (car (list-tail '(1) 1)))))
(test 'violation (kind-of (lambda () (vector-ref (vector 1 2) 5))))
(test 'violation (kind-of (lambda () (two 1))))
(test 'violation (kind-of (lambda () (apply two '(1 2 3)))))
(test 'violation (kind-of (lambda () (string-length 'symbol))))
(test 'violation (kind-of (lambda () ((car (list 5)) 1))))
(test 'violation (kind-of (lambda () (eval 'surely-not-bound-anywhere))))
(test 'violation (kind-of (lambda () (apply + 1))))
(test 'violation (kind-of (lambda () (apply car))))
(test 'violation (kind-of (lambda () (list-ref '(1) 3))))
;; Raised again, a violation stays one.
(test 'violation (kind-of (lambda () (guard (e (#f #f)) (with-exception-handler raise (lambda () (car 1)))))))
(test 'error (kind-of (lambda () (error "reported" 1))))
(test 'error (kind-of (lambda () (open-input-file "/surely/not/here"))))
(test 'other (kind-of (lambda () (raise 'x))))
(test #f (violation? 'x))

(test-end)
