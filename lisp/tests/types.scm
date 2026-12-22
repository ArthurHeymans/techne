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
  (assert-raises "lexical variable" (attempt '(let ((emit c)) (emit p "x"))))
  (assert-raises "missing signature bad vector" (attempt '(vector p)))
  (assert-raises "unsupported checked form lambda" (attempt '(lambda () (greet p c))))
  (assert-raises "unsupported checked form set!" (attempt '(begin (set! p q) (greet p c))))
  (assert-raises "expected a bound module variable" (attempt '(stash p))))

(define-test "a self-call cannot inherit an old signature on reload"
  (load-form '(define-checked ports (retry p c) (Empty Boolean -> String) (greet p c)))
  (assert-raises "lexical variable"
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
