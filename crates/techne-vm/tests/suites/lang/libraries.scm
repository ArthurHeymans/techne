;;; R7RS libraries: define-library, import sets, include and cond-expand.

(test-begin "libraries")

(import (scheme base) (lib pair-tools))
(test '(2 . 1) (swap '(1 . 2)))
(test 42 answer)
(test '(a a) (twice 'a))

(import (prefix (only (lib pair-tools) swap) p:))
(test '(b . a) (p:swap '(a . b)))

(define-library (inline counter)
  (export next!)
  (import (scheme base))
  (begin
    (define n 0)
    (define (next!) (set! n (+ n 1)) n)))
(import (rename (inline counter) (next! tick)))
(test 1 (tick))
(test 2 (tick))

;; A library sees only what it imports, may re-export it, and knows all of
;; its own definitions before any of them compiles.
(define-library (isolated)
  (export probe first-of (rename car head))
  (import (only (scheme base) define lambda list car guard))
  (begin
    (define (probe) (guard (e (#t 'unbound)) (cadr (list 1 2))))
    (define (first-of l) (map l))
    (define (map l) (car l))))
(import (prefix (isolated) i:))
(test 'unbound (i:probe))
(test 1 (i:first-of '(1 2)))
(test 'x (i:head '(x)))

;; Environments are separate, and see only their imports.
(define env1 (environment '(scheme base)))
(eval '(define shared 1) env1)
(test #f (guard (e (#t #f)) (eval 'shared (environment '(scheme base)))))
(test 1 (eval 'shared env1))
(test 1024 (eval '(expt 2 10) (environment '(scheme base))))
(test #f (guard (e (#t #f)) (eval '(sin 0) (environment '(scheme base)))))

(test 'yes (cond-expand ((and r7rs (library (lib pair-tools))) 'yes) (else 'no)))
(test 'yes (cond-expand ((library (scheme complex)) 'yes) (else 'no)))
(test 'no (cond-expand ((library (no such)) 'yes) (else 'no)))
(test-error (eval '(import (no such))))

;; Libraries from .sld files next to the importing file (fixtures/), whose
;; bodies include other files.
(import (fixtures geom point))
(test 25 (squared-norm (make-point 3 4)))
(test 2 (let ((n 0)) (twice (set! n (+ n 1))) n))

(import (prefix (only (fixtures util math) sq) m:))
(test 49 (m:sq 7))
(test #f (guard (e (#t #f)) (cube 2)))

(import (rename (fixtures util math) (cube third-power)))
(test 8 (third-power 2))

;; Syntax takes the names an import set or an export gives it, auxiliary
;; syntax too, at top level, in bodies and in macros.
(define prefixed (environment '(prefix (scheme base) b:) '(prefix (scheme lazy) b:) '(prefix (scheme case-lambda) b:)))
(define (p form) (eval form prefixed))
(test 1 (p '(b:if #t 1 2)))
(test 3 (p '(b:let ((x 1) (y 2)) (b:+ x y))))
(test '(3 2 1) (p '(b:let loop ((i 1) (acc (b:quote ()))) (b:if (b:> i 3) acc (loop (b:+ i 1) (b:cons i acc))))))
(test '(yes no 4) (p '(b:list (b:cond (#f 0) (b:else 'yes)) (b:case 3 ((1) 1) (b:else 'no)) (b:cond (3 b:=> (b:lambda (x) (b:+ x 1)))))))
(test '(1 3 (5 6)) (p '(b:quasiquote (1 (b:unquote (b:+ 1 2)) ((b:unquote-splicing (b:list 5 6)))))))
(test '(a caught) (p '(b:list (b:guard (e ((b:symbol? e) e)) (b:raise 'a)) (b:guard (e (b:else 'caught)) (b:raise 1)))))
(test 2 (p '(b:let ((q (b:make-parameter 1))) (b:parameterize ((q 2)) (q)))))
(test '(5 many) (p '(b:let ((f (b:case-lambda ((a) a) ((a . r) 'many)))) (b:list (f 5) (f 1 2)))))
(test 7 (p '(b:let () (b:define (f x) (b:define y 3) (b:+ x y)) (f 4))))
(test '(2 1) (p '(b:let-syntax ((swap (b:syntax-rules () ((b:_ a b) (b:list b a))))) (swap 1 2))))
(test (quote ((1 2) 3 4)) (p (quote (b:let-syntax ((m (b:syntax-rules () ((b:_ (a c) b:...) (b:quote ((a b:...) c b:...)))))) (m (1 3) (2 4))))))
(p '(b:define-record-type thing (make-thing a) thing? (a thing-a)))
(test 9 (p '(thing-a (make-thing 9))))
(p '(b:define-syntax twice (b:syntax-rules () ((b:_ e) (b:begin e e)))))
(test 2 (p '(b:let ((n 0)) (twice (b:set! n (b:+ n 1))) n)))

(define-library (renames syntax)
  (export (rename if when-true) (rename my-define def) else)
  (import (rename (scheme base) (define base-define) (lambda fn)))
  (begin
    (base-define helper (fn (x) (list x (later))))
    (base-define (later) 'later)
    (define-syntax my-define (syntax-rules () ((_ n v) (base-define n (helper v)))))))
(import (renames syntax))
(test 'a (when-true #t 'a 'b))
(def defined 1)
(test '(1 later) defined)
;; Auxiliary syntax matches whatever name it was imported by.
(define-library (renames literal)
  (export pick)
  (import (scheme base))
  (begin (define-syntax pick (syntax-rules (else) ((_ else x) (list 'else x)) ((_ y x) (list 'other x))))))
(test '((else 1) (other 1))
      (let ((env (environment '(rename (only (scheme base) else list) (else otherwise)) '(renames literal))))
        (list (eval '(pick otherwise 1) env) (eval '(pick 2 1) env))))

;; Also in the rules of a macro that a macro writes.
(p '(b:define-syntax make-seven (b:syntax-rules () ((b:_ name) (b:define-syntax name (b:syntax-rules () ((b:_ b:_ b:_) 7)))))))
(p '(make-seven seven))
(test 7 (p '(seven 1 2)))
;; And where it is used, those names mean nothing.
(define-library (own dots)
  (export def-list)
  (import (rename (scheme base) (... ooo) (_ any)))
  (begin (define-syntax def-list (syntax-rules () ((any name) (define-syntax name (ooo (syntax-rules () ((any x ooo) (list x ooo))))))))))
(test '(1 2 3) (eval '(let () (def-list mk) (mk 1 2 3)) (environment '(scheme base) '(own dots))))
;; The transformers of a `let-syntax` do not see its keywords.
(test 42 (let-syntax ((syntax-rules (syntax-rules () ((_ x) x))) (identity (syntax-rules () ((_ x) x)))) (identity 42)))
;; Data keeps the names it is written with.
(test '(b:else b:=> b:_) (p '(b:let-syntax ((m (b:syntax-rules () ((b:_) (b:quote (b:else b:=> b:_)))))) (m))))
(test 3 (p '(b:cond-expand ((b:and r7rs (b:not r7rs)) 1) (b:else 3))))
(define-library (own found)
  (export found)
  (import (rename (scheme base) (else otherwise)))
  (begin (define-syntax found (syntax-rules () ((_) (cond-expand (otherwise 'found)))))))
(import (own found))
(test 'found (found))
;; In a body, `cond-expand` and `include` may make definitions.
(test 7 (let () (cond-expand (r7rs (define x 7))) x))
(test 9 (let () (define y 2) (cond-expand (else (define-syntax inc (syntax-rules () ((_ v) (+ v 1)))) (define x (inc 6)))) (+ x y)))
;; A name defined is that definition, whatever syntax it is the name of.
(define-library (own else)
  (export answer list-of matches)
  (import (except (scheme base) else unquote))
  (begin
    (define else #f)
    (define unquote -)
    (define answer (cond (else 1) (#t 2)))
    (define list-of `(,1))
    (define-syntax matches (syntax-rules (else) ((_ else) 'mine) ((_ x) 'other)))))
(import (own else))
(test '(2 (,1) other) (list answer list-of (matches else)))
(define-library (own auxiliaries)
  (export chosen third)
  (import (except (scheme base) else ... _))
  (begin
    (define else #f)
    (define ... 1)
    (define _ 2)
    (define chosen (cond-expand (else 'else) (r7rs 'r7rs)))
    (define-syntax third (syntax-rules () ((m _ ...) (list _ ... _))))))
(import (own auxiliaries))
(test '(r7rs (5 6 5)) (list chosen (third 5 6)))
(define-library (own define)
  (export size)
  (import (rename (scheme base) (define def)))
  (begin (def (define x) (length x)) (def size 0) (define (list 1 2)) (set! size (define (list 1 2)))))
(import (own define))
(test 2 size)
(test 1 (let-syntax ((k (syntax-rules ()))) (let-syntax ((m (syntax-rules (k) ((_ k) 1) ((_ x) 2)))) (m k))))

;; What a macro refuses, it says when it is expanded.
(define-syntax only-pairs
  (syntax-rules () ((_ (a . b)) 'pair) ((_ x) (syntax-error "only-pairs: not a pair:" x))))
(test 'pair (only-pairs (1 . 2)))
(test "only-pairs: not a pair: 5"
      (guard (e (#t (error-object-message e))) (eval '(lambda () (only-pairs 5)) (interaction-environment))))

(import (except (fixtures util math) cube))
(test 9 (sq 3))

(test-end)
