;;; A scope owns its type names and signatures. Keep it private unless
;;; other modules should share its vocabulary. No process-wide registry.
;;;
;;; (define-types edits (Session Decision) #:affine (Pending Ready)
;;;   (preview (Pending Session -> Ready))
;;;   (accept (Ready -> Decision)))
;;; (define-checked edits (apply-edit p s) (Pending Session -> Decision)
;;;   (let ((r (preview p s))) (accept r)))
;;;
;;; This checks uses, not the truth of declarations. Calls from unchecked
;;; code, aliases already present on entry and later changes to a binding
;;; are outside the check. Guard real resources at runtime as usual.

(define-record-type <scope>
  (make-scope types affine signatures)
  scope?
  (types scope-types)
  (affine scope-affine)
  (signatures scope-signatures set-scope-signatures!))

;; Keep a reference to the owner alongside %binding-identity. Slots are
;; local to this VM. Importing under another name preserves the slot.
(define-record-type <signature>
  (signature identity getter inputs output)
  signature?
  (identity signature-id)
  (getter signature-getter)
  (inputs signature-inputs)
  (output signature-output))

(define (lookup scope id)
  (find (lambda (sig) (equal? (signature-id sig) id)) (scope-signatures scope)))

(define (distinct! who names)
  (let loop ((rest names))
    (unless (null? rest)
      (unless (symbol? (car rest)) (error "expected a name" who (car rest)))
      (when (memq (car rest) (cdr rest)) (error "duplicate name" who (car rest)))
      (loop (cdr rest)))))

(define (check-types! scope who inputs output)
  (for-each (lambda (t) (unless (memq t (scope-types scope)) (error "unknown type" who t)))
            (cons output inputs)))

(define (register! scope id getter inputs output)
  ;; Re-evaluating a definition in the editor replaces its entry.
  (let ((others (remove (lambda (sig) (equal? (signature-id sig) id)) (scope-signatures scope))))
    (set-scope-signatures! scope (cons (signature id getter inputs output) others))))

(define-syntax define-types
  (syntax-rules (->)
    "Define SCOPE with reusable types, affine types and trusted signatures.
(define-types SCOPE (TYPE ...) [#:affine (TYPE ...)] (PROC (T ... -> R)) ...)
String, Boolean and Integer are built in. Each use of an affine binding
moves its value. The trusted procedures must have module bindings."
    ((_ scope (plain ...) (proc sig) ...)
     (define-types scope (plain ...) #:affine () (proc sig) ...))
    ((_ scope (plain ...) #:affine (affine ...) (proc (input ... -> output)) ...)
     (define scope
       (let ((s (make-scope '(Boolean String Integer plain ... affine ...) '(affine ...) '())))
         (distinct! 'scope (scope-types s))
         (begin
           (check-types! s 'proc '(input ...) 'output)
           (when (lookup s (%binding-identity proc)) (error "duplicate signature" 'proc))
           (register! s (%binding-identity proc) (lambda () proc) '(input ...) 'output)) ...
         s)))))

;; Mirror lexical bindings with lambdas over fresh checker variables.
;; Let the expander resolve shadowing, including macro-introduced names.
;; Quoted names serve only for diagnostics and rejecting duplicate
;; spellings in one parameter or let list, not for tracking moves.
(define-record-type <variable>
  (variable name type)
  variable?
  (name variable-name)
  (type variable-type))

(define (atom-type name value)
  (cond ((symbol? name)
         (unless (variable? value) (error "expected a checked local" name))
         value)
        ((boolean? name) 'Boolean)
        ((string? name) 'String)
        ((exact-integer? name) 'Integer)
        (else (error "unsupported checked literal" name))))

(define-syntax %expression
  (syntax-rules (let if begin lambda set! quote)
    ((_ (let ((name rhs) ...) first more ...))
     (list 'let '(name ...) (list (%expression rhs) ...)
           (lambda (name ...) (%expression (begin first more ...)))))
    ((_ (if c a b)) (list 'if (%expression c) (%expression a) (%expression b)))
    ((_ (begin e ...)) (list 'begin (%expression e) ...))
    ((_ (lambda . args)) (error "unsupported checked form" 'lambda))
    ((_ (set! . args)) (error "unsupported checked form" 'set!))
    ((_ (quote . args)) (error "unsupported checked form" 'quote))
    ((_ (op arg ...)) (list 'call 'op (%binding-identity op) (list (%expression arg) ...)))
    ((_ (head . tail)) (error "unsupported checked form" 'head))
    ((_ atom) (atom-type 'atom atom))))

(define (check! scope who params inputs output body)
  (define spent '())
  (define (bind names types inner)
    (distinct! who names)
    (infer (apply inner (map variable names types))))
  (define (expect at expected actual)
    (unless (eq? expected actual) (error "type mismatch" who at 'expected expected 'got actual)))
  (define (infer expr)
    (cond
      ((symbol? expr) expr) ; literal type
      ((variable? expr)
       (let ((t (variable-type expr)))
         (when (memq expr spent) (error "already moved" who (variable-name expr) t))
         (when (memq t (scope-affine scope)) (set! spent (cons expr spent)))
         t))
      (else
       (match expr
         (('begin first . rest) (fold (lambda (e previous) (infer e)) (infer first) rest))
         (('let names init inner)
          (bind names (reverse (fold (lambda (e ts) (cons (infer e) ts)) '() init)) inner))
         (('if test yes no)
          (expect 'if 'Boolean (infer test))
          (let* ((before spent) (left (infer yes)) (after-left spent))
            (set! spent before)
            (expect 'branches left (infer no))
            ;; A later use must be valid on both paths.
            (for-each (lambda (b) (unless (memq b spent) (set! spent (cons b spent)))) after-left)
            left))
         (('call name id args)
          (let ((sig (or (lookup scope id) (error "missing signature" who name))))
            (unless (= (length args) (length (signature-inputs sig))) (error "wrong arity" who name))
            (for-each (lambda (arg t) (expect name t (infer arg))) args (signature-inputs sig))
            (signature-output sig)))
         (_ (error "unsupported checked expression" who expr))))))
  (check-types! scope who inputs output)
  (unless (= (length params) (length inputs)) (error "wrong parameter count" who))
  (expect 'return output (bind params inputs body)))

(define-syntax define-checked
  (syntax-rules (->)
    "Check a first-order procedure at load time, then define it normally.
(define-checked SCOPE (NAME PARAM ...) (ARG ... -> RESULT) BODY ...)
Use strings, booleans, integers, parameters, let, begin, if and declared
calls. A let binding moves an affine value. Both branches must return the
same type. A move in either branch prevents later use. The check trusts
signatures and does not protect against unchecked callers or redefinitions.
No runtime wrappers or checks are added to the procedure."
    ((_ scope (name param ...) (input ... -> output) first more ...)
     (begin
       ;; Block self-calls even when a previous definition or an import
       ;; supplies a signature with the same name.
       (check! scope 'name '(param ...) '(input ...) 'output
               (let ((name #f)) (lambda (param ...) (%expression (begin first more ...)))))
       (define (name param ...) first more ...)
       (register! scope (%binding-identity name) (lambda () name) '(input ...) 'output)))))
