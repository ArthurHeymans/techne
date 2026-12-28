;;; `eval` and `eval-source` compile a form at a time and call it from
;;; Scheme: what they evaluate can wait in a task.

(test-begin "eval")

(define (waits v) (sleep 1) v)

(test 3 (eval '(+ 1 2)))
(test 8 (task-join (spawn (lambda () (eval '(+ 1 (waits 7)))))))
(test 42 (task-join (spawn (lambda () (eval-source "(define w (waits 7)) (* w 6)" "user" "w.scm")))))

;; A form may use what the forms before it defined, macros included.
(test 12 (eval-source "(define x 10) (define-syntax twice (syntax-rules () ((_ e) (begin e e)))) (twice (set! x (+ x 1))) x"
                      "user" "macros.scm"))

;; The module evaluated in is current while it runs, and only then.
(test "root" (eval '(current-module) "root"))
(test "user" (current-module))
(test "user" (begin (eval '(in-module "root")) (current-module)))
(test "root" (eval-source "(in-module \"user\") (in-module \"root\") (current-module)" "user" "m.scm"))
(test "user" (current-module))

;; The current module is the task's own.
(test '("root" "user")
      (let ((t (spawn (lambda () (in-module "root") (waits (current-module))))))
        (list (task-join t) (current-module))))

;; Also when what it evaluates changes it by way of another name.
(define home (current-module))
(define mover (vector in-module))
(define (moved form) (eval form home) (let ((here (current-module))) (in-module home) (equal? here home)))
(test '(#t #t #t) (list (moved '(in-module "root")) (moved '((vector-ref mover 0) "root")) (moved '(let ((go in-module)) (go "root")))))
;; Entered again, what it evaluates is in the module it was in, not in
;; the one current by then.
(test (list home home)
  (let ((k #f) (seen '()))
    (define (look) (call/cc (lambda (c) (set! k c))) (set! seen (cons (current-module) seen)))
    (set! mover look)
    (eval '(mover))
    (if (null? (cdr seen)) (begin (in-module "root") (k #f)))
    (in-module home)
    seen))
;; A library `eval` defines runs in the host's call: a continuation in one
;; of its forms is entered again in that form.
(eval '(define-library (entered again) (export r) (import (scheme base))
         (begin (define r (let ((k #f) (n 0)) (let ((v (+ 100 (call/cc (lambda (c) (set! k c) 0))))) (set! n (+ n 1)) (if (< n 3) (k n) (list v n)))))))
      home)
(import (entered again))
(test '(102 3) r)

;; Errors name the file and position.
(test "car: expected pair, got 1" (guard (e (#t (condition/report-string e))) (eval-source "(car 1)" "user" "e.scm")))
(test "e.scm:1:5: unexpected end of input: expected ) to close the form opened at 1:1"
      (guard (e (#t (condition/report-string e))) (eval-source "(car" "user" "e.scm")))

;; A handler of what the evaluated code raises runs where it was raised,
;; and can wait there.
(test 'handled (task-join (spawn (lambda ()
  (with-exception-handler (lambda (c) (waits 'handled))
    (lambda () (eval-source "(raise-continuable 'x)" "user" "h.scm")))))))

(test-end)
