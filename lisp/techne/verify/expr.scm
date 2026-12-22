;;; Serialize compiler-resolved expressions as data. Domains supply only
;;; literal encodings and checked primitive/callee identities. Never print a
;;; Scheme identifier, diagnostic string or procedure as Lean source.
(import (techne) (techne path) (srfi 1))
(provide core-source encode-expression node nat lean-list)

(define (core-source)
  "Return the shared Lean evaluator used by all verification domains."
  (file->string (path-join (%lisp-directory) "techne/verify/Eval.lean")))

(define (nat n)
  "Encode N as a nonnegative Lean numeral."
  (unless (and (exact-integer? n) (>= n 0)) (error "Invalid local or arity" n))
  (number->string n))

(define (node tag . args)
  "Apply a fixed Lean constructor TAG to already encoded ARGS."
  (string-append "(." tag " " (string-join args " ") ")"))

(define (lean-list items)
  "Encode the list of Lean expressions ITEMS."
  (string-append "[" (string-join items ", ") "]"))

(define (encode-expression tree literal operation)
  "Encode TREE with the LITERAL encoder and OPERATION resolver.
OPERATION receives the call and an encoder for nested expressions."
  (define (emit x)
    (match x
      [(list 'local i) (node "localVar" (nat i))]
      [(list 'if c y n) (node "ite" (emit c) (emit y) (emit n))]
      [(list 'let bs body)
       ;; IDs are compiler variable numbers, not de Bruijn indices. A
       ;; parallel let's initializers cannot refer to their sibling IDs.
       (fold-right (lambda (b k) (node "let1" (nat (car b)) (emit (cadr b)) k)) (emit body) bs)]
      [(cons 'begin (cons a rest)) (fold (lambda (y k) (node "seq" k (emit y))) (emit a) rest)]
      [(list (or 'and 'or) a) (emit a)]
      [(cons 'and (cons a rest)) (node "ite" (emit a) (emit (cons 'and rest)) (emit #f))]
      ;; The contract checker admits only boolean operands of or.
      [(cons 'or (cons a rest)) (node "ite" (emit a) (emit #t) (emit (cons 'or rest)))]
      [(cons (or 'literal 'void) _) (node "lit" (literal x))]
      [(? pair?) (operation x emit)]
      [_ (node "lit" (literal x))]))
  (emit tree))
