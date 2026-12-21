(import (techne test) (techne path))
(test-file #:environment 'host)

(define (put dir name forms)
  (call-with-output-file (path-join dir name)
    (lambda (p) (for-each (lambda (form) (write form p) (newline p)) forms))))

(define (run dir args success? expected)
  (call-with-process (test-executable) args
    (lambda (p)
      (let* ((stderr (spawn (lambda () (process-read-all p 'stderr))))
             (out (process-read-all p 'stdout)) (err (task-join stderr))
             (status (process-wait p)))
        (if (eq? success? 'usage)
            (begin (assert-equal 2 status) (assert-equal "" out))
            (assert-equal success? (eqv? 0 status) (string-append out err)))
        (assert-true (string-contains (string-append out err) expected) (string-append out err))
        (string-append out err)))
    #:directory dir #:stdin 'null #:environment '(("TECHNE_LEAN" . ""))))

(define-test "library outside the checkout: offline proof, VM deployment and callee change" #:timeout 100
  (call-with-temporary-directory
    (lambda (dir)
      (define (library body)
        (put dir "lib/acme/demo/base.sld"
             `((define-library (acme demo base)
                 (export gap) (import (techne) (techne verify))
                 (begin
                   (define-verified-integer (gap a b) "Return the distance from A to B."
                     #:requires (<= a b) #:ensures (r) (= (+ a r) b) ,body))))))
      (define args '("verify" "--cache" "build/proofs" "src/app.scm"))
      (make-directory (path-join dir "lib/acme/demo"))
      (make-directory (path-join dir "src"))
      (put dir "techne-package.scm" '((package (acme demo) (version "0.1.0"))))
      (library '(- b a))
      (put dir "lib/acme/demo/math.sld"
           '((define-library (acme demo math)
               (export distance) (import (techne) (techne verify) (acme demo base))
               (begin
                 (define-verified-integer (distance a b) "Return the absolute difference of A and B."
                   #:requires #t #:ensures (r) (>= r 0)
                   (if (< a b) (gap a b) (gap b a)))))))
      (put dir "src/app.scm" '((import (acme demo math)) (display (distance 9 2))))
      (assert-equal "7" (run dir '("run" "--world" "vm" "src/app.scm") #t "7"))
      (run dir '("check" ".") #t "0 problems")
      (run dir '("lock" ".") #t "")
      (run dir args #t "(proved 2 cached 0)")
      (run dir '("verify" "--locked" "--package=." "--store=store" "--cache=build/proofs"
                 "--" "lib/acme/demo/math.sld") #t "(proved 0 cached 2)")
      ;; Load without running the broken function: the offline proof, not
      ;; the runtime wrapper, must reject the modified dependency.
      (put dir "src/app.scm" '((import (acme demo math))))
      (library '(- a b))
      (run dir args #f "(counterexample gap ((a . 0) (b . 1))"))))

(define-test "callers must establish preconditions even with a trivial postcondition" #:timeout 80
  (call-with-temporary-directory
    (lambda (dir)
      (put dir "base.sld"
           '((define-library (base) (export step) (import (techne) (techne verify))
               (begin (define-verified-integer (step x) "Return X."
                        #:requires (>= x 0) #:ensures (y) (= y x) x)))))
      (put dir "bad.scm"
           '((import (techne verify) (prefix (base) base-))
             (define-verified-integer (step x) "Call without a guard."
               #:requires #t #:ensures (y) #t (base-step x))))
      (run dir '("verify" "bad.scm") #f "(counterexample step ((x . -1))"))))

(define-test "reject malformed options, missing declarations and replaced procedures" #:timeout 30
  (call-with-temporary-directory
    (lambda (dir)
      (for-each (lambda (args) (run dir (cons "verify" args) 'usage "usage: techne verify"))
                '(() ("--bogus") ("--cache") ("--cache=" "test.scm") ("--cache" "dir") ("--store" "dir" "test.scm")))
      (put dir "empty.scm" '())
      (run dir '("verify" "empty.scm") #f "No integer contracts loaded")
      (put dir "replace.scm"
           '((import (techne verify))
             (define-verified-integer (step x) "Increment X." #:requires #t #:ensures (y) (> y x) (+ x 1))
             (set! step (lambda (x) x))))
      (run dir '("verify" "replace.scm") #f "Contracted binding changed"))))

(define-test "reject a module binding named like an arithmetic primitive"
  (call-with-temporary-directory
    (lambda (dir)
      (put dir "shadow.scm"
           '((import (techne verify))
             (define (+ a b) (- a b))
             (define-verified-integer (step x) "Increment X."
               #:requires #t #:ensures (y) (> y x) (+ x 1))))
      (run dir '("run" "--world" "vm" "shadow.scm") #f "Shadowed contract operator"))))

(define-test "a caller may not rely on a stronger result than the declared summary" #:timeout 80
  (call-with-temporary-directory
    (lambda (dir)
      ;; Both bodies are identities. Inlining would discharge this obligation,
      ;; but the caller has to accept a callee that returns more than X too.
      (put dir "loose.scm"
           '((import (techne verify))
             (define-verified-integer (loose x) "Return at least X."
               #:requires #t #:ensures (r) (>= r x) x)
             (define-verified-integer (tight x) "Return exactly X."
               #:requires #t #:ensures (r) (= r x) (loose x))))
      (let ((report (run dir '("verify" "loose.scm") #f "(unproved tight)")))
        (assert-false (string-contains report "(counterexample"))))))

(define-test "prove exact primitives, unused arguments, let and short circuit" #:timeout 80
  (call-with-temporary-directory
    (lambda (dir)
      (put dir "linear.scm"
           '((import (techne verify))
             (define-verified-integer (first x unused) "Return X."
               #:requires #t #:ensures (r) (= r x) x)
             (define-verified-integer (constant) "Return two."
               #:requires #t #:ensures (r) (= r 2) 2)
             (define-verified-integer (offset x) "Bound X below."
               #:requires (not (< x -10)) #:ensures (r) (and (>= r 0) (or (> r x) (= r x)))
               (let ((d (+ (* 2 x) (- x) 0))) (max 0 d)))))
      (run dir '("verify" "linear.scm") #t "(proved 3 cached 0)"))))
