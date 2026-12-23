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

(define-record-type total-terms
  (%total variables types result body measure)
  %total?
  (variables %total-variables) (types %total-types) (result %total-result)
  (body %total-body) (measure %total-measure))
(define-record-type theorem-terms
  (%theorem variables types body hint lemmas)
  %theorem?
  (variables %theorem-variables) (types %theorem-types)
  (body %theorem-body) (hint %theorem-hint) (lemmas %theorem-lemmas))

(define (contract-theory c)
  "Return the typed terms of total procedure or theorem C as a list.
A total gives (variables types result body measure), a theorem gives
(variables types statement hint lemmas). Terms call procedure values."
  (let ((t (%terms c)))
    (%copy
      (if (%total? t)
          (list (%total-variables t) (%total-types t) (%total-result t) (%total-body t) (%total-measure t))
          (list (%theorem-variables t) (%theorem-types t) (%theorem-body t) (%theorem-hint t) (%theorem-lemmas t))))))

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
;; (cons a b), (tuple a ...), (first t), (rest t), (equal a b), (unit), (length a),
;; (compare op a ...), (arith op a ...), (not a), (and a b), (or a b),
;; (call procedure a ...) and (self a ...). Parameters are numbered from
;; 0 and other bindings from -1 downwards.
;;
;; car and cdr have no value on the empty list. They are accepted only
;; where a test on the same list has excluded it. FACTS maps each list that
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
    (list . ,list) (null? . ,null?) (pair? . ,pair?) (equal? . ,equal?) (length . ,length) (%match-error . #t)))

(define (%path? term)
  (match term [(or '(unit) (list 'local _)) #t] [(list (or 'first 'rest) t) (%path? t)] [_ #f]))
(define (%empty? x) (equal? x '(literal ())))
(define (%resolve term facts)
  (cond ((and (%path? term) (assoc term facts))
         => (lambda (fact) (match (cdr fact)
                             [(list 'cons a b) (list 'cons (%resolve a facts) (%resolve b facts))]
                             [empty empty])))
        (else term)))
;; Every nested pattern repeats the branch for values it does not match.
(define %largest-definition 4000)

(define (%elaborate piece names types self result)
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
      [(list 'Tuple t) (if (eq? op 'car) (cons t path) (cons '(Tuple) '(unit)))]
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
  (let ((params (map (lambda (type i) (cons type (list 'local i))) types (iota (length types)))))
    (cdr (check (cadr piece)
                (if self
                    (cons (cons 0 'self) (map cons (iota (length types) 1) params))
                    (map cons (iota (length types)) params))
                '() result))))

;; ----- Definitions

;; Pairs are mutable. Keep the types that were checked, not the caller's.
(define (%own-type t variables) (%type (%copy t) variables))
(define (%add-total proc getter name params variables types result code measure)
  (let ((types (map (lambda (t) (%own-type t variables)) types)) (result (%own-type result variables)))
    (%register proc getter
      (%declaration name params
        (let ((body (%elaborate code params types name result)))
          (when (and measure (not (%calls-itself? body))) (error "Only recursion needs a #:measure" name))
          (%total variables types result body (and measure (%elaborate measure params types #f 'Integer))))
        #f))))
(define (%calls-itself? term)
  (and (pair? term) (or (eq? (car term) 'self) (any %calls-itself? (filter pair? term)))))

(define (%add-theorem proc getter name params variables caller-types code hint lemmas)
  (define types (map (lambda (t) (%own-type t variables)) caller-types))
  (for-each (lambda (l)
              (let ((c (hash-table-ref/default %contracts l #f)))
                (unless (and c (%theorem? (%terms c))) (error "Expected a theorem" name l))))
            lemmas)
  (let ((parameter (lambda (x) (or (list-index (lambda (p) (eq? p x)) params) (error "Unknown parameter in proof hint" name x)))))
    (%register proc getter
      (%declaration name params
        (%theorem variables types (%elaborate code params types #f 'Boolean)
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
          lemmas)
        #f))))

(define-syntax-shape define-total
  (_ (name (x type) ...) result doc (optional #:forall (a ...)) (optional #:measure m) body)
  (define name doc)
  (bind (a ...) type result)
  (bind (x ...) m body))
(define-syntax define-total
  (syntax-rules ()
    "Define a procedure that the prover can reason about.
Write (define-total (name (x type) ...) result-type doc body). BODY uses
integers, booleans, lists, tuples, if, let, match, and, or, equal?, length
and calls to total procedures, including NAME. Options go before BODY:
#:forall (A ...) declares type variables, and #:measure gives an integer
that recursive calls decrease while it is positive."
    ((_ (name (x type) ...) result doc #:forall vars #:measure m body)
     (%define-total (name (x type) ...) result doc vars (%closed-code %part (x ...) m) body))
    ((_ (name (x type) ...) result doc #:forall vars body)
     (%define-total (name (x type) ...) result doc vars #f body))
    ((_ (name (x type) ...) result doc #:measure m body)
     (%define-total (name (x type) ...) result doc () (%closed-code %part (x ...) m) body))
    ((_ (name (x type) ...) result doc body)
     (%define-total (name (x type) ...) result doc () #f body))))
(define-syntax %define-total
  (syntax-rules ()
    ((_ (name (x type) ...) result doc (a ...) measure body)
     (define name
       (let ((code (%closed-code %part (name x ...) doc body)) (smaller measure) (get (lambda () name))
             (types (let ((a (list 'var 'a)) ...) (list result type ...))))
         (%add-total (car code) get 'name '(x ...) '(a ...) (cdr types) (car types) code smaller))))))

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
before STATEMENT, in this order: #:forall (A ...) declares type variables.
#:by (induction xs) proves it by induction on the list XS, and
#:by (recursion f x ...) follows the recursive calls of (f x ...).
#:use (theorem ...) names earlier theorems the proof may use."
    ((_ head doc #:forall vars . rest) (%define-theorem head doc vars . rest))
    ((_ head doc . rest) (%define-theorem head doc () . rest))))
(define-syntax %define-theorem
  (syntax-rules (recursion)
    ((_ head doc vars #:by (recursion f . xs) . rest) (%theorem-uses head doc vars (cons 'recursion (cons f 'xs)) . rest))
    ((_ head doc vars #:by hint . rest) (%theorem-uses head doc vars 'hint . rest))
    ((_ head doc vars . rest) (%theorem-uses head doc vars #f . rest))))
(define-syntax %theorem-uses
  (syntax-rules ()
    ((_ head doc vars hint #:use (lemma ...) statement) (%finish-theorem head doc vars hint (list lemma ...) statement))
    ((_ head doc vars hint statement) (%finish-theorem head doc vars hint '() statement))))
(define-syntax %finish-theorem
  (syntax-rules ()
    ((_ (name (x type) ...) doc (a ...) hint lemmas statement)
     (define name
       (let ((code (%closed-code %part (x ...) statement)) (by hint) (uses lemmas) (get (lambda () name))
             (types (let ((a (list 'var 'a)) ...) (list type ...))))
         (unless (string? 'doc) (error "Expected a literal docstring" 'name))
         (let ((run (car code)))
           (define (name x ...) doc (run x ...))
           (%add-theorem name get 'name '(x ...) '(a ...) types code by uses)))))))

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
      [(list (or 'local 'nil) _) #f]
      [(list 'let _ value body) (visit value) (visit body)]
      [(list 'case tested _ _ empty nonempty) (for-each visit (list tested empty nonempty))]
      [(cons 'call (cons f args))
       (for-each visit args)
       (unless (memq f seen)
         (set! seen (cons f seen))
         (visit (%total-body (%terms (hash-table-ref/default %contracts f #f)))))]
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
Return a list of pairs of arguments and result. Leave out slow runs."
  (let* ((c (hash-table-ref/default %contracts proc #f)) (t (and c (%terms c))) (runs '()))
    (unless (%total? t) (error "Expected a total procedure" proc))
    (let ((sample (%argument-samples (%total-types t) (%near-literals (%total-body t)))))
      (%time-limit 2000
        (lambda ()
          (do ((i (if (null? (%total-types t)) 1 40) (- i 1))) ((zero? i))
            (let* ((args (sample)) (start (current-jiffy)) (result (%run proc args)))
              (when (and result (< (- (current-jiffy) start) (quotient (jiffies-per-second) 50)))
                (set! runs (cons (cons args (car result)) runs))))))))
    (delete-duplicates runs)))

(define (find-counterexample theorem)
  "Return arguments for which THEOREM is false, or #f if none were found.
Try all small arguments first, then a fixed sequence of larger ones, for at
most five seconds. So #f does not establish the theorem."
  (let* ((c (hash-table-ref/default %contracts theorem #f)) (t (and c (%terms c))))
    (unless (%theorem? t) (error "Expected a theorem" theorem))
    (define types (%theorem-types t))
    (define (search return)
      (define (try args) (when (equal? (%run theorem args) '(#f)) (return args)))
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
      (let ((sample (%argument-samples types (%near-literals (%theorem-body t)))))
        (do ((i 0 (+ i 1))) ((= i 20000) #f) (try (sample)))))
    (%time-limit 5000
      (lambda ()
        (if (null? types) (and (equal? (%run theorem '()) '(#f)) '()) (call/cc search))))))
