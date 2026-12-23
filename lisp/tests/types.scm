(import (techne test) (techne types))

;; The same port has two nominal states. The host operations are trusted;
;; a checked caller must transfer its binding to the next operation.
(define-library (test writer)
  (import (techne) (techne types))
  (export ports put finish)
  (begin
    (define (put port text) (write-string text port) port)
    (define (finish port)
      (let ((text (get-output-string port))) (close-output-port port) text))
    (define-types ports () #:affine (Empty Written)
      (open-output-string (-> Empty))
      (put (Empty String -> Written))
      (finish (Written -> String))
      (string=? (String String -> Boolean))
      (string-append (String String -> String)))))
(import (rename (test writer) (put emit)))

(define-checked ports (greet p formal) (Empty Boolean -> String)
  (let ((ready (if formal (emit p "hello") (emit p "hi"))))
    (finish ready)))
(define-checked ports (twice text) (String -> String) (string-append text text))
(define-checked ports (example formal) (Boolean -> String)
  (twice (greet (open-output-string) formal)))

(define (load-form form) (eval form (current-module)))
(define (attempt body)
  (load-form `(define-checked ports (bad p q c) (Empty Empty Boolean -> String) ,body)))

(define-test "checked calls compose, including renamed imports and independent branches"
  (assert-equal "hellohello" (example #t))
  (assert-equal "hihi" (example #f))
  (load-form '(define-checked ports (shadow p) (Empty -> String)
                (let ((p (emit p "inner"))) (finish p))))
  (assert-equal "inner" (load-form '(shadow (open-output-string)))))

(define-test "a rejected body cannot install a new definition or replace an old one"
  (assert-raises "finish expected Written got Empty" (attempt '(finish p)))
  (assert-raises "unbound" (load-form 'bad))
  (assert-raises "return expected String got Empty"
    (load-form '(define-checked ports (greet p formal) (Empty Boolean -> String) p)))
  (assert-equal "hello" (greet (open-output-string) #t)))

(define-test "move through let, call or either branch invalidates the old binding"
  (for-each
    (lambda (body) (assert-raises "already moved bad p Empty" (attempt body)))
    '((let ((alias p)) (greet p c))
      (let ((a p) (b p)) (greet a c))
      (string-append (greet p c) (greet p c))
      (begin (if c (greet p c) "") (greet p c))
      (let ((chosen (if c q p))) (string-append (greet chosen c) (greet p c)))))
  (assert-raises "branches expected Written got Empty" (attempt '(if c (emit p "ok") q))))

;; Same spelling, different binding from (test writer)'s put.
(define (put p text) p)
(define-syntax stash (syntax-rules () ((_ p) (vector p))))
(define-test "reject shadowed calls, untyped escapes and hidden uses"
  (assert-raises "missing signature bad put" (attempt '(finish (put p "oops"))))
  (assert-raises "cannot call a local" (attempt '(let ((emit c)) (emit p "x"))))
  (assert-raises "missing signature bad vector" (attempt '(vector p)))
  (assert-raises "cannot use lambda here" (attempt '(lambda () (greet p c))))
  (assert-raises "cannot use set! here" (attempt '(begin (set! p q) (greet p c))))
  (assert-raises "missing signature bad vector" (attempt '(stash p))))

(define-test "forms that the compiler reduces to if and let are checked too"
  (load-form '(define-checked ports (pick p a b) (Empty Boolean Boolean -> String)
                (let* ((q p) (text (cond ((and a b) "both") ((or a b) "one") (else "none"))))
                  (finish (emit q text)))))
  (assert-equal '("both" "one" "none")
    (map (lambda (ab) (load-form `(pick (open-output-string) ,@ab))) '((#t #t) (#f #t) (#f #f))))
  (assert-raises "and expected Boolean got String" (attempt '(if (and c "x") "a" "b")))
  (assert-raises "already moved bad p Empty"
    (attempt '(if (or c (string=? "hi" (greet p c))) (greet p c) ""))))

;; Two modules bind the same name to the same procedure.
(define-library (test left) (import (techne)) (export op) (begin (define op list)))
(define-library (test right) (import (techne)) (export op) (begin (define op list)))
(import (prefix (test left) left-) (prefix (test right) right-))
(define-types pairs (Pair Triple)
  (left-op (Integer Integer -> Pair))
  (right-op (Integer Integer -> Triple)))
(define-test "a signature belongs to a binding, not to its name or value"
  (load-form '(define-checked pairs (make a b) (Integer Integer -> Pair) (left-op a b)))
  (assert-equal '(1 2) (load-form '(make 1 2)))
  (assert-raises "return expected Pair got Triple"
    (load-form '(define-checked pairs (swap a b) (Integer Integer -> Pair) (right-op b a)))))

(define-test "a constant test does not hide its branches"
  (for-each (lambda (body) (assert-raises (attempt body)))
    '((if 0 "a" "b") (if #t (greet p c) 42) (if #t (greet p c) (finish p)) (if #t (greet p c) (set! p q)) (if #t (greet p c))))
  (load-form '(define-checked ports (always p) (Empty -> String) (if #t (greet p #t) "never")))
  (assert-equal "hello" (load-form '(always (open-output-string)))))

;; Calls are live, so a callee may be defined later.
(define-library (test forward)
  (import (techne) (techne types))
  (export use)
  (begin
    (define-types later () (helper (String -> String)))
    (define-checked later (use s) (String -> String) (helper s))
    (define (helper s) s)))
(import (prefix (test forward) forward-))
(define-test "a callee may be defined after its caller, but not left undeclared"
  (assert-equal "yes" (forward-use "yes"))
  (assert-raises "missing signature bad no-such-procedure" (attempt '(no-such-procedure p)))
  (assert-raises "missing signature bad no-such-arrow" (attempt '(cond (c => no-such-arrow) (else "ok")))))

;; What is checked must be what runs, whatever a macro makes of the name.
(define-syntax tag (syntax-rules (tagged) ((_ tagged) "a") ((_ x) 1)))
(define-syntax again (syntax-rules () ((_ x) (repeated x))))
(define-library (test macros)
  (import (techne) (techne types))
  (export pass define-made made-tag)
  (begin
    (define made 0)
    (define-syntax pass (syntax-rules () ((_ t) (t tagged))))
    (define-syntax made-tag (syntax-rules (made) ((_ made) "a") ((_ x) 1)))
    (define-syntax define-made
      (syntax-rules () ((_ scope type) (define-checked scope (made) (-> type) (made-tag made)))))))
(import (test macros))
(define (declared-as type definition call)
  "Return what CALL gives if DEFINITION is accepted with TYPE, else #f."
  (guard (e ((string-contains (error-object-message e) "type mismatch") #f)) (load-form (definition type)) (load-form call)))
(define-test "the result of a checked procedure has the declared type"
  (for-each
    (lambda (definition call)
      (let ((text (declared-as 'String definition call)) (number (declared-as 'Integer definition call)))
        (assert-true (or text number))
        (assert-true (or (not text) (string? text)))
        (assert-true (or (not number) (integer? number)))))
    (list (lambda (type) `(define-checked ports (tagged) (-> ,type) (tag tagged)))
          (lambda (type) `(define-checked ports (tagged) (-> ,type) (pass tag)))
          (lambda (type) `(define-made ports ,type)))
    '((tagged) (tagged) (made))))

(define-library (test original)
  (import (techne) (techne types))
  (export original scope redefine)
  (begin
    (define-types scope ())
    (define-checked scope (original x) (Integer -> Integer) x)
    (define (redefine form) (eval form "(test original)"))))
(define-library (test indirect)
  (import (techne) (test original))
  (export indirectly)
  (begin (define-syntax indirectly (syntax-rules () ((_ x) (original x))))))
(import (test original) (test indirect))
(define-test "a self-call through a macro cannot use the signature being replaced"
  (load-form '(define-checked ports (repeated x) (Integer -> Integer) x))
  (assert-raises "cannot call itself"
    (load-form '(define-checked ports (repeated x) (Integer -> String) (begin (again x) "changed"))))
  (assert-equal 1 (load-form '(repeated 1)))
  (redefine '(import (test indirect)))
  (assert-raises "cannot call itself"
    (redefine '(define-checked scope (original x) (Integer -> String) (begin (indirectly x) "changed"))))
  (assert-equal 1 (original 1)))

(define-test "a checked procedure is described as written"
  (load-form '(define-checked ports (described text) (String -> String) "Return TEXT." text))
  (assert-equal "Return TEXT." (documentation (load-form 'described)))
  (assert-raises "described: expected 1 argument" (load-form '(described))))

(define-checked ports (labelled) (-> Integer) #1=#2=42)
(define-test "a label on an atom changes nothing" (assert-equal 42 (labelled)))

(define-test "checking takes time in proportion to the code" #:timeout 20
  (load-form `(define-checked ports (long p c) (Empty Boolean -> String)
                (greet p c) ,@(map (lambda (_) '(if c "a" "b")) (iota 200)) "end"))
  (assert-equal "end" (load-form '(long (open-output-string) #t))))

(define-test "a self-call cannot inherit an old signature on reload"
  (load-form '(define-checked ports (retry p c) (Empty Boolean -> String) (greet p c)))
  (assert-raises "cannot call itself"
    (load-form '(define-checked ports (retry p c) (Written Boolean -> String)
                  (if c (retry (open-output-string) #f) (finish p))))))

(define-test "a rejected definition leaves an imported name callable"
  (let ((before (%binding-identity emit)))
    (assert-raises "existing binding emit" (load-form '(define-checked ports (emit x) (String -> Integer) x)))
    (assert-raises "existing binding emit" (load-form '(define-types emit ())))
    ;; Look up the import afresh, not via a call compiled before the failure.
    (assert-equal before (load-form '(%binding-identity emit)))
    (assert-equal "ok" (load-form '(finish (emit (open-output-string) "ok"))))))

(define-test "checked definitions cannot replace a local macro"
  (assert-raises (load-form '(define-checked ports (stash x) (String -> Integer) x)))
  (assert-equal '#(42) (load-form '(stash 42))))

(define-test "type scopes cannot replace special forms"
  (assert-raises "existing binding match" (load-form '(define-types match ())))
  (assert-equal 42 (load-form '(match 42 (x x)))))

(define-syntax with-fresh-port
  (syntax-rules ()
    ((_ name arg expression)
     (define-checked ports (name arg) (Empty -> String)
       (greet arg #t)
       (let ((p (open-output-string))) expression)))))

(define-test "a macro's private p cannot hide a second move of the caller's p"
  (assert-raises "already moved" (load-form '(with-fresh-port double p (greet p #f)))))

(define (identity-text s) s)
(define-types texts () (identity-text (String -> String)))
(define-checked texts (echo-text s) (String -> String) (identity-text s))
(define-test "signatures are trusted, not enforced at runtime"
  (let ((original identity-text))
    (dynamic-wind
      (lambda () (set! identity-text (lambda (s) 42)))
      (lambda () (assert-equal 42 (echo-text "hi")))
      (lambda () (set! identity-text original)))))
