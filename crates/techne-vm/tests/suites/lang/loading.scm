;;; Modules a top-level `require` loads, and packages, are evaluated from
;;; Scheme a form at a time: what they run can wait in a task.

(test-begin "loading")

;; Files beside this program, whose name differs between the runs in each
;; mode; required by their names relative to it.
(define base (car (command-line)))
(define (file name) (string-append base "." name ".scm"))
(define (relative name) (let ((p (file name))) (substring p (+ 1 (%last-slash p)) (string-length p))))
(define (%last-slash s)
  (let loop ((i (- (string-length s) 1))) (if (char=? (string-ref s i) #\/) i (loop (- i 1)))))
(define (write-file! name . forms)
  (call-with-output-file (file name) (lambda (port) (for-each (lambda (f) (write f port) (newline port)) forms))))
(define (in-task thunk) (task-join (spawn thunk)))

;; The module evaluated in: a file of its own, beside the others.
(write-file! "main" '(define main-module #t))
(define main (file "main"))

;; A module whose top level waits, required by one required in a task.
(write-file! "waits" '(provide twice waited) '(define (twice x) (* 2 x)) '(define waited (begin (sleep 1) 'yes)))
(write-file! "uses" `(require ,(relative "waits")) '(define uses-value (list (twice 21) waited)))
(test '(42 yes)
      (in-task (lambda () (eval-source (string-append "(require \"" (relative "uses") "\") uses-value") main main))))
;; Loaded once: requiring it again runs nothing.
(test '(42 yes) (in-task (lambda () (eval-source (string-append "(require \"" (relative "uses") "\") uses-value") main main))))

;; A handler of what a module's top level raises runs there and can wait.
(write-file! "raises" '(define asked (raise-continuable 'which?)))
(test 'answer
      (in-task (lambda ()
        (with-exception-handler (lambda (c) (sleep 1) 'answer)
          (lambda () (eval-source (string-append "(require \"" (relative "raises") "\") asked") main main))))))

;; A module that fails to load fails the require; one requiring itself is
;; told so.
(write-file! "fails" '(define before 1) '(car 1))
(test-error (in-task (lambda () (eval-source (string-append "(require \"" (relative "fails") "\")") main main))))
(write-file! "circular" `(require ,(relative "circular")))
(test "circular module dependency"
      (in-task (lambda ()
        (guard (e (#t (condition/report-string e)))
          (eval-source (string-append "(require \"" (relative "circular") "\")") main main)))))

;; A module whose loading task was killed is not loading for ever: it is
;; as far as it got, as a module that failed to load.
(write-file! "stuck" '(define stuck-before 'here) '(sleep 100000) '(define stuck-after 'never))
(define stuck (spawn (lambda () (eval-source (string-append "(require \"" (relative "stuck") "\")") main main))))
(sleep 5)
(task-kill stuck)
(test 'here (in-task (lambda () (eval-source (string-append "(require \"" (relative "stuck") "\") stuck-before") main main))))

;; A module whose own `require` is a procedure: it is called, nothing loads.
(write-file! "never" '(car 'loaded))
(write-file! "shadows" '(provide got) '(define got #f) '(define (require . files) (set! got files)) `(require ,(relative "never")))
(test (list (relative "never"))
      (in-task (lambda () (eval-source (string-append "(require \"" (relative "shadows") "\") got") main main))))

;; An operand the compiler cannot load stops the files after it loading.
(eval '(define side-loads 0) "root")
(write-file! "side" '(set! side-loads (+ side-loads 1)))
(test-error (in-task (lambda () (eval-source (string-append "(require \"" (relative "missing") "\" \"" (relative "side") "\")") main main))))
(test-error (in-task (lambda () (eval-source (string-append "(require 123 \"" (relative "side") "\")") main main))))
(write-file! "bad" '(provide absent))
(in-task (lambda () (guard (e (#t #f)) (eval-source (string-append "(require \"" (relative "bad") "\")") main main))))
(test-error (in-task (lambda () (eval-source (string-append "(require \"" (relative "bad") "\" \"" (relative "side") "\")") main main))))
(test 0 side-loads)

;; Modules are entered by their forms only.
(test-error (%enter-module -1))
(test-error (%enter-module (open-input-string "")))

;; A module another task is loading is told so, not taken for a cycle.
(eval '(define slow-go (make-channel)) "root")
(write-file! "slow" '(channel-recv slow-go) '(define slow-done #t))
(define slow-loader (spawn (lambda () (eval-source (string-append "(require \"" (relative "slow") "\")") main main))))
(sleep 5)
(test "module being loaded by another task"
      (in-task (lambda ()
        (guard (e (#t (condition/report-string e)))
          (eval-source (string-append "(require \"" (relative "slow") "\")") main main)))))
(channel-send slow-go #t)
(task-join slow-loader)

;; While a task stages a package, another task's require of a file in its
;; directory loads the published module, not one of the package's
;; generation: retired with it when the package fails, it would load again.
(eval '(define dep-loads 0) "root")
(eval '(define staging-go (make-channel)) "root")
(write-file! "dep" '(set! dep-loads (+ dep-loads 1)))
(write-file! "staged" '(channel-recv staging-go) '(car 1))
(define stager (spawn (lambda () (guard (e (#t 'failed)) (load-package 'staged (file "staged"))))))
(sleep 5)
(in-task (lambda () (eval-source (string-append "(require \"" (relative "dep") "\")") main main)))
(channel-send staging-go #t)
(test 'failed (task-join stager))
(in-task (lambda () (eval-source (string-append "(require \"" (relative "dep") "\")") main main)))
(test 1 dep-loads)

;; A package whose top level waits loads in a task.
(write-file! "package" '(define (package-hello) 'hello) '(define package-waited (begin (sleep 1) 'waited)))
(test 1 (in-task (lambda () (load-package 'loading-package (file "package")))))
(test 'waited (eval 'package-waited (package-module (find-package 'loading-package))))
(unload-package 'loading-package)

;; `load` evaluates a file's forms in an environment, each time.
(define loaded-file (string-append base ".loaded.scm"))
(call-with-output-file loaded-file
  (lambda (p) (write '(define loaded-count (+ 1 before)) p) (write '(* 2 loaded-count) p)))
(define before 1)
(test 4 (load loaded-file))
(set! before 10)
(test '(22 11) (let ((v (load loaded-file))) (list v loaded-count)))
(define load-env (environment '(scheme base) '(scheme load)))
(eval '(define before 100) load-env)
(test '(202 101 11) (let ((v (load loaded-file load-env))) (list v (eval 'loaded-count load-env) loaded-count)))
;; Left and entered again, it goes on with the forms not evaluated yet.
(define (write-forms . forms) (call-with-output-file loaded-file (lambda (p) (for-each (lambda (f) (write f p)) forms))))
(define leave #f) (define back #f) (define steps '())
(write-forms '(set! steps '(one)) '(call/cc (lambda (k) (set! back k) (leave 'left))) '(set! steps (cons 'two steps)))
(test '((two one)) (let ((v (call/cc (lambda (k) (set! leave k) (load loaded-file) 'loaded)))) (if (eq? v 'left) (back #f) (list steps))))
(write-forms '(define included 7) '(define (twice-included) (* 2 included)))
(test '(7 14) (eval `(let () (include ,loaded-file) (list included (twice-included)))))
;; A program's definitions may come after their use, by any name of `define`.
(write-forms '(import (prefix (scheme base) b:) (scheme base)) '(b:define (f) (abs -1)) '(b:define (abs x) 42) '(f))
(test 42 (load loaded-file (environment '(only (scheme base)))))
(write-forms '(import (rename (techne) (import bring))) '(bring (rename (scheme base) (define def))) '(def (f) (length '(a b))) '(def (length l) 99) '(f))
(test 99 (load loaded-file (environment '(only (scheme base)))))
;; Also by a name an import in a `begin` gave, or one after forms that stand
;; for nothing; and what is no definition by then declares nothing.
(define renaming '(import (rename (scheme base) (define def))))
(for-each
 (lambda (lead)
   (apply write-forms (append lead '((def (f) (length '(a b))) (def (length l) 99) (f))))
   (test 99 (load loaded-file (environment '(only (scheme base))))))
 `(((begin ,renaming)) ((begin) ,renaming) ((cond-expand (no-such-feature)) ,renaming) ((define-library (leading lib) (export)) ,renaming)))
(write-forms `(begin ,renaming) '(def (define x) (length x)) '(define (list 1 2)))
(test 2 (load loaded-file (environment '(only (scheme base)))))
;; What a text defines is not the syntax of that name, before it too.
(write-forms '(begin (set! steps '(called))) '(define (begin x) x))
(test 'refused (guard (e ((error-object? e) 'refused)) (load loaded-file (environment '(only (scheme base)))) 'evaluated))
;; Unless an import in between leaves no definition of it, only a call.
(for-each
 (lambda (lead)
   (write-forms lead '(def (define x) (+ x 1)) '(def (import) 41) '(def (begin) 41) '(def (cond-expand) 41)
                '(list (define (import)) (define (begin)) (define (cond-expand))))
   (test '(42 42 42) (load loaded-file (environment '(only (scheme base))))))
 `(,renaming (begin ,renaming) (cond-expand (r7rs ,renaming))))
;; However many forms lead, each is looked at once for what it defines: this
;; many squared would take minutes.
(call-with-output-file loaded-file
  (lambda (p)
    (do ((i 0 (+ i 1))) ((= i 20000)) (write '(begin) p))
    (do ((i 0 (+ i 1))) ((= i 20000)) (write '(define last 'done) p))
    (write 'last p)))
(test 'done (load loaded-file (environment '(only (scheme base)))))
;; A renamed import loads its library as `import` does: it can wait.
(write-forms '(import (rename (techne) (define-library deflib) (import bring)))
             '(deflib (renamed waits) (export waited) (import (techne)) (begin (define waited (begin (sleep 1) 'waited))))
             '(bring (renamed waits)) 'waited)
(test 'waited (task-join (spawn (lambda () (load loaded-file (environment '(only (scheme base))))))))
;; So may those of a file it includes.
(define included-file (string-append base ".included.scm"))
(call-with-output-file included-file
  (lambda (p) (for-each (lambda (f) (write f p)) '((import (rename (scheme base) (define def))) (def (f) (length '(a b))) (def (length l) 99)))))
(write-forms `(include ,included-file) '(f))
(test 99 (load loaded-file (environment '(only (scheme base)))))
(delete-file included-file)
(delete-file loaded-file)
(test #t (guard (e ((file-error? e) #t)) (load loaded-file)))

(test-end)
