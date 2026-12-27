;;; syntax-rules patterns beyond the basic cases in tests/language.rs.

(test-begin "syntax-rules")

(define-syntax rest-of (syntax-rules () ((_ . args) 'args)))
(test '(1 2) (rest-of 1 2))
(test '() (rest-of))

(define-syntax tail (syntax-rules () ((_ a . b) 'b)))
(test '(2 3) (tail 1 2 3))
(test 4 (tail 1 . 4))

(define-syntax my-let*
  (syntax-rules ()
    ((_ () body ...) (let () body ...))
    ((_ ((x v) rest ...) body ...) (let ((x v)) (my-let* (rest ...) body ...)))))
(test 3 (my-let* ((a 1) (b (+ a 1))) (+ a b)))

;; An escaped ellipsis is the macro's own, whatever the name is where the
;; macro is used; as data and to `match` it is that name.
(define-syntax def-vec
  (syntax-rules () ((_ name) (define-syntax name (... (syntax-rules () ((_ x ...) (vector x ...))))))))
(test #(4 5 6) (let ((... 'shadow)) (def-vec v) (v 4 5 6)))
(define-syntax def-def
  (syntax-rules ()
    ((_ n) (define-syntax n (syntax-rules () ((_ m) (define-syntax m (syntax-rules () ((_ x (... (... ...))) (list x (... (... ...))))))))))))
(test '(1 2 3) (let () (def-def g) (g h) (h 1 2 3)))
(define-syntax rest-of (syntax-rules () ((_ v) (match v ((list a xs (... ...)) xs) (_ 'none)))))
(test '(2 3) (rest-of '(1 2 3)))
(define-syntax dots (syntax-rules () ((_) '(a (... ...) (... (b ...))))))
(test '(a ... (b ...)) (dots))
(test #t (eq? '... (cadr (dots))))

;; A template's dotted tail that is a list continues the list, as
;; `(f 1 . (2))` reads as `(f 1 2)`.
(define-syntax two (syntax-rules () ((_ a b) (list a b))))
(define-syntax one-and (syntax-rules () ((_ . args) (two 1 . args))))
(test '(1 2) (one-and 2))
(test '(1 2) (two 1 . (2)))

(test-end)
