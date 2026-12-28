;;; `call/cc`: continuations entered again, and the calls R7RS asks to be
;;; tail calls.

(test-begin "continuations")

;; ----- Entering again

;; Variables are shared by every entry: assigned ones, those that live in
;; registers too, and the fields of a record the compiler keeps in them.
(define (count-entries)
  (let ((k #f) (n 0)) (call/cc (lambda (c) (set! k c))) (set! n (+ n 1)) (if (< n 5) (k #f) n)))
(test 5 (count-entries))
(define-record-type counter (make-counter n) counter? (n counter-n set-counter-n!))
(define (count-in-record)
  (let ((k #f) (c (make-counter 0)))
    (call/cc (lambda (c) (set! k c)))
    (set-counter-n! c (+ (counter-n c) 1))
    (if (< (counter-n c) 4) (k #f) (counter-n c))))
(test 4 (count-in-record))
;; What was not assigned is as it was: a loop's variables are new each time.
(test '((0 1 2) (0 10 2))
  (let ((k #f) (seen '()))
    (let ((l (let loop ((i 0) (acc '()))
               (if (= i 3) (reverse acc)
                   (loop (+ i 1) (cons (call/cc (lambda (c) (if (= i 1) (set! k c)) i)) acc))))))
      (set! seen (cons l seen))
      (if (null? (cdr seen)) (k 10) (reverse seen)))))
;; `map` entered again leaves the lists it returned before alone.
(test '((1 2 3) (1 20 3) (1 30 3))
  (let ((k #f) (all '()))
    (let ((r (map (lambda (x) (call/cc (lambda (c) (if (= x 2) (set! k c)) x))) '(1 2 3))))
      (set! all (cons r all))
      (case (length all) ((1) (k 20)) ((2) (k 30)) (else (reverse all))))))
(test '(1 2 3) (call-with-values (lambda () (call/cc (lambda (k) (k 1 2 3)))) list))

;; Two coroutines, each going on where the other left it.
(define (tree-walk tree)
  (define return #f)
  (define (walk t) (cond ((pair? t) (walk (car t)) (walk (cdr t))) ((null? t) #f) (else (call/cc (lambda (next) (set! resume next) (return t))))))
  (define resume (lambda (_) (walk tree) (return 'end)))
  (lambda () (call/cc (lambda (k) (set! return k) (resume #f)))))
(define (same-fringe? a b)
  (let ((a (tree-walk a)) (b (tree-walk b)))
    (let loop () (let ((x (a)) (y (b))) (cond ((not (eqv? x y)) #f) ((eq? x 'end) #t) (else (loop)))))))
(test '(#t #f) (list (same-fringe? '(1 (2 3) 4) '((1 2) (3 (4)))) (same-fringe? '(1 (2 3) 4) '(1 2 4 3))))

;; Taken at every level of a deep recursion, and the innermost entered.
(define (deep n ks) (if (= n 0) (list 0 ks) (let ((r (call/cc (lambda (k) (deep (- n 1) (cons k ks)))))) (if (pair? r) (list (+ 1 (car r)) (cadr r)) (+ r 1)))))
(test 3000 (car (deep 3000 '())))
(test 107
  (let* ((again #f) (r (deep 100 '())))
    (if again r (begin (set! again (car r)) ((list-ref (cadr r) 0) 7)))))

;; ----- dynamic-wind

(define path '())
(define (note x) (set! path (cons x path)))
(define (trail thunk) (set! path '()) (thunk) (reverse path))
(define (wind name thunk) (dynamic-wind (lambda () (note (list 'in name))) thunk (lambda () (note (list 'out name)))))
(test '((in a) (in b) 1 (out b) (out a) (in a) (in b) 2 (out b) (out a))
  (trail (lambda ()
    (let ((k #f) (n 0))
      (wind 'a (lambda () (wind 'b (lambda () (call/cc (lambda (c) (set! k c))) (set! n (+ n 1)) (note n)))))
      (if (< n 2) (k #f))))))
;; Only what the two extents do not share is left and entered.
(test '((in a) (in b) (out b) (in c) (out c) (in b) again (out b) (in c) (out c) (out a))
  (trail (lambda ()
    (let ((k #f) (n 0))
      (wind 'a (lambda ()
        (wind 'b (lambda () (call/cc (lambda (c) (set! k c))) (if (= n 1) (note 'again))))
        (wind 'c (lambda () (set! n (+ n 1)) (if (= n 1) (k #f))))))))))
;; Parameters and handlers are those of the extent entered.
(define level (make-parameter 0))
(test '((1 caught) (1 caught) 0)
  (let ((k #f) (seen '()))
    (let ((v (parameterize ((level 1))
               (guard (e (#t (list (level) 'caught))) (call/cc (lambda (c) (set! k c))) (raise 'x)))))
      (set! seen (cons v seen))
      (if (null? (cdr seen)) (k #f) (append seen (list (level)))))))
;; Handlers that look alike are told apart: `b` enters what `a` left.
(define (alike)
  (define save #f)
  (define (body first) (if first (begin (call/cc (lambda (k) (set! save k))) (raise 1)) (save 2)))
  (define (a) (guard (e (else 'a)) (body #t)))
  (define (b) (guard (e (else 'b)) (body #f)))
  (let ((seen '())) (let loop ((f a)) (set! seen (cons (f) seen)) (if (null? (cdr seen)) (loop b) seen))))
(test '(a a) (alike))
;; A before thunk that waits, escapes or raises while entering.
(define (enter-with before)
  (call/ec (lambda (out)
    (let ((k #f) (n 0))
      (dynamic-wind (lambda () (set! n (+ n 1)) (if (= n 2) (before out)))
                    (lambda () (call/cc (lambda (c) (set! k c))) (note n))
                    (lambda () (note 'left)))
      (if (= n 1) (k #f) 'entered)))))
(test 'entered (task-join (spawn (lambda () (enter-with (lambda (out) (sleep 1)))))))
(test 'escaped (enter-with (lambda (out) (out 'escaped))))
(test 'raised (guard (e ((symbol? e) e)) (enter-with (lambda (out) (raise 'raised)))))
(test '(1 left) (trail (lambda () (enter-with (lambda (out) (out #f))))))
;; Leaving early from inside an after thunk; entering one again is refused.
(test 'fine (let ((v #f)) (dynamic-wind (lambda () #f) (lambda () #f) (lambda () (set! v (call/cc (lambda (k) (k 'fine)))))) v))
(test "continuation of a cleanup that is over"
  (let ((k #f))
    (call/ec (lambda (out) (dynamic-wind (lambda () #f) (lambda () (out 1)) (lambda () (call/cc (lambda (c) (set! k c)))))))
    (guard (e ((error-object? e) (error-object-message e))) (k #f))))

;; What a continuation holds is the stack: not for a program to look at.
(test '(#t () "#<continuation>")
  (call/cc (lambda (k) (list (procedure? k) (record-fields k) (call-with-output-string (lambda (p) (write k p)))))))
;; Only the VM says that a before thunk returned: a wind is not entered
;; without it, nor another task's.
(define skipped #f)
(define (skip-before k) (guard (e ((error-object? e) (error-object-message e))) (%wind-entered) 'entered))
(test '("%wind-entered: no wind is being entered" (in out))
  (let ((said #f))
    (let ((path (trail (lambda () (wind 'x (lambda () (call/cc (lambda (k) (set! skipped k))))) (set! said (skip-before skipped))))))
      (list said (map car path)))))
(test "%wind-entered: no wind is being entered"
  (let ((k #f) (n 0) (said #f))
    (dynamic-wind (lambda () (set! n (+ n 1)) (if (= n 2) (set! said (skip-before k)))) (lambda () (call/cc (lambda (c) (set! k c)))) (lambda () #f))
    (if (= n 1) (k #f) said)))
;; A continuation taken in a before thunk that enters a wind.
(test '(3 3)
  (let ((body #f) (before #f) (n 0) (m 0))
    (dynamic-wind (lambda () (set! n (+ n 1)) (if (= n 2) (call/cc (lambda (c) (set! before c))))) (lambda () (call/cc (lambda (c) (set! body c))) (set! m (+ m 1))) (lambda () #f))
    (cond ((= m 1) (body #f)) ((= m 2) (set! n (+ n 1)) (before #f)) (else (list n m)))))

;; ----- unwind-protect

(define (protected-count enter)
  (let ((n 0) (k #f))
    (define (keep) (call/cc (lambda (c) (set! k c))))
    (unwind-protect (lambda () (if (eq? enter 'body) (keep))) (lambda () (if (eq? enter 'cleanup) (keep)) (set! n (+ n 1))))
    (list (guard (e ((error-object? e) (error-object-message e))) (k #f)) n)))
(test '("continuation of an unwind-protect that is over" 1) (protected-count 'body))
(test '("continuation of a cleanup that is over" 1) (protected-count 'cleanup))
;; (From source: `eval` takes no keywords in data.)
(define order '())
(define (step x) (set! order (cons x order)))
(eval-source "(unwind-protect (lambda () (step 'body)) (lambda () (step 'out)) #:enter (lambda () (step 'in)))" (current-module) "enter.scm")
(test '(in body out) (reverse order))
;; `eval` in another module, left and entered again, is in that module.
(define-library (own hook) (export hook) (import (scheme base)) (begin (define hook (vector #f))))
(import (own hook))
(define elsewhere (environment '(scheme base) '(own hook)))
(define again-there #f)
(define (where-am-i) (call/cc (lambda (c) (set! again-there c))) (current-module))
(vector-set! hook 0 where-am-i)
(define home (current-module))
(test '(3 #t #t)
  (let* ((n 0) (there (eval '((vector-ref hook 0)) elsewhere)))
    (set! n (+ n 1))
    (if (< n 3) (again-there there) (list n (not (equal? there home)) (equal? (current-module) home)))))

;; ----- Tasks

;; A task that waits does not keep what the frames it returned from held,
;; nor what others copied with a frame still there did.
(define weak (make-weak-hash-table))
(define parked (make-channel))
(define (capture-holding) (let ((held (list 'held))) (hash-table-set! weak held #t) (call/cc (lambda (k) (car held))) (channel-send captured (hash-table-count weak)) (car held)))
(define (capture-and-wait) (capture-holding) (channel-recv parked) 'waited)
(define captured (make-channel 1))
(define (kept-by-waiting body)
  (let ((t (spawn body)))
    (channel-recv captured)
    (sleep 1)
    (collect-garbage 'full)
    (let ((n (hash-table-count weak))) (channel-send parked 'go) (list n (task-join t)))))
(test '(0 go) (kept-by-waiting (lambda () (capture-holding) (channel-recv parked))))
(test '(0 (waited)) (kept-by-waiting (lambda () (list (capture-and-wait)))))
;; Its frames are copied anew by a capture after that collection.
(define (sum-again n) (if (= n 0) (begin (collect-garbage 'full) (call/cc (lambda (k) (set! again-there k) 0))) (+ n (sum-again (- n 1)))))
(test '(55 65 75) (let ((seen '())) (let ((v (begin (sum-again 20) (sum-again 10)))) (set! seen (cons v seen)) (if (< (length seen) 3) (again-there (* 10 (length seen))) (reverse seen)))))


;; A continuation goes on as the task it was taken in, only.
(define taken #f)
(define (message thunk) (guard (e ((error-object? e) (error-object-message e))) (thunk)))
(test 10 (task-join (spawn (lambda () (let ((v (call/cc (lambda (k) (set! taken k) (sleep 1) 1)))) (sleep 1) (* v 10))))))
(test "continuation of another task" (message (lambda () (taken 2))))
(test "continuation of another task" (message (lambda () (task-join (spawn (lambda () (taken 2)))))))
(test "continuation of another task" (message (lambda () (task-join (spawn taken)))))
(test 4 (task-join (spawn (lambda () (let ((k #f) (n 0)) (call/cc (lambda (c) (set! k c))) (sleep 1) (set! n (+ n 1)) (if (< n 4) (k #f) n))))))

;; A message received stays received: entering again does not undo effects.
(define ch (make-channel 3))
(for-each (lambda (x) (channel-send ch x)) '(a b c))
(test '(a b c)
  (let ((k #f) (got '()))
    (call/cc (lambda (c) (set! k c)))
    (set! got (cons (channel-recv ch) got))
    (if (< (length got) 3) (k #f) (reverse got))))

;; ----- call/ec only escapes

(test 5 (call/ec (lambda (k) (+ 1 (k 5)))))
(test "continuation invoked outside its dynamic extent"
  (guard (e (#t (error-object-message e))) ((call/ec (lambda (k) k)) 1)))
;; An escape point entered again is live again.
(test '(out out)
  (let ((k #f) (seen '()))
    (let ((v (call/ec (lambda (out) (call/cc (lambda (c) (set! k c))) (out 'out)))))
      (set! seen (cons v seen))
      (if (null? (cdr seen)) (k #f) seen))))

(test '(#t #t #t) (call/cc (lambda (k) (list (procedure? k) (procedure? call/cc) (eq? call/cc call-with-current-continuation)))))
(test 3 (apply call/cc (list (lambda (k) (k 3)))))

(test-end)
