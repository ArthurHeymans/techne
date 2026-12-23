;;; Tell tools what the operands of a macro mean. The language server does
;;; not expand macros, since it must not run code. It reads these instead.
(define-library (techne syntax-shape)
  (export define-syntax-shape)
  (import (techne))
  (begin
    (define-syntax define-syntax-shape
      (syntax-rules ()
        "Declare what the operands of the macro NAME mean, for tools.
It does nothing at run time. Write
(define-syntax-shape NAME (_ OPERAND ...) CLAUSE ...) in the file that
defines the macro. OPERAND is a pattern as in `syntax-rules`, with
two additions. 'WORD matches that symbol, and (optional OPERAND ...)
matches all of its operands or none. The first pattern that fits an
operand takes it, unless too few would be left for those that are not
optional. Neighbouring optional groups that start with a keyword may
come in any order. Each variable is code unless a CLAUSE says otherwise:
(define VAR [DOC])        VAR is defined, with the docstring DOC
(bind (VAR ...) FORM ...) each VAR is a local that the FORMs can use
(ignore VAR ...)          VAR is neither, such as a quoted type
A VAR that starts a list is defined as a procedure called that way. In
a repeated operand, a FORM sees only what binds in the same repeat. A
variable may be followed by ... in a CLAUSE as in the pattern."
        ((_ name pattern clause ...) (begin))))))
