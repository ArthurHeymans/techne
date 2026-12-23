;;; Total procedures and theorems about them, both ordinary Scheme.
;;; A theorem is a predicate that should return #t for every argument of
;;; its declared types. Running it on one input tests that input. The
;;; prover checks all of them. Loading these definitions needs no prover.
;;;
;;; Types are values. (Tuple T ...) is a list with one element per type.

(define Integer 'Integer "The type of exact integers.")
(define Boolean 'Boolean "The type of #t and #f.")
(define (List type)
  "Return the type of proper lists whose elements have TYPE."
  (list 'List (%type type)))
(define (Tuple . types)
  "Return the type of lists with one element of each of TYPES, in order."
  (when (null? types) (error "Expected at least one type"))
  (cons 'Tuple (map %type types)))
;; Check a whole type. VARIABLES are those declared with #:forall, or #f
;; while a type is still being built.
(define (%type t [variables #f])
  (match t
    [(or 'Integer 'Boolean) t]
    [(list 'var (? symbol? a)) (if (or (not variables) (memq a variables)) t (error "Undeclared type variable" a))]
    [(list 'List element) (%type element variables) t]
    [(cons 'Tuple (? pair? ts)) (for-each (lambda (t) (%type t variables)) ts) t]
    [_ (error "Expected a type" t)]))

;; REQUIRES is the precondition, #t if there is none. ADMITS? runs it, or is
;; #f if there is none. CONDITIONS is a term that is true if every call that the
;; body makes meets the precondition of the procedure it calls.
(define-record-type total-terms
  (%total variables types result body measure requires admits? lemmas conditions)
  %total?
  (variables %total-variables) (types %total-types) (result %total-result)
  (body %total-body) (measure %total-measure) (requires %total-requires)
  (admits? %total-admits?) (lemmas %total-lemmas) (conditions %total-conditions))
(define-record-type theorem-terms
  (%theorem variables types body hint lemmas conditions)
  %theorem?
  (variables %theorem-variables) (types %theorem-types)
  (body %theorem-body) (hint %theorem-hint) (lemmas %theorem-lemmas)
  (conditions %theorem-conditions))

(define (contract-theory c)
  "Return the typed terms of total procedure or theorem C as a list.
A total gives (variables types body lemmas conditions result measure
requires), a theorem gives (variables types statement lemmas conditions
hint). Terms call procedure values."
  (let ((t (%terms c)))
    (%copy
      (if (%total? t)
          (list (%total-variables t) (%total-types t) (%total-body t) (%total-lemmas t) (%total-conditions t)
                (%total-result t) (%total-measure t) (%total-requires t))
          (list (%theorem-variables t) (%theorem-types t) (%theorem-body t) (%theorem-lemmas t) (%theorem-conditions t)
                (%theorem-hint t))))))

;; ----- Types of calls
;; Instantiating a signature turns its variables into (flex A), so they
;; cannot be confused with the fixed variables of the procedure calling it.

(define (%substitute type vars)
  (match type
    [(list (or 'var 'flex) _) (cond ((assoc type vars) => cdr) (else type))]
    [(cons (and head (or 'List 'Tuple)) ts) (cons head (map (lambda (t) (%substitute t vars)) ts))]
    [_ type]))
(define (%ground? type)
  (match type
    [(list 'flex _) #f]
    [(cons (or 'List 'Tuple) ts) (every %ground? ts)]
    [_ #t]))
(define (%unify param type vars)
  (match (cons param type)
    [(cons (list 'flex _) _) (if (assoc param vars) vars (cons (cons param type) vars))]
    [(cons (cons (and head (or 'List 'Tuple)) ps) (cons head2 ts))
     (if (and (eq? head head2) (= (length ps) (length ts)))
         (fold (lambda (pair vars) (%unify (car pair) (cdr pair) vars)) vars (map cons ps ts))
         vars)]
    [_ vars]))

;; ----- From resolved expressions to typed, total terms
;; Terms: integers, booleans, (local N), (let N value body), (if c a b),
;; (case list N M empty nonempty) binding the head and tail, (nil type),
;; (cons a b), (tuple a ...), (first t), (rest t), (only t) for the first of
;; a tuple of one, (equal a b), (unit), (length a),
;; (compare op a ...), (arith op a ...), (not a), (and a b), (or a b),
;; (call procedure a ...) and (self a ...). (unreachable type) is where a
;; precondition is false or the source has `error`, and (meets procedure a ...) is the precondition
;; of a call. Parameters are numbered from 0 and other bindings from -1
;; downwards.
;;
;; car and cdr have no value on the empty list. They are accepted only
;; where a test on the same list has excluded it, or the precondition GIVEN
;; for the parameters has. FACTS maps each list that
;; the enclosing tests decided to (nil type) or (cons head tail).
;;
;; A test whose answer the types already give disappears from the term, but
;; the computation it tested must not. It may not end, and Lean has to see
;; that. Tests and projections therefore only take paths, which are names
;; or components of names. `with-path` binds anything else first.

(define %comparisons '(< <= = > >=))
(define %projections '((car car) (cdr cdr) (cadr cdr car) (cddr cdr cdr) (caddr cdr cdr car)))
(define %list-ops
  `((car . ,car) (cdr . ,cdr) (cadr . ,cadr) (cddr . ,cddr) (caddr . ,caddr) (cons . ,cons)
    (list . ,list) (error . ,error) (null? . ,null?) (pair? . ,pair?) (equal? . ,equal?) (length . ,length) (%match-error . #t)))

(define (%path? term)
  (match term [(or '(unit) (list 'local _)) #t] [(list (or 'first 'rest 'only) t) (%path? t)] [_ #f]))
(define (%empty? x) (equal? x '(literal ())))
(define (%resolve term facts)
  (cond ((and (%path? term) (assoc term facts))
         => (lambda (fact) (match (cdr fact)
                             [(list 'cons a b) (list 'cons (%resolve a facts) (%resolve b facts))]
                             [empty empty])))
        (else term)))
;; Every nested pattern repeats the branch for values it does not match.
(define %largest-definition 4000)

(define (%elaborate piece names types self result #:given [given #f] #:measured [measured? #f])
  (define callees (caddr piece))
  (define last-local 0)
  (define steps 0)
  (define (bind!) (set! last-local (- last-local 1)) (list 'local last-local))
  (define (with-path x env facts use)
    (let* ((r (look x env facts #f)) (type (car r)) (term (cdr r)))
      (if (%path? term) (use type term)
          (let* ((v (bind!)) (r (use type v)))
            (cons (car r) (list 'let (cadr v) term (cdr r)))))))
  (define (expect want type term x)
    (unless (or (not want) (equal? want type)) (error "Type mismatch" 'expected want 'got type 'in x))
    (cons type term))
  (define (term-of x env facts want) (cdr (check x env facts want)))

  ;; Name the list operation of a direct call to the real primitive.
  (define (operation x)
    (match x
      [(cons 'call (cons i (cons name _)))
       (let ((p (assq name %list-ops)) (callee (list-ref callees i)))
         (and p (or (eq? (cdr p) #t) (eq? (cdr p) callee)) name))]
      [_ #f]))
  ;; `match` compares with equal? for the pattern '(). Return the list that
  ;; X tests for emptiness, or #f.
  (define (tested-empty x)
    (case (operation x)
      ((null?) (match x [(list _ _ _ _ a) a] [_ #f]))
      ((equal?) (match x [(list _ _ _ _ a (? %empty?)) a] [(list _ _ _ _ (? %empty?) a) a] [_ #f]))
      (else #f)))
  (define (tested-pair x)
    (and (eq? (operation x) 'pair?) (match x [(list _ _ _ _ a) a] [_ #f])))

  ;; Branch on whether X is empty. A path keeps its name in both branches,
  ;; so a later car of the same path finds the head bound here.
  (define (split x env facts empty nonempty)
    (with-path x env facts
      (lambda (type path)
        (match type
          [(list 'List _)
           (match (assoc path facts)
             [(cons _ (cons known _)) ((if (eq? known 'nil) empty nonempty) facts)]
             [_ (let* ((head (bind!)) (tail (bind!))
                       (a (empty (cons (cons path (list 'nil type)) facts)))
                       (b (nonempty (cons (cons path (list 'cons head tail)) facts))))
                  (cons (car a) (list 'case path (cadr head) (cadr tail) (cdr a) (cdr b))))])]
          [(list 'Tuple) (empty facts)]
          [(cons 'Tuple _) (nonempty facts)]
          [_ (error "Expected a list" type x)]))))

  (define (list-test? x)
    (match x
      [(list 'call _ 'not _ y) (list-test? y)]
      [(cons (or 'and 'or) ys) (any list-test? ys)]
      [_ (or (tested-empty x) (tested-pair x))]))
  (define (branch test env facts yes no)
    (match test
      [#t (yes facts)]
      [#f (no facts)]
      [(list (or 'and 'or) a) (branch a env facts yes no)]
      [_ (cond
           ;; Nested patterns test several lists. Each test informs the next.
           ((and (pair? test) (memq (car test) '(and or)) (list-test? test))
            (let ((more (lambda (facts) (branch (cons (car test) (cddr test)) env facts yes no))))
              (if (eq? (car test) 'and)
                  (branch (cadr test) env facts more no)
                  (branch (cadr test) env facts yes more))))
           ((tested-empty test) => (lambda (x) (split x env facts yes no)))
           ((tested-pair test) => (lambda (x) (split x env facts no yes)))
           (else
            (match test
              [(list 'call i 'not _ x) (if (eq? (list-ref callees i) not) (branch x env facts no yes) (error "Shadowed operator" 'not))]
              [_ (let* ((c (term-of test env facts 'Boolean)) (a (yes facts)) (b (no facts)))
                   (cons (car a) (list 'if c (cdr a) (cdr b))))])))]))

  (define (conditional test yes no env facts want)
    (let ((type want))
      (branch test env facts
        (lambda (facts) (let ((r (check yes env facts type))) (set! type (car r)) r))
        (lambda (facts) (let ((r (check no env facts type))) (set! type (car r)) r)))))

  (define (project op type path facts x)
    (match type
      [(list 'List t)
       (match (assoc path facts)
         [(cons _ (list 'cons head tail)) (if (eq? op 'car) (cons t head) (cons type tail))]
         [_ (error "List may be empty here" x)])]
      [(list 'Tuple t) (if (eq? op 'car) (cons t (list 'only path)) (cons '(Tuple) '(unit)))]
      [(cons 'Tuple (cons t ts)) (if (eq? op 'car) (cons t (list 'first path)) (cons (cons 'Tuple ts) (list 'rest path)))]
      [_ (error "Expected a list or tuple" type x)]))
  ;; Apply OPS, innermost first, to X.
  (define (project-all ops x env facts)
    (with-path x env facts
      (lambda (type path)
        (fold (lambda (op r) (project op (car r) (cdr r) facts x)) (cons type path) ops))))

  (define (call sig make args env facts want x)
    (match sig
      [(list vars params out)
       (let* ((flex (map (lambda (v) (cons (list 'var v) (list 'flex v))) vars))
              (params (map (lambda (t) (%substitute t flex)) params)) (out (%substitute out flex))
              (known (if want (%unify out want '()) '())) (done '()))
         (unless (= (length params) (length args)) (error "Wrong number of arguments" x))
         ;; A bare list gets its type from the other arguments.
         (define (visit late?)
           (for-each
             (lambda (param arg i)
               (when (eq? late? (or (%empty? arg) (eq? (operation arg) 'list)))
                 (let* ((t (%substitute param known)) (r (check arg env facts (and (%ground? t) t))))
                   (set! known (%unify param (car r) known))
                   (expect (%substitute param known) (car r) #f arg)
                   (set! done (cons (cons i (cdr r)) done)))))
             params args (iota (length args))))
         (visit #f) (visit #t)
         (expect want (%substitute out known)
                 (append make (map (lambda (i) (cdr (assv i done))) (iota (length args)))) x))]))

  ;; Return (type . term) for X, which must have type WANT unless that is #f.
  ;; Where a test has decided a list, CHECK gives what the test found, since
  ;; termination may depend on it. LOOK keeps the list's own path.
  (define (check x env facts want)
    (let ((r (look x env facts want))) (cons (car r) (%resolve (cdr r) facts))))
  (define (look x env facts want)
    (set! steps (+ steps 1))
    (when (> steps %largest-definition)
      (error "Too many combinations of nested patterns. Split this definition" names))
    (match x
      [(? exact-integer?) (expect want 'Integer x x)]
      [(? boolean?) (expect want 'Boolean x x)]
      [(? %empty?)
       (match want
         [(list 'List _) (cons want (list 'nil want))]
         [#f (error "Cannot infer the element type of this empty list")]
         [_ (error "Type mismatch" 'expected want 'got '(List _))])]
      [(list 'local id)
       (match (cdr (assv id env))
         ['self (error "A procedure is not a value here" self)]
         [(cons type term) (expect want type term x)])]
      [(list 'let bindings body)
       (let loop ((bs bindings) (inner env) (made '()))
         (match bs
           ['() (let ((r (check body inner facts want)))
                  (cons (car r) (fold (lambda (m k) (list 'let (car m) (cdr m) k)) (cdr r) made)))]
           [(cons (list id value) rest)
            (let ((r (look value env facts #f)))
              (if (%path? (cdr r))
                  (loop rest (cons (cons id r) inner) made)
                  (let ((v (bind!)))
                    (loop rest (cons (cons id (cons (car r) v)) inner) (cons (cons (cadr v) (cdr r)) made)))))]))]
      [(list 'if c yes no) (conditional c yes no env facts want)]
      [(list (or 'and 'or) a) (check a env facts (or want 'Boolean))]
      [(cons (and op (or 'and 'or)) (cons a rest))
       (expect want 'Boolean #f x)
       (let ((more (cons op rest)))
         ;; Only a test on a list tells the remaining operands anything.
         (if (list-test? a)
             (conditional a (if (eq? op 'and) more #t) (if (eq? op 'and) #f more) env facts 'Boolean)
             (cons 'Boolean (list op (term-of a env facts 'Boolean) (term-of more env facts 'Boolean)))))]
      [(cons 'call-local (cons id args))
       (unless (eq? 'self (cdr (assv id env))) (error "Only a direct recursive call is supported" x))
       (call (list '() types result) '(self) args env facts want x)]
      [(cons 'call (cons i (cons name (cons native? args))))
       (let ((callee (list-ref callees i)) (int (lambda (a) (term-of a env facts 'Integer))) (n (length args)))
         (define (arity ok?) (unless ok? (error "Wrong number of arguments" name n)))
         (cond
           ((or (tested-empty x) (tested-pair x)) (expect want 'Boolean #f x) (conditional x #t #f env facts 'Boolean))
           ((assq name %ops)
            => (lambda (p)
                 (unless (and native? (eq? callee (cdr p))) (error "Shadowed operator" name))
                 (cond ((eq? name 'not) (arity (= n 1))
                        (expect want 'Boolean (list 'not (term-of (car args) env facts 'Boolean)) x))
                       ((memq name %comparisons) (arity (>= n 2))
                        (expect want 'Boolean (cons 'compare (cons name (map int args))) x))
                       (else (arity (or (> n 0) (memq name '(+ *))))
                             (expect want 'Integer (cons 'arith (cons name (map int args))) x)))))
           ((operation x)
            => (lambda (op)
                 (case op
                   ((car cdr cadr cddr caddr)
                    (arity (= n 1))
                    (let ((p (project-all (cdr (assq op %projections)) (car args) env facts)))
                      (expect want (car p) (cdr p) x)))
                   ((null? pair?) (arity #f))
                   ((error)
                    (unless (match args [(list (list 'literal (? string?))) #t] [_ #f]) (error "Expected (error \"message\")" x))
                    (unless want (error "Cannot infer the type that error stands for here" x))
                    (cons want (list 'unreachable want)))
                   ((length)
                    (arity (= n 1))
                    (match (check (car args) env facts #f)
                      [(cons (list 'List _) term) (expect want 'Integer (list 'length term) x)]
                      [(cons type _) (error "Expected a list" type x)]))
                   ((cons)
                    (arity (= n 2))
                    (let* ((item (and want (match want [(list 'List t) t] [_ (error "Type mismatch" 'expected want 'got '(List _))])))
                           (a (check (car args) env facts item)) (type (list 'List (car a))))
                      (cons type (list 'cons (cdr a) (term-of (cadr args) env facts type)))))
                   ((list)
                    (match want
                      [(list 'List t) (cons want (fold-right (lambda (a k) (list 'cons (term-of a env facts t) k)) (list 'nil want) args))]
                      [(cons 'Tuple ts) (arity (= n (length ts)))
                       (cons want (cons 'tuple (map (lambda (a t) (term-of a env facts t)) args ts)))]
                      [#f (error "Cannot infer whether this is a List or a Tuple" x)]
                      [_ (error "Type mismatch" 'expected want 'got 'list)]))
                   ((equal?)
                    (arity (= n 2))
                    ;; A bare list takes its type from the other side.
                    (let* ((swap? (eq? (operation (car args)) 'list))
                           (a (check ((if swap? cadr car) args) env facts #f))
                           (b (check ((if swap? car cadr) args) env facts (car a))))
                      (expect want 'Boolean (list 'equal (cdr a) (cdr b)) x)))
                   (else (error "This match does not cover every value")))))
           ((let ((c (hash-table-ref/default %contracts callee #f))) (and c (%total? (%terms c)) (%terms c)))
            => (lambda (t)
                 (call (list (%total-variables t) (%total-types t) (%total-result t)) (list 'call callee) args env facts want x)))
           (else (error "Expected a supported primitive or a total procedure" name))))]
      [_ (error "Unsupported expression in a total definition" x)]))

  (unless (and (every symbol? names) (equal? names (delete-duplicates names))) (error "Duplicate or invalid parameter" names))
  (let* ((params (map (lambda (type i) (cons type (list 'local i))) types (iota (length types))))
         (plain (map cons (iota (length types)) params))
         (env (if self (cons (cons 0 'self) (map cons (iota (length types) 1) params)) plain)))
    (define (body facts) (check (cadr piece) env facts result))
    ;; Each piece numbers its callees on its own.
    (define (within other thunk)
      (let ((outer callees))
        (set! callees (caddr other))
        (let ((r (thunk))) (set! callees outer) r)))
    ;; What was given has to be in the term where the types or termination
    ;; depend on it. Elsewhere it would only be in the way of proofs.
    (cdr (if (and given (or measured? (within given (lambda () (list-test? (cadr given))))))
             (within given
               (lambda ()
                 (branch (cadr given) plain '()
                   (lambda (facts) (within piece (lambda () (body facts))))
                   (lambda (facts) (cons result (list 'unreachable result))))))
             (body '())))))

;; ----- Preconditions

(define (%requires proc) (%total-requires (%terms (hash-table-ref/default %contracts proc #f))))

(define (%both a b) (cond ((eq? a #t) b) ((eq? b #t) a) (else (list 'and a b))))
(define (%call-conditions term self)
  "Return a term that is true if each call TERM makes meets its precondition.
SELF is the procedure that TERM calls as itself, if it has one."
  (define (choose test yes no)
    (cond ((and (eq? yes #t) (eq? no #t)) #t)
          ((eq? no #t) (list 'or (list 'not test) yes))
          ((eq? yes #t) (list 'or test no))
          (else (list 'if test yes no))))
  (define (all xs) (fold-right (lambda (x k) (%both (visit x) k)) #t xs))
  (define (visit x)
    (match x
      [(list 'unreachable _) #f]
      [(list (or 'local 'nil) _) #t]
      [(list 'let i v body) (%both (visit v) (let ((b (visit body))) (if (eq? b #t) #t (list 'let i v b))))]
      [(list 'if c a b) (%both (visit c) (choose c (visit a) (visit b)))]
      [(list 'and a b) (%both (visit a) (choose a (visit b) #t))]
      [(list 'or a b) (%both (visit a) (choose a #t (visit b)))]
      [(list 'case s h t a b)
       (%both (visit s) (let ((a (visit a)) (b (visit b))) (if (and (eq? a #t) (eq? b #t)) #t (list 'case s h t a b))))]
      [(cons 'call (cons f args)) (%both (all args) (if (eq? (%requires f) #t) #t (cons 'meets (cons f args))))]
      [(cons 'self args) (%both (all args) (if self (cons 'meets (cons self args)) #t))]
      [(cons (or 'compare 'arith) (cons _ args)) (all args)]
      [(cons (or 'cons 'tuple 'first 'rest 'only 'length 'equal 'not) args) (all args)]
      [(or (? exact-integer?) (? boolean?) '(unit)) #t]))
  (visit term))

(define (%evaluate term args self)
  "Return the value of TERM for ARGS, where it calls SELF as itself."
  (define (value x env)
    (define (v x) (value x env))
    (match x
      [(list 'local i) (cdr (assv i env))]
      [(or '(unit) (list 'nil _)) '()]
      [(list 'let i a body) (value body (cons (cons i (v a)) env))]
      [(list 'if c a b) (if (v c) (v a) (v b))]
      [(list 'and a b) (and (v a) (v b))]
      [(list 'or a b) (or (v a) (v b))]
      [(list 'not a) (not (v a))]
      [(list 'case s h t a b)
       (let ((s (v s))) (if (null? s) (v a) (value b (cons (cons h (car s)) (cons (cons t (cdr s)) env)))))]
      [(list 'cons a b) (cons (v a) (v b))]
      [(cons 'tuple xs) (map v xs)]
      [(list (or 'first 'only) a) (car (v a))]
      [(list 'rest a) (cdr (v a))]
      [(list 'length a) (length (v a))]
      [(list 'equal a b) (equal? (v a) (v b))]
      [(cons (or 'compare 'arith) (cons op xs)) (apply (cdr (assq op %ops)) (map v xs))]
      [(cons 'call (cons f xs)) (apply f (map v xs))]
      [(cons 'self xs) (apply self (map v xs))]
      [(cons 'meets (cons f xs)) (apply (%total-admits? (%terms (hash-table-ref/default %contracts f #f))) (map v xs))]
      [(or (? exact-integer?) (? boolean?)) x]))
  (value term (map cons (iota (length args)) args)))

;; ----- Definitions

;; Pairs are mutable. Keep the types that were checked, not the caller's.
(define (%own-type t variables) (%type (%copy t) variables))
(define (%add-total proc getter name params variables types result code measure requires lemmas)
  (let* ((types (map (lambda (t) (%own-type t variables)) types)) (result (%own-type result variables))
         (body (%elaborate code params types name result #:given requires #:measured (and measure #t)))
         (smaller (and measure (%elaborate measure params types #f 'Integer #:given requires)))
         (needs (if requires (%elaborate requires params types #f 'Boolean) #t))
         (own? (not (eq? needs #t)))
         (made (%call-conditions (if smaller (list 'tuple body smaller) body) (and own? proc)))
         (met (cons 'meets (cons proc (map (lambda (i) (list 'local i)) (iota (length types))))))
         ;; The precondition itself has to make sense for all arguments.
         (conditions (%both (%call-conditions needs #f)
                            (if (and own? (not (eq? made #t))) (list 'or (list 'not met) made) made))))
    (when (and measure (not (%calls-itself? body))) (error "Only recursion needs a #:measure" name))
    (when (and (pair? lemmas) (eq? conditions #t)) (error "Only calls with a precondition need #:use" name))
    (%check-lemmas name lemmas)
    (%register proc getter
      (%declaration name params
        (%total variables types result body smaller needs (and own? (car requires)) lemmas conditions)
        #f))))
(define (%check-lemmas name lemmas)
  (for-each (lambda (l)
              (let ((c (hash-table-ref/default %contracts l #f)))
                (unless (and c (%theorem? (%terms c))) (error "Expected a theorem" name l))))
            lemmas))
(define (%calls-itself? term)
  (and (pair? term) (or (eq? (car term) 'self) (any %calls-itself? (filter pair? term)))))

(define (%add-theorem proc getter name params variables caller-types code hint lemmas)
  (define types (map (lambda (t) (%own-type t variables)) caller-types))
  (define statement (%elaborate code params types #f 'Boolean))
  (%check-lemmas name lemmas)
  (let ((parameter (lambda (x) (or (list-index (lambda (p) (eq? p x)) params) (error "Unknown parameter in proof hint" name x)))))
    (%register proc getter
      (%declaration name params
        (%theorem variables types statement
          (match hint
            [#f #f]
            [(list 'induction x)
             (let ((i (parameter x)))
               (match (list-ref types i) [(list 'List _) (list 'induction i)] [_ (error "Induction needs a list" name x)]))]
            [(cons 'recursion (cons f xs))
             (let ((c (hash-table-ref/default %contracts f #f)))
               (unless (and c (%total? (%terms c)) (= (length xs) (length (contract-parameters c))))
                 (error "Expected a call to a total procedure" name f)))
             (cons 'recursion (cons f (map parameter xs)))]
            [_ (error "Expected (induction xs) or (recursion f x ...)" name hint)])
          lemmas (%call-conditions statement #f))
        #f))))

(define-syntax-shape define-total
  (_ (name (x type) ...) result doc (optional #:forall (a ...)) (optional #:requires p)
     (optional #:measure m) (optional #:use (lemma ...)) body)
  (define name doc)
  (bind (a ...) type result)
  (bind (x ...) p m body))
(define-syntax define-total
  (syntax-rules ()
    "Define a procedure that the prover can reason about.
Write (define-total (name (x type) ...) result-type doc body). BODY uses
integers, booleans, lists, tuples, if, let, match, and, or, equal?, length
and calls to total procedures, including NAME. (error \"message\") marks a
case that the prover must show to be impossible. Options go before BODY:
#:forall (A ...) declares type variables, and #:measure gives an integer
that recursive calls decrease while it is positive. #:requires gives a
condition on the arguments. BODY may rely on it, and the prover checks it
for each call, using the theorems that the caller names with #:use
(theorem ...). Running NAME does not check it."
    ((_ head result doc . rest) (%define-total head result doc #f () () #f . rest))))
;; #f and () stand for options that were not given.
(define-syntax %define-total
  (syntax-rules ()
    ((_ head result doc #f m p ls #:forall x . rest) (%define-total head result doc x m p ls . rest))
    ((_ head result doc vars () p ls #:measure x . rest) (%define-total head result doc vars (x) p ls . rest))
    ((_ head result doc vars m () ls #:requires x . rest) (%define-total head result doc vars m (x) ls . rest))
    ((_ head result doc vars m p #f #:use x . rest) (%define-total head result doc vars m p x . rest))
    ((_ head result doc #f m p ls body) (%define-total head result doc () m p ls body))
    ((_ head result doc vars m p #f body) (%define-total head result doc vars m p () body))
    ((_ (name (x type) ...) result doc (a ...) measure requires (lemma ...) body)
     (define name
       (let ((code (%closed-code %part (name x ...) doc body)) (get (lambda () name))
             (smaller (%optional-code (x ...) measure)) (given (%optional-code (x ...) requires))
             (types (let ((a (list 'var 'a)) ...) (list result type ...))))
         (%add-total (car code) get 'name '(x ...) '(a ...) (cdr types) (car types) code smaller given (list lemma ...)))))
    ((_ head result doc vars m p ls option x . rest) (error "define-total: Unknown or repeated option" 'option 'head))))
(define-syntax %optional-code
  (syntax-rules ()
    ((_ params ()) #f)
    ((_ params (x)) (%closed-code %part params x))))

(define-syntax-shape define-theorem
  (_ (name (x type) ...) doc (optional #:forall (a ...))
     (optional #:by ('recursion followed target ...)) (optional #:by ('induction target ...))
     (optional #:use (lemma ...)) statement)
  (define name doc)
  (bind (a ...) type)
  (bind (x ...) target statement))
(define-syntax define-theorem
  (syntax-rules ()
    "Define a predicate and claim that it holds for every argument.
Write (define-theorem (name (x type) ...) doc statement). Options go
before STATEMENT: #:forall (A ...) declares type variables.
#:by (induction xs) proves it by induction on the list XS, and
#:by (recursion f x ...) follows the recursive calls of (f x ...).
#:use (theorem ...) names earlier theorems the proof may use."
    ((_ head doc . rest) (%define-theorem head doc #f () #f . rest))))
(define-syntax %define-theorem
  (syntax-rules (recursion)
    ((_ head doc #f by ls #:forall x . rest) (%define-theorem head doc x by ls . rest))
    ((_ head doc vars () ls #:by (recursion f . xs) . rest)
     (%define-theorem head doc vars ((cons 'recursion (cons f 'xs))) ls . rest))
    ((_ head doc vars () ls #:by hint . rest) (%define-theorem head doc vars ('hint) ls . rest))
    ((_ head doc vars by #f #:use x . rest) (%define-theorem head doc vars by x . rest))
    ((_ head doc #f by ls statement) (%define-theorem head doc () by ls statement))
    ((_ head doc vars by #f statement) (%define-theorem head doc vars by () statement))
    ((_ (name (x type) ...) doc (a ...) (hint ...) (lemma ...) statement)
     (define name
       (let ((code (%closed-code %part (x ...) statement)) (by (or hint ... #f)) (uses (list lemma ...)) (get (lambda () name))
             (types (let ((a (list 'var 'a)) ...) (list type ...))))
         (unless (string? 'doc) (error "Expected a literal docstring" 'name))
         (let ((run (car code)))
           (define (name x ...) doc (run x ...))
           (%add-theorem name get 'name '(x ...) '(a ...) types code by uses)))))
    ((_ head doc vars by ls option x . rest) (error "define-theorem: Unknown or repeated option" 'option 'head))))

;; ----- Running definitions on inputs of their declared types

(define (%each-arguments types size k)
  "Call K on every list of arguments of TYPES up to SIZE, from 1 to 5."
  (define (each type k)
    (match type
      ['Boolean (k #f) (k #t)]
      [(list 'List t)
       (let grow ((n (quotient (+ size 1) 2)) (tail '()))
         (k tail)
         (when (positive? n) (each t (lambda (x) (grow (- n 1) (cons x tail))))))]
      [(cons 'Tuple ts) (%each-arguments ts size k)]
      [_ (for-each k (take '(0 1 2 -1 3) (min 5 (+ size 1))))]))
  (if (null? types) (k '())
      (each (car types) (lambda (x) (%each-arguments (cdr types) size (lambda (xs) (k (cons x xs))))))))

(define (%argument-samples types extra)
  "Return a procedure that returns new arguments of TYPES on each call.
All of them vary from one call to the next. The sequence is fixed. A third
of the integers come from the list EXTRA."
  (define state 1)
  (define (below n)
    (set! state (modulo (+ (* state 1103515245) 12345) 2147483648))
    (quotient (* n state) 2147483648))
  (define (value type)
    (match type
      ['Boolean (= 0 (below 2))]
      [(list 'List t) (map (lambda (_) (value t)) (iota (below 5)))]
      [(cons 'Tuple ts) (map value ts)]
      [_ (if (and (pair? extra) (= 0 (below 3))) (list-ref extra (below (length extra))) (- (below 9) 2))]))
  (lambda () (map value types)))

(define (%near-literals term)
  "Return each integer in TERM and the procedures it calls, +/- 1.
Without them, samples would rarely reach a branch on a large constant."
  (define seen '())
  (define found '())
  (define (visit x)
    (match x
      [(? exact-integer? n) (set! found (append (list (- n 1) n (+ n 1)) found))]
      [(list (or 'local 'nil 'unreachable) _) #f]
      [(list 'let _ value body) (visit value) (visit body)]
      [(list 'case tested _ _ empty nonempty) (for-each visit (list tested empty nonempty))]
      [(cons 'call (cons f args))
       (for-each visit args)
       (unless (memq f seen)
         (set! seen (cons f seen))
         (visit (%total-body (%terms (hash-table-ref/default %contracts f #f))))
         (visit (%requires f)))]
      [(cons (or 'compare 'arith) (cons _ args)) (for-each visit args)]
      [(cons _ args) (for-each visit args)]
      [_ #f]))
  (visit term)
  (delete-duplicates found))

;; Terminating is not the same as terminating soon.
(define (%time-limit milliseconds thunk)
  "Return the value of THUNK, or #f if it takes over MILLISECONDS."
  (define expired #f)
  (let* ((task (spawn thunk))
         (watch (spawn (lambda () (sleep milliseconds) (set! expired #t) (task-kill task)))))
    (dynamic-wind
      (lambda () #f)
      (lambda () (guard (e (expired #f)) (task-join task)))
      (lambda () (task-kill watch) (task-kill task)))))

(define (%run proc args)
  "Return the result of PROC on ARGS in a list, or #f if the stack ran out.
Any other error would contradict the type checker, so let it through."
  (guard (e ((and (error-object? e) (string-prefix? "stack overflow" (error-object-message e))) #f))
    (list (apply proc args))))

(define (sample-runs proc)
  "Run total PROC on up to 40 samples, for at most two seconds.
Return a list of pairs of arguments and result. Leave out slow runs and
arguments that do not meet its precondition."
  (let* ((c (hash-table-ref/default %contracts proc #f)) (t (and c (%terms c))) (runs '()))
    (unless (%total? t) (error "Expected a total procedure" proc))
    (let ((sample (%argument-samples (%total-types t) (%near-literals (list 'and (%total-body t) (%total-requires t)))))
          (admits? (%total-admits? t)))
      (%time-limit 2000
        (lambda ()
          ;; Few samples may meet a precondition.
          (let loop ((left (if (null? (%total-types t)) 1 40)) (tries (if admits? 4000 40)))
            (when (and (positive? left) (positive? tries))
              (let ((args (sample)))
                (if (and admits? (not (equal? (%run admits? args) '(#t))))
                    (loop left (- tries 1))
                    (let* ((start (current-jiffy)) (result (%run proc args)))
                      (when (and result (< (- (current-jiffy) start) (quotient (jiffies-per-second) 50)))
                        (set! runs (cons (cons args (car result)) runs)))
                      (loop (- left 1) (- tries 1))))))))))
    (delete-duplicates runs)))

(define (find-failure proc)
  "Search for arguments that show an error in theorem or total PROC.
Return (false . ARGUMENTS) if a theorem is false for them. Return
(calls . ARGUMENTS) if PROC accepts them but breaks the precondition of a
call or reaches an `error`, itself or in a procedure it calls. Try all
small arguments first, then a fixed sequence of larger ones, for at most
five seconds. So #f proves nothing."
  (let* ((c (hash-table-ref/default %contracts proc #f)) (t (and c (%terms c))) (theorem? (%theorem? t)))
    (unless (or theorem? (%total? t)) (error "Expected a theorem or total procedure" proc))
    (define types (if theorem? (%theorem-types t) (%total-types t)))
    (define conditions (if theorem? (%theorem-conditions t) (%total-conditions t)))
    ;; A procedure that is called may have the fault. The types rule out
    ;; other errors.
    (define (failure args)
      (guard (e (#t (cons 'calls args))) (checked args)))
    (define (checked args)
      (cond ((and (not (eq? conditions #t))
                  (equal? (%run (lambda args (%evaluate conditions args proc)) args) '(#f)))
             (cons 'calls args))
            ((and theorem? (equal? (%run proc args) '(#f))) (cons 'false args))
            (else #f)))
    (define (search return)
      (define (try args) (let ((f (failure args))) (when f (return f))))
      (for-each
        (lambda (size)
          (call/cc
            (lambda (next)
              (let ((left 20000))
                (%each-arguments types size
                  (lambda (args)
                    (when (zero? left) (next #f))
                    (set! left (- left 1))
                    (try args)))))))
        '(1 2 3))
      (let ((sample (%argument-samples types (%near-literals (if theorem? (%theorem-body t) (list 'and (%total-body t) (%total-requires t)))))))
        (do ((i 0 (+ i 1))) ((= i 20000) #f) (try (sample)))))
    (and (or theorem? (not (eq? conditions #t)))
         (%time-limit 5000
           (lambda ()
             (if (null? types) (failure '()) (call/cc search)))))))

(define (find-counterexample proc)
  "Return arguments for which theorem PROC is false, or #f.
Also return those with which a theorem or a total procedure breaks the
precondition of a call, as `find-failure` does. #f proves nothing."
  (let ((f (find-failure proc))) (and f (cdr f))))
