;;; A protocol checks a literal path, not ownership of its input. Keep raw
;;; resources and handlers private. Only #:suspend generates callback code.
;;;
;;; (define-protocol output (closed)
;;;   (writing (#:write (text) writing append-text)
;;;            (#:close () closed finish)))
;;; (output port (#:write "hello") #:close)  => (finish (append-text port "hello"))
;;; (output port (#:write "hello") #:suspend) returns a handle in 'writing.
;;; (advance! handle #:close) returns a result in 'closed, even if the value
;;; returned by finish is itself a handle.

(define-record-type <handle>
  (handle state slot)
  protocol-handle?
  (state handle-state)
  (slot handle-slot))

(define-record-type <result>
  (result state value)
  protocol-result?
  (state result-state)
  (value protocol-value))

(define (protocol-state step)
  "Return the state at which STEP suspended or finished."
  (if (protocol-result? step) (result-state step) (handle-state step)))

(define (advance! h event . args)
  "Send EVENT with ARGS to H, returning a new handle or a tagged result.
Only a matching event consumes H. A handler failure does not revive it."
  (unless (protocol-handle? h) (error "expected a protocol handle" h))
  (let* ((slot (handle-slot h)) (dispatch (unbox slot)))
    (unless dispatch (error "protocol handle already consumed" (handle-state h)))
    (dispatch slot dispatch event args)))

;; The argument names describe arity. Never splice them as bindings: an
;; argument called `write` must not shadow a handler with the same name.
;; A compound argument can assign a local that a primitive would otherwise
;; read directly from its register. In that case snapshot all inputs in
;; order. With only literals or names, keep the direct call unchanged.
(define-syntax %checked-call
  (syntax-rules ()
    ((_ () () #f path) path)
    ((_ () () #t (walk to (action . inputs) . rest))
     (walk to (%stage-inputs inputs (action)) . rest))
    ((_ (_ . names) ((_ . _) . args) _ path) (%checked-call names args #t path))
    ((_ (_ . names) (_ . args) stage? path) (%checked-call names args stage? path))))

(define-syntax %stage-inputs
  (syntax-rules ()
    ((_ () call) call)
    ((_ (expr . rest) (action actual ...))
     (let ((once expr)) (%stage-inputs rest (action actual ... once))))))

;; Make the same number of fresh names for the dynamic argument pattern.
;; Claim after matching but before user code: another task may have read
;; the same dispatch. The box stops retaining the closure on consumption.
(define-syntax %claim
  (syntax-rules ()
    ((_ (name . names) (actual ...) . context)
     (%claim names (actual ... fresh) . context))
    ((_ () (actual ...) args slot expected state next to action value key)
     (match args
       ((actual ...)
        (unless (box-cas! slot expected #f)
          (error "protocol handle already consumed" state))
        (next 'to (action value actual ...)))
       (_ (error "invalid protocol transition: wrong arguments" state key))))))

(define-syntax %resume
  (syntax-rules ()
    ((_ current input (final ...) (state (event (arg ...) to action) ...) ...)
     (let next ((s 'current) (value input))
       (case s
         ((final ...) (result s value))
         ((state)
          (handle s
            (box (lambda (slot expected key args)
                   (match key
                     (event (%claim (arg ...) () args slot expected s next to action value key)) ...
                     (_ (error "invalid protocol transition" s key))))))) ...)))))

;; Fail during expansion before installing the path, even in a live REPL.
;; Techne has no syntax-error form; an unmatched rule reports its input.
(define-syntax %invalid-protocol (syntax-rules () ((_) #f)))
(define-syntax %distinct
  (syntax-rules ()
    ((_ literals) #t)
    ((_ literals first rest ...)
     (begin
       (let-syntax ((different (syntax-rules literals
                                 ((_ first) (%invalid-protocol "duplicate" first))
                                 ((_ _) #t))))
         (different rest) ... #t)
       (%distinct literals rest ...)))))

;; Compound patterns can bind arbitrary input instead of matching an event.
(define-syntax %event
  (syntax-rules ()
    ((_ (head . tail)) (%invalid-protocol "expected keyword" (head . tail)))
    ((_ ()) (%invalid-protocol "expected keyword" ()))
    ((_ #(x ...)) (%invalid-protocol "expected keyword" #(x ...)))
    ((_ key) #t)))

(define-syntax %events
  (syntax-rules ()
    ((_ first other ...)
     (begin
       (%event first) (%event other) ...
       ;; A bare identifier acts as a wildcard and matches #:suspend too.
       (%distinct () first other ... #:suspend)))))

(define-syntax define-protocol
  (syntax-rules ()
    "Define PATH with terminal states and one clause per active state.
(define-protocol PATH (FINAL ...) (STATE (#:event (ARG ...) TO ACTION) ...) ...)
The first state is initial. Give states distinct names and at least one FINAL.
Use literal keywords or strings for events. ARG names only specify arity.
(PATH input (#:event arg ...) #:finish) returns the last action's value.
Each ACTION receives the previous value followed by the event arguments.
Calls expand directly. A syntax action must evaluate all inputs exactly once,
unconditionally and left to right. Name handlers that contain ellipses.
End with #:suspend instead to get a one-shot handle for `advance!`.
Only the handle is consumed, not the underlying input."
    ((_ path (end final ...) (initial edge edges ...) states ...)
     (%protocol path initial (end final ...) (initial edge edges ...) states ...))))

(define-syntax %protocol
  (syntax-rules ()
    ((_ path initial (final ...) (state (event (arg ...) to action) ...) ...)
     (begin
       (%distinct (state ... final ...) state ... final ...)
       (%events event ...) ...
       (let-syntax ((known-state (syntax-rules (state ... final ...)
                                   ((_ state) #t) ... ((_ final) #t) ...)))
         (known-state to) ... ...)
       (define-syntax path
         (syntax-rules ()
           ((_ input . steps)
            (letrec-syntax
                ((walk (syntax-rules (state ... final ...)
                         ((_ final value) value) ...
                         ((_ state value #:suspend) (pause state value)) ...
                         ((_ state value event . rest) (walk state value (event) . rest)) ... ...
                         ((_ state value (event . args) . rest)
                          (%checked-call (arg ...) args #f (walk to (action value . args) . rest))) ... ...))
                 (pause (syntax-rules ()
                          ((_ here value)
                           (%resume here value (final ...) (state (event (arg ...) to action) ...) ...)))))
              (walk initial input . steps)))))))))
