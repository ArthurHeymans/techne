;;; Integer contracts. Loading this library requires no prover. The compiler
;;; snapshots the callees of each of the three lambdas. The contract belongs
;;; to the resulting procedure, never to a mutable global name.
(define-library (techne verify)
  (export define-verified-integer define-verified-cell implies integer-contract collect-integer-contracts
          procedure-contract contract-kind contract-exception
          contract-name contract-parameters contract-result contract-before contract-body contract-after
          integer-contract-violation?)
  (import (techne))
  (begin
    (define %contracts (make-weak-hash-table))
    (define %collect (make-parameter #f))

    (define-record-type declaration
      (%declaration kind name params result pre body post exception token)
      %declaration?
      (kind contract-kind) (exception contract-exception)
      (name contract-name) (params contract-parameters) (result contract-result)
      (pre contract-before) (body contract-body) (post contract-after) (token %token))

    (define (procedure-contract proc)
      "Return PROC's declared contract, or #f if absent.
The record contains a copy of the resolved terms. Local numbers index
lexical bindings. An invoke node holds the captured callee. This is a
declaration, not a proof status."
      (define (copy x) (if (pair? x) (cons (copy (car x)) (copy (cdr x))) x))
      (let ((c (and (procedure? proc) (hash-table-ref/default %contracts proc #f))))
        (and c (%declaration (contract-kind c) (contract-name c) (copy (contract-parameters c)) (contract-result c)
                             (copy (contract-before c)) (copy (contract-body c)) (copy (contract-after c))
                             (copy (contract-exception c)) #f))))

    (define (integer-contract proc)
      "Return PROC's pure integer declaration, or #f if absent."
      (let ((c (procedure-contract proc))) (and c (eq? (contract-kind c) 'integer) c)))

    (define-record-type violation
      (%violation phase token)
      %violation?
      (phase %phase) (token %owner))

    (define (integer-contract-violation? proc e)
      "Return #t if E is evidence against PROC's contract.
A procedure must establish its own postcondition and preconditions for
its calls. It may rely on the postconditions of the procedures it calls."
      (let ((c (hash-table-ref/default %contracts proc #f)))
        (and c (error-object? e)
             (match (error-object-irritants e)
               [(list _ (? %violation? v))
                (let ((own? (eq? (%owner v) (%token c))))
                  (case (%phase v) ((requires) (not own?)) ((ensures) own?)))]
               [_ #f]))))

    (define (collect-integer-contracts thunk)
      "Run THUNK and return the contracted procedures it defined, in order.
Reject a definition replaced during collection. For trusted build tools."
      (let ((entries '()))
        (parameterize ((%collect (lambda (p get) (set! entries (cons (cons p get) entries)))))
          (thunk))
        (map (lambda (entry)
               (unless (eq? (car entry) ((cdr entry)))
                 (error "Contracted binding changed during verification" (contract-name (procedure-contract (car entry)))))
               (car entry))
             (reverse entries))))

    (define-syntax implies
      (syntax-rules ()
        "Return #t if A is false, otherwise evaluate B."
        ((_ a b) (or (not a) b))))

    ;; A primitive must have the compiler's root binding and the expected
    ;; value. An ordinary procedure with the same spelling is not a primitive.
    (define %ops `((+ . ,+) (- . ,-) (* . ,*) (min . ,min) (max . ,max)
                   (< . ,<) (<= . ,<=) (= . ,=) (> . ,>) (>= . ,>=) (not . ,not)))

    (define %cell-ops `((unbox . ,unbox) (set-box! . ,set-box!) (error . ,error)))

    ;; Each result is (sort . term); only booleans can control a branch.
    (define (%normalize piece types mode result-type)
      (define tree (cadr piece))
      (define callees (caddr piece))
      (define (compatible? expected got) (or (eq? got expected) (eq? got 'never)))
      (define (check expr env)
        (define (expect type x)
          (let ((t (check x env)))
            (unless (compatible? type (car t)) (error "Wrong contract operand type" type x))
            (cdr t)))
        (define (operands type xs) (map (lambda (x) (expect type x)) xs))
        (match expr
          [(? exact-integer? n) (cons 'int n)]
          [(? boolean? b) (cons 'bool b)]
          [(list 'local id) (cons (cdr (assv id env)) expr)]
          [(list 'if c y n)
           (let* ((yes (check y env)) (no (check n env))
                  (kind (if (eq? (car yes) 'never) (car no) (car yes))))
             (unless (compatible? kind (car no)) (error "Different branch types" expr))
             (cons kind (list 'if (expect 'bool c) (cdr yes) (cdr no))))]
          [(cons 'begin forms)
           (unless (eq? mode 'cell) (error "Unsupported contract expression" expr))
           (let ((parts (map (lambda (x) (check x env)) forms)))
             (cons (car (car (reverse parts))) (cons 'begin (map cdr parts))))]
          [(list 'void) (cons 'unit expr)]
          [(list 'let bindings body)
           (let* ((bs (map (lambda (b) (cons (car b) (check (cadr b) env))) bindings))
                  (t (check body (append (map (lambda (b) (cons (car b) (cadr b))) bs) env))))
             (cons (car t) (list 'let (map (lambda (b) (list (car b) (cddr b))) bs) (cdr t))))]
          [(cons (and op (or 'and 'or)) xs) (cons 'bool (cons op (operands 'bool xs)))]
          [(cons 'call (cons i (cons name (cons native? xs))))
           (let ((callee (list-ref callees i)) (op (assq name %ops)) (n (length xs)))
             (cond
               (op
                (unless (and native? (eq? callee (cdr op))) (error "Shadowed contract operator" name))
                (unless (case name
                          ((not) (= n 1)) ((+ *) #t) ((- min max) (> n 0)) (else (>= n 2)))
                  (error "Wrong operator arity" name n))
                (when (and (eq? name '*) (> (count (lambda (x) (not (exact-integer? x))) xs) 1))
                  (error "Only multiplication by constants is supported" expr))
                (cons (if (memq name '(+ - * min max)) 'int 'bool)
                      (cons name (operands (if (eq? name 'not) 'bool 'int) xs))))
               ((and (eq? mode 'cell) (assq name %cell-ops))
                => (lambda (primitive)
                     (unless (and native? (eq? callee (cdr primitive))) (error "Shadowed cell operation" name))
                     (match (cons name xs)
                       [(list 'unbox b) (cons 'int (list 'unbox (expect 'cell b)))]
                       [(list 'set-box! b v) (cons 'unit (list 'set-box! (expect 'cell b) (expect 'int v)))]
                       [(list 'error (list 'literal (? string? _))) (cons 'never '(error (literal message)))]
                       [_ (error "Bad cell operation" expr)])))
               ((and (memq mode '(integer cell)) (integer-contract callee))
                => (lambda (spec)
                     (unless (= n (length (contract-parameters spec))) (error "Wrong contracted call arity" name n))
                     (cons 'int (cons 'invoke (cons callee (operands 'int xs))))))
               (else (error "Expected a primitive or contracted body call" name))))]
          [_ (error "Unsupported contract expression" expr)]))
      (let ((t (check tree (map cons (iota (length types)) types))))
        (unless (compatible? result-type (car t)) (error "Wrong contract result type" tree))
        (cdr t)))

    (define (%part proc tree . callees) (list proc tree callees))

    (define (%register proc getter declaration)
      (hash-table-set! %contracts proc declaration)
      (when (%collect) ((%collect) proc getter))
      proc)

    (define (%attach proc getter name params result pre body post token [failure #f] [snapshots '()])
      (let* ((kind (if failure 'cell 'integer)) (types (make-list (length params) 'int))
             (names (append snapshots (cons result params)))
             (inputs (if failure (cons 'cell (cdr types)) types))
             (outputs (cons 'int (if failure (cons 'int types) types))))
        (unless (and (every symbol? names) (equal? names (delete-duplicates names)))
          (error "Duplicate or invalid parameter or result" names))
        (%register proc getter
          (%declaration kind name params result (%normalize pre types 'predicate 'bool)
                        (%normalize body inputs kind 'int) (%normalize post outputs 'predicate 'bool)
                        (and failure (%normalize failure (cons 'int types) 'predicate 'bool)) token))))

    (define-syntax define-verified-cell
      (syntax-rules ()
        "Define a procedure over one private integer box and integer arguments.
After the docstring write #:modifies (old new) #:requires pre
#:ensures (result) post #:raises exceptional body. OLD and NEW are
snapshots. No other task may access the box during the call."
        ((_ (name cell arg ...) doc #:modifies (old new) #:requires pre
            #:ensures (result) post #:raises exceptional body)
         (define name
           (let ((before (%closed-code %part (old arg ...) pre))
                 (code (%closed-code %part (cell arg ...) body))
                 (after (%closed-code %part (old arg ... result new) post))
                 (failed (%closed-code %part (old arg ... new) exceptional))
                 (get (lambda () name)) (token (box #f)))
             (unless (string? 'doc) (error "Expected a literal docstring" 'name))
             (let ((accept? (car before)) (run (car code)) (ensure? (car after)) (on-error? (car failed)))
               (define (name cell arg ...) doc
                 (let ((snapshot (unbox cell)))
                   (unless (and (exact-integer? snapshot) (exact-integer? arg) ...)
                     (error "Expected exact integers" 'name))
                   (unless (accept? snapshot arg ...) (error "Cell precondition failed" 'name (%violation 'requires token)))
                   (let ((value (guard (e (#t (unless (on-error? snapshot arg ... (unbox cell))
                                                (error "Exceptional postcondition failed" 'name (%violation 'ensures token)))
                                              (raise e)))
                                  (run cell arg ...))))
                     (unless (ensure? snapshot arg ... value (unbox cell))
                       (error "Cell postcondition failed" 'name (%violation 'ensures token)))
                     value)))
               (%attach name get 'name '(cell arg ...) 'result before code after token failed '(old new))))))))

    (define-syntax define-verified-integer
      (syntax-rules ()
        "Define a fixed-arity integer procedure with checked entry and exit.
Write (define-verified-integer (name x ...) doc #:requires pre
#:ensures (result) post expression). Calls capture the current callee.
Run `techne verify` on the file to prove the contract offline."
        ((_ (name arg ...) doc #:requires pre #:ensures (result) post body)
         (define name
           (let ((before (%closed-code %part (arg ...) pre))
                 (code (%closed-code %part (arg ...) body))
                 (after (%closed-code %part (arg ... result) post))
                 (get (lambda () name)) (token (box #f)))
             (unless (string? (quote doc)) (error "Expected a literal docstring" (quote name)))
             (let ((accept? (car before)) (run (car code)) (ensure? (car after)))
               (define (name arg ...) doc
                 (unless (and (exact-integer? arg) ...) (error "Expected exact integers" 'name))
                 (unless (accept? arg ...) (error "Integer precondition failed" 'name (%violation 'requires token)))
                 (let ((value (run arg ...)))
                   (unless (ensure? arg ... value) (error "Integer postcondition failed" 'name (%violation 'ensures token)))
                   value))
               (%attach name get 'name '(arg ...) 'result before code after token)))))))))
