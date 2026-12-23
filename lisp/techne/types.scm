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

(define (lookup scope slot)
  (find (lambda (sig) (= slot (car (signature-id sig)))) (scope-signatures scope)))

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
  (let ((others (remove (lambda (sig) (= (car (signature-id sig)) (car id))) (scope-signatures scope))))
    (set-scope-signatures! scope (cons (signature id getter inputs output) others))))

(define-syntax-shape define-types
  (_ scope (plain ...) (optional #:affine (affine ...)) (proc signature) ...)
  (define scope)
  (ignore plain affine signature))
(define-syntax define-types
  (syntax-rules (->)
    "Define SCOPE with reusable types, affine types and trusted signatures.
(define-types SCOPE (TYPE ...) [#:affine (TYPE ...)] (PROC (T ... -> R)) ...)
String, Boolean and Integer are built in. Each use of an affine binding
moves its value. The trusted procedures must have module bindings."
    ((_ scope (plain ...) (proc sig) ...)
     (define-types scope (plain ...) #:affine () (proc sig) ...))
    ((_ scope (plain ...) #:affine (affine ...) (proc (input ... -> output)) ...)
     (%define-local scope
       (let ((s (make-scope '(Boolean String Integer plain ... affine ...) '(affine ...) '())))
         (distinct! 'scope (scope-types s))
         (begin
           (check-types! s 'proc '(input ...) 'output)
           (when (lookup s (car (%binding-identity proc))) (error "duplicate signature" 'proc))
           (register! s (%binding-identity proc) (lambda () proc) '(input ...) 'output)) ...
         s)))))

;; Check TREE, the expression that the compiler resolved and will run.
;; Macros are expanded, locals are numbered from the parameters on, and a
;; call names the binding it uses: SLOTS has them by number, OWN is that of
;; the procedure itself. Names serve only for diagnostics.
(define (check! scope who params inputs output tree slots own)
  (define spent '())
  (define locals '())
  (define (bind! id name type) (set! locals (cons (list id name type) locals)))
  (define (expect at expected actual)
    (unless (eq? expected actual) (error "type mismatch" who at 'expected expected 'got actual)))
  (define (infer expr)
    (match expr
      [(? boolean?) 'Boolean]
      [(? exact-integer?) 'Integer]
      [(list 'literal (? string?)) 'String]
      [(list 'local id)
       (match (assv id locals)
         [(list _ name type)
          (when (memv id spent) (error "already moved" who name type))
          (when (memq type (scope-affine scope)) (set! spent (cons id spent)))
          type]
         [_ (error "unsupported checked variable" who)])]
      [(list 'let bindings body)
       (for-each (lambda (b) (bind! (car b) 'local (infer (cadr b)))) bindings)
       (infer body)]
      [(cons 'begin (cons first rest)) (fold (lambda (e _) (infer e)) (infer first) rest)]
      [(list 'if test yes no)
       (expect 'if 'Boolean (infer test))
       (let* ((before spent) (left (infer yes)) (after-left spent))
         (set! spent before)
         (expect 'branches left (infer no))
         ;; A later use must be valid on both paths. Both lists have what was
         ;; spent before, so add only what is missing.
         (for-each (lambda (id) (unless (memv id spent) (set! spent (cons id spent)))) after-left)
         left)]
      ;; A later operand may not run, but what it moves is gone if it did.
      [(cons (and op (or 'and 'or)) operands)
       (for-each (lambda (e) (expect op 'Boolean (infer e))) operands)
       'Boolean]
      [(list 'call i name _ args ...)
       ;; Its signature may be that of the definition it replaces.
       (when (= own (list-ref slots i)) (error "a checked procedure cannot call itself" who))
       (let ((sig (or (lookup scope (list-ref slots i)) (error "missing signature" who name))))
         (unless (= (length args) (length (signature-inputs sig))) (error "wrong arity" who name))
         (for-each (lambda (arg t) (expect name t (infer arg))) args (signature-inputs sig))
         (signature-output sig))]
      [(cons 'call-local _) (error "a checked procedure cannot call a local" who)]
      [_ (error "unsupported checked expression" who expr)]))
  (check-types! scope who inputs output)
  (distinct! who params)
  (unless (= (length params) (length inputs)) (error "wrong parameter count" who))
  (for-each bind! (iota (length params)) params inputs)
  (expect 'return output (infer tree)))

(define-syntax-shape define-checked
  (_ scope (name param ...) signature body ...)
  (define name body)
  (bind (param ...) body)
  (ignore signature))
(define-syntax define-checked
  (syntax-rules (->)
    "Check a first-order procedure at load time, then define it normally.
(define-checked SCOPE (NAME PARAM ...) (ARG ... -> RESULT) BODY ...)
Use strings, booleans, integers, parameters, let, begin, if, cond, and, or
and declared calls. A let binding moves an affine value. Both branches must
return the same type. A move in either branch prevents later use. The check
trusts signatures and does not protect against unchecked callers or
redefinitions.
No runtime wrappers or checks are added to the procedure."
    ((_ scope (name param ...) (input ... -> output) first more ...)
     ;; An error leaves the previous definition and its signature in place.
     (%define-local name
       (%live-code (lambda (proc tree slots id binding)
                     (let ((s scope))
                       (check! s 'name '(param ...) '(input ...) 'output tree slots (car id))
                       (register! s id binding '(input ...) 'output))
                     proc)
                   (param ...) first more ...)))))
