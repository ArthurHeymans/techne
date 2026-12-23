(import (techne test) (techne verify))
(require "../web/viewport.scm")

(define-test "production clamp: exact domain and compiled calls"
  (let ((xs '(-9007199254740993 -1 0 1 140737488355327 140737488355328 9007199254740993)))
    (for-each (lambda (lo)
                (for-each (lambda (hi)
                            (when (<= lo hi)
                              (for-each (lambda (x)
                                          (assert-equal (max lo (min hi x)) (clamp x lo hi))) xs))) xs)) xs))
  (assert-equal 2 (viewport-size 1 2))
  (assert-raises "exact integers" (clamp 9007199254740993 0 1e300))
  (assert-raises "precondition" (clamp 3 4 2))
  (assert-raises (clamp 1 2)))

(define-verified-integer (gap a b)
  "Return the distance from A to B."
  #:requires (<= a b) #:ensures (r) (and (>= r 0) (= (+ a r) b))
  (- b a))

(define-verified-integer (distance a b)
  "Return the absolute difference between A and B."
  #:requires #t #:ensures (r) (>= r 0)
  (if (< a b) (gap a b) (gap b a)))

(define-test "callee snapshot and metadata survive replacement without relabeling it"
  (let ((old gap))
    (dynamic-wind
      (lambda () (set! gap (lambda (x y) -1)))
      (lambda ()
        (assert-false (integer-contract gap))
        (assert-equal 'gap (contract-name (integer-contract old)))
        (assert-equal 7 (distance -2 5))
        (assert-equal 7 (distance 5 -2)))
      (lambda () (set! gap old)))))

(define-syntax rejected
  (syntax-rules ()
    ((_ x body) (define-verified-integer (f x) "Step." #:requires #t #:ensures (y) (> y x) body))))

(define-test "reject shadowing, mutable captures and effects"
  (for-each (lambda (e) (assert-raises "%closed-code" (eval e)))
            (quote ((let ((+ -)) (rejected x (+ x 1)) #f)
                    (let ((a 1)) (rejected x (+ x a)) #f)
                    (rejected x (set! x 0))))))

(define (ordinary x) (+ x 1))

(define-test "reject ill-sorted terms, invalid binders and calls without usable contracts"
  (define-syntax refuse
    (syntax-rules ()
      ((_ message head doc pre result post body)
       (assert-raises message
         (let () (define-verified-integer head doc #:requires pre #:ensures result post body) #f)))))
  ;; Reflecting control-flow data for other checkers must not enlarge the
  ;; integer fragment, including when a sequence ends with an integer.
  (refuse "Unsupported contract expression" (f x) "Doc." #t (r) #t (begin (display x) x))
  (refuse "Unsupported contract expression" (f x) "Doc." #t (r) #t 'target)
  (refuse "operand type" (f x) "Doc." #t (r) #t (if x 1 0))
  (refuse "operand type" (f x) "Doc." (and x #t) (r) #t x)
  (refuse "operand type" (f x) "Doc." #t (r) (or #f r) x)
  (refuse "multiplication by constants" (f x) "Doc." #t (r) #t (* x x))
  (refuse "operator arity" (f x) "Doc." #t (r) #t (min))
  (refuse "call arity" (f x) "Doc." #t (r) #t (gap x))
  (refuse "Duplicate" (f x x) "Doc." #t (r) #t x)
  (refuse "Duplicate" (f x) "Doc." #t (x) #t x)
  (refuse "literal docstring" (f x) (string-append "Doc" ".") #t (r) #t x)
  (refuse "contracted body call" (f x) "Doc." #t (r) #t (ordinary x))
  (refuse "contracted body call" (f x) "Doc." (< 0 (gap x x)) (r) #t x)
  (refuse "contracted body call" (f x) "Doc." #t (r) (= r (gap x x)) x))

(define-verified-integer (bad x) "Return X." #:requires #t #:ensures (r) (> r x) x)
(define-verified-integer (caller x) "Use BAD." #:requires #t #:ensures (r) #t (bad x))

(define-test "a broken postcondition is the callee's, not the caller's"
  (let ((e (assert-raises "postcondition" (caller 3))))
    (assert-true (integer-contract-violation? bad e))
    (assert-false (integer-contract-violation? caller e))))

(define-verified-cell (cell-caller b) "Call BAD with the value of B."
  #:modifies (old new) #:requires #t #:ensures (r) (= old new) #:raises #f
  (bad (unbox b)))

(define-test "a cell wrapper preserves the original callee violation"
  (let ((e (assert-raises "postcondition" (cell-caller (box 3)))))
    (assert-true (integer-contract-violation? bad e))
    (assert-false (integer-contract-violation? cell-caller e))))

(require "../techne/verify/expr.scm")
(define-test "the shared encoder cannot coerce a truthy payload to a boolean"
  (assert-raises "unmodeled operation"
    (encode-expression (%closed-code (lambda (proc tree . callees) tree) (x) (or x #f)) (lambda (_) ".unit")
                       (lambda (x _) (error "unmodeled operation" x)))))
