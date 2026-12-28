//! S-expressions to register bytecode.
//!
//! Front end: expands macros, desugars derived forms, resolves lexical scope
//! (hygienically, see `expand`) and records which variables are captured by
//! inner closures and which are assigned. Variables that are both live in
//! boxes; everything else lives directly in registers. A named `let` whose name
//! is only used in tail calls compiles to a loop.
//!
//! Back end: one pass per function with stack-discipline register allocation.
//! Calls to never-redefined builtins with fixed arity become inline
//! instructions (`car`, `+`, `<`, ...), and comparisons in `if` tests fuse with
//! the branch. Every instruction records the source position of the enclosing
//! call for error messages.

use std::{borrow::Cow, cell::Cell, collections::VecDeque, rc::Rc};

use rustc_hash::FxHashMap;

use crate::{
    code::{CapSrc, Code, InlineMap, InlineScope, InlineSite, Op, Reg},
    expand::Macro,
    heap::{Kind, is_kind},
    reader::{self, NO_POS, Pos, Sexp, intern, make_alias, special_form, strip, strip_sexp, symbol_name},
    value::Value,
    vm::{Error, GlobalBinding, ROOT_MODULE, Vm, meter::Meter},
};

mod optimize;
mod reflect;

type VarId = usize;
type FnId = usize;
type LoopId = usize;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Prim {
    Add,
    Sub,
    Mul,
    Quo,
    Rem,
    Mod,
    Lt,
    Gt,
    Le,
    Ge,
    NumEq,
    Car,
    Cdr,
    Cons,
    NullP,
    PairP,
    Not,
    EqP,
    VRef,
    VSet,
}

fn prim(name: &str, nargs: usize) -> Option<Prim> {
    use Prim::*;
    Some(match (name, nargs) {
        ("+", 2) => Add,
        ("-", 2) => Sub,
        ("*", 2) => Mul,
        ("quotient", 2) => Quo,
        ("remainder", 2) => Rem,
        ("modulo", 2) => Mod,
        ("<", 2) => Lt,
        (">", 2) => Gt,
        ("<=", 2) => Le,
        (">=", 2) => Ge,
        ("=", 2) => NumEq,
        ("car", 1) => Car,
        ("cdr", 1) => Cdr,
        ("cons", 2) => Cons,
        ("null?", 1) => NullP,
        ("pair?", 1) => PairP,
        ("not", 1) => Not,
        ("eq?", 2) => EqP,
        ("vector-ref", 2) => VRef,
        ("vector-set!", 3) => VSet,
        _ => return None,
    })
}

pub const SPECIAL_FORMS: &[&str] = &[
    "quote",
    "quasiquote",
    "unquote",
    "unquote-splicing",
    "if",
    "define",
    "set!",
    "lambda",
    "begin",
    "let",
    "let*",
    "letrec",
    "letrec*",
    "cond",
    "case",
    "when",
    "unless",
    "and",
    "or",
    "define-syntax",
    "let-syntax",
    "letrec-syntax",
    "define-record-type",
    "guard",
    "require",
    "provide",
    "define-library",
    "import",
    "include",
    "include-ci",
    "cond-expand",
    "match",
    "%with-escape",
    "%return-continuation",
    "%binding-identity",
    "%define-local",
    "%closed-code",
    "%live-code",
    "syntax-error",
];

/// How each special form, and `syntax-rules`, is written, and its
/// documentation: what `help` and the editor's help show for it.
pub const SPECIAL_FORM_DOCS: &[(&str, &str, &str)] = &[
    ("quote", "(quote datum)", "Return DATUM itself, unevaluated; 'DATUM is short for it."),
    (
        "quasiquote",
        "(quasiquote template)",
        "Return TEMPLATE, unevaluated except where it says `unquote`.\nA backquote before TEMPLATE is short for it; ,X and ,@X in it are\n`unquote` and `unquote-splicing`.",
    ),
    ("unquote", "(unquote expression)", "Put the value of EXPRESSION in a `quasiquote` template.\n,EXPRESSION is short for it."),
    (
        "unquote-splicing",
        "(unquote-splicing expression)",
        "Splice the list EXPRESSION gives into a `quasiquote` template.\n,@EXPRESSION is short for it.",
    ),
    (
        "if",
        "(if test consequent [alternate])",
        "Evaluate CONSEQUENT if TEST gives a true value, else ALTERNATE.\nWithout ALTERNATE, the result is then unspecified.",
    ),
    (
        "define",
        "(define name expression) (define (name . params) [doc] body ...)",
        "Bind NAME to the value of EXPRESSION, or to a procedure.\nThe procedure form takes PARAMS as `lambda` does, and a docstring DOC\nbefore a non-empty BODY. At top level it defines a global of the\nmodule; at the start of a body, a local.",
    ),
    ("set!", "(set! name expression)", "Assign the value of EXPRESSION to the variable NAME."),
    (
        "lambda",
        "(lambda params [doc] body ...)",
        "Make a procedure of PARAMS that evaluates BODY.\nPARAMS lists required parameters, then optional ones [x default],\nthen keyword ones #:k x or #:k [x default], and may end in . REST.\nA string DOC before a non-empty BODY is the docstring.",
    ),
    (
        "begin",
        "(begin form ...)",
        "Evaluate the FORMs in order and return the value of the last.\nAt top level, definitions in it are top-level definitions.",
    ),
    (
        "let",
        "(let ((name init) ...) body ...) (let loop ((name init) ...) body ...)",
        "Bind each NAME to the value of its INIT, then evaluate BODY.\nWith a name LOOP, LOOP is a procedure of the NAMEs that runs BODY\nagain: a named let.",
    ),
    ("let*", "(let* ((name init) ...) body ...)", "Bind each NAME in turn, each INIT seeing the ones before it."),
    ("letrec", "(letrec ((name init) ...) body ...)", "Bind the NAMEs, each INIT seeing all of them, for recursion."),
    ("letrec*", "(letrec* ((name init) ...) body ...)", "Bind the NAMEs in order, each INIT seeing all of them."),
    (
        "cond",
        "(cond (test expression ...) ... [(else expression ...)])",
        "Evaluate the EXPRESSIONs of the first clause whose TEST holds.\nA clause (TEST => RECEIVER) calls RECEIVER with the test's value.",
    ),
    (
        "case",
        "(case key ((datum ...) expression ...) ... [(else expression ...)])",
        "Evaluate the clause whose DATUMs include the value of KEY (by `eqv?`).",
    ),
    ("when", "(when test body ...)", "Evaluate BODY if TEST gives a true value."),
    ("unless", "(unless test body ...)", "Evaluate BODY if TEST gives #f."),
    ("and", "(and test ...)", "Return the first false value of the TESTs, else the last value.\nWith no TEST, return #t."),
    ("or", "(or test ...)", "Return the first true value of the TESTs, else #f."),
    (
        "define-syntax",
        "(define-syntax name (syntax-rules (literal ...) [doc] (pattern template) ...))",
        "Define NAME as a hygienic macro.\nA use is rewritten by the first PATTERN it matches into its TEMPLATE.\nA string DOC after the LITERALs is the docstring, as in Guile.",
    ),
    ("let-syntax", "(let-syntax ((name transformer) ...) body ...)", "Evaluate BODY with the macros NAME bound locally."),
    (
        "letrec-syntax",
        "(letrec-syntax ((name transformer) ...) body ...)",
        "Evaluate BODY with the macros NAME bound locally, seeing each other.",
    ),
    (
        "define-record-type",
        "(define-record-type name (constructor field ...) predicate (field accessor [modifier]) ...)",
        "Define the record type NAME and its procedures.\nCONSTRUCTOR makes a record of the FIELDs it lists, PREDICATE tests\nfor one, each ACCESSOR reads a field and each MODIFIER sets it. Each\nprocedure is documented as what it does.",
    ),
    (
        "guard",
        "(guard (var clause ...) body ...)",
        "Evaluate BODY, handling what it raises with the CLAUSEs.\nThe condition raised is bound to VAR and the first CLAUSE whose test\nholds is evaluated, as in `cond`; with none, it is raised again.",
    ),
    ("require", "(require \"file\" ...)", "Load each FILE as a module, once, and import what it provides."),
    ("provide", "(provide name ...)", "Make the NAMEs of this file's module visible to modules requiring it."),
    ("define-library", "(define-library (name ...) declaration ...)", "Define an R7RS library: its exports, imports and body."),
    ("import", "(import import-set ...)", "Import the bindings of R7RS libraries, as each IMPORT-SET selects."),
    ("include", "(include \"file\" ...)", "Read the forms of each FILE and evaluate them here."),
    ("include-ci", "(include-ci \"file\" ...)", "Read the forms of each FILE, case-folded, and evaluate them here."),
    ("cond-expand", "(cond-expand (requirement form ...) ...)", "Use the FORMs of the first clause whose REQUIREMENT the system meets."),
    (
        "match",
        "(match expression (pattern [#:when guard] body ...) ...)",
        "Evaluate the BODY of the first clause whose PATTERN matches.\nPatterns are literals, (quote datum), _, variables, lists (with a\ntrailing ...), dotted lists, vectors, (? pred pattern ...), (and\npattern ...), (or pattern ...), (not pattern), (cons p q), (list\npattern ...), (vector pattern ...) and records by type name, (point\nx y). A GUARD must also hold. It is an error if no clause matches.",
    ),
    ("%with-escape", "(%with-escape f)", "Call F with an escape-only continuation."),
    (
        "%return-continuation",
        "(%return-continuation [try])",
        "Return the continuation of the procedure being run.\nIt is what the caller does with the procedure's value (`call/cc`).\nWith TRY, any syntax, return #f if there is no memory to keep it.",
    ),
    (
        "%binding-identity",
        "(%binding-identity name)",
        "Return (slot module name) for the module binding NAME resolves to.\nPrivate live metadata for binding accessors, not a persistent reference.\nKeep a getter referring to the binding alongside it to retain its module.",
    ),
    (
        "%define-local",
        "(%define-local name value)",
        "Define a new module variable NAME or redefine a local variable.\nLike `define`, also accepts a procedure header. Rejects shadowing an\nimport, builtin or macro, and does not predeclare NAME.",
    ),
    (
        "%closed-code",
        "(%closed-code receiver ([name] param ...) [doc] expression)",
        "Pass the compiled procedure and its representation to RECEIVER.\nThe remaining arguments are the resolved expression and its captured\ncallees, in order. With DOC, NAME is the procedure itself and local 0.\nThis is a private compiler interface.",
    ),
    (
        "%live-code",
        "(%live-code receiver (param ...) [doc] body ...)",
        "Define a global as what RECEIVER returns, given the code of a procedure.\nUse it as the value of a definition. RECEIVER gets the procedure, its\nresolved expression, the binding slots of its callees, the identity of the\nglobal and a procedure that returns its value. Calls stay live.\nThis is a private compiler interface.",
    ),
    (
        "syntax-error",
        "(syntax-error message datum ...)",
        "Refuse to compile, with the string MESSAGE and the DATUMs.\nA macro's rule expands to it for a use that is wrong.",
    ),
    // Syntax only within other forms.
    (
        "syntax-rules",
        "(syntax-rules [ellipsis] (literal ...) [doc] (pattern template) ...)",
        "Make the transformer of a macro, for `define-syntax` and `let-syntax`.\nA use is rewritten by the first PATTERN it matches into its TEMPLATE;\nLITERALs match only themselves, ELLIPSIS (... by default) repeats\nwhat comes before it, and identifiers the TEMPLATE introduces cannot\ncapture the use's. A string DOC is the macro's docstring.",
    ),
];

/// How the special form `name` is written and its documentation.
pub fn special_form_doc(name: &str) -> Option<(&'static str, &'static str)> {
    SPECIAL_FORM_DOCS.iter().find(|(n, ..)| *n == name).map(|(_, syntax, doc)| (*syntax, *doc))
}

pub fn is_special_form(name: &str) -> bool {
    SPECIAL_FORMS.contains(&name)
}

/// Syntax that means something only within other forms.
const AUXILIARY: &[&str] = &["else", "=>", "_", "...", "syntax-rules"];

/// What an import set or an export takes for `sym` when no module binds
/// it: syntax, which is visible by its own name everywhere.
pub(crate) fn syntax_binding(sym: u32) -> Option<GlobalBinding> {
    let syntax = special_form(sym).is_some() || AUXILIARY.contains(&&*symbol_name(sym));
    syntax.then_some(GlobalBinding::Syntax(sym))
}

/// All syntax, as an import of the root module's names has it.
pub(crate) fn all_syntax() -> impl Iterator<Item = (u32, GlobalBinding)> {
    let names = SPECIAL_FORMS.iter().filter(|n| !n.starts_with('%')).chain(AUXILIARY);
    names.map(|n| intern(n)).map(|sym| (sym, GlobalBinding::Syntax(sym)))
}

#[derive(Clone, Copy, Debug)]
struct CallSite {
    pos: Pos,
    tail: bool,
}

impl From<Pos> for CallSite {
    fn from(pos: Pos) -> Self {
        Self { pos, tail: false }
    }
}

#[derive(Debug)]
enum Expr {
    Const(Sexp),
    Local(VarId),
    Global(u32),
    SetLocal(VarId, Box<Expr>),
    SetGlobal(u32, Box<Expr>),
    DefGlobal(u32, Box<Expr>),
    If(Box<Expr>, Box<Expr>, Box<Expr>),
    And(Vec<Expr>),
    Or(Vec<Expr>),
    Seq(Vec<Expr>),
    Lambda(FnId),
    /// An inlined call still counts fuel and checks for preemption.
    Tick(Box<Expr>),
    Inlined {
        name: Rc<str>,
        site: CallSite,
        body: Box<Expr>,
    },
    /// A heap object known when compiling (an inlined procedure's closure).
    Object(Value),
    Call(Box<Expr>, Vec<Expr>, CallSite),
    Prim(Prim, Vec<Expr>, Pos),
    Let(Vec<(VarId, Expr)>, Box<Expr>),
    Letrec(Vec<(VarId, Expr)>, Box<Expr>),
    Loop(LoopId, Vec<Expr>, Box<Expr>),
    LoopCall(LoopId, Vec<Expr>),
    /// `(%with-escape f)`: call `f` with an escape-only continuation.
    Escape(Box<Expr>, Pos),
    /// `(%return-continuation)`: that of the function it is in, which is
    /// therefore never inlined; whether to try only.
    Capture(bool),
    /// `guard`: run `body`; on a raise bind the condition to `var` and run `handler`.
    Guard {
        var: VarId,
        body: Box<Expr>,
        handler: Box<Expr>,
    },
    Void,
}

struct VarInfo {
    owner: FnId,
    assigned: bool,
    captured: bool,
    /// Assigned in its function, which makes calls: a continuation taken in
    /// one must share the variable, not copy its register.
    shared: bool,
    /// A function whose capture chain to the owner is already recorded
    /// (`use_var`): uses from it again need no walk.
    captured_from: FnId,
}

struct FuncInfo {
    name: Rc<str>,
    pos: Pos,
    param_names: Vec<Rc<str>>,
    doc: Option<Rc<str>>,
    params: Vec<VarId>,
    rest: Option<VarId>,
    body: Option<Expr>,
    free: Vec<VarId>,
    parent: Option<FnId>,
    /// The source file its positions are offsets in.
    file: u32,
    /// For a root-module top-level `define`: the form's position (see
    /// `Code::definition`).
    definition: Option<Pos>,
}

#[derive(Clone)]
enum Binding {
    Var(VarId),
    Loop(LoopId),
    Macro(Rc<Macro>),
    /// An inlined procedure's parameter, standing for the argument written
    /// at the call (see `Compiler::inline_call`).
    Subst(Rc<Subst>),
}

/// What an identifier denotes.
enum Resolved {
    Local(Binding),
    /// A top-level name: `sym` (alias-free) in `module`.
    Global {
        module: u32,
        sym: u32,
    },
}

/// What the head of a compound form is.
enum Head {
    Special(&'static str),
    Macro(Rc<Macro>),
    Loop(LoopId),
    Global(u32),
    Subst(Rc<Subst>),
    Other,
}

pub(crate) struct Compiler<'v> {
    vm: &'v mut Vm,
    module: u32,
    file: u32,
    vars: Vec<VarInfo>,
    funcs: Vec<FuncInfo>,
    loops: Vec<Vec<VarId>>,
    scopes: Vec<Vec<(u32, Binding)>>,
    fn_stack: Vec<FnId>,
    /// Calls being inlined around the current form.
    inlining: usize,
    /// Keep direct calls intact until the receiver has their identities.
    reflecting: bool,
    /// Whether it made an `Expr::SetLocal`.
    assigns: bool,
    /// The symbol `lambda`, which arguments are checked for (`procedure_arg`).
    lambda_sym: u32,
    /// Meters macro expansion, compiling and constants (`Meter`).
    meter: Meter,
}

type R<T> = Result<T, Error>;

fn err<T>(msg: impl Into<String>) -> R<T> {
    Err(Error::new(msg))
}

fn display_name(sym: u32) -> Rc<str> {
    symbol_name(strip(sym))
}

/// Reference to a root-module binding that user code cannot shadow.
fn core(name: &str) -> Sexp {
    Sexp::Sym(crate::reader::core_alias(intern(name)))
}

fn list(items: Vec<Sexp>) -> Sexp {
    Sexp::list_of(items)
}

impl<'v> Compiler<'v> {
    pub fn new(vm: &'v mut Vm, module: u32, file: u32) -> Self {
        Compiler {
            meter: Meter::new(vm),
            vm,
            module,
            file,
            vars: Vec::new(),
            funcs: Vec::new(),
            loops: Vec::new(),
            scopes: Vec::new(),
            fn_stack: Vec::new(),
            inlining: 0,
            reflecting: false,
            assigns: false,
            lambda_sym: intern("lambda"),
        }
    }

    /// Compile one top-level form into a zero-argument code object.
    pub fn compile_toplevel(mut self, form: &Sexp) -> R<u32> {
        let f = self.new_fn("toplevel".into(), None);
        self.fn_stack.push(f);
        let body = self.toplevel(form)?;
        self.fn_stack.pop();
        self.funcs[f].body = Some(body);
        self.optimize(f)?;
        let code = self.generate(f);
        // Constants are made as code is generated, metered too.
        match self.meter.error(self.vm) {
            Some(e) => Err(e),
            None => code,
        }
    }

    /// Compile a closed lambda used by the VM, without executing a
    /// top-level wrapper merely to obtain its closure.
    pub(crate) fn compile_closed_lambda(mut self, form: &Sexp) -> R<u32> {
        let outer = self.new_fn("toplevel".into(), None);
        self.fn_stack.push(outer);
        let Expr::Lambda(f) = self.expr(form)? else { return err("expected a closed lambda") };
        if !self.funcs[f].free.is_empty() {
            return err("expected a closed lambda");
        }
        self.fn_stack.pop();
        self.optimize(f)?;
        let code = self.generate(f);
        self.meter.error(self.vm).map_or(code, Err)
    }

    fn new_fn(&mut self, name: Rc<str>, parent: Option<FnId>) -> FnId {
        self.funcs.push(FuncInfo {
            name,
            pos: NO_POS,
            param_names: vec![],
            doc: None,
            params: vec![],
            rest: None,
            body: None,
            free: vec![],
            parent,
            file: self.file,
            definition: None,
        });
        self.funcs.len() - 1
    }

    fn new_var(&mut self) -> VarId {
        let owner = *self.fn_stack.last().unwrap();
        self.vars.push(VarInfo { owner, assigned: false, captured: false, shared: false, captured_from: usize::MAX });
        self.vars.len() - 1
    }

    // ----- name resolution -----

    fn resolve(&self, sym: u32) -> Resolved {
        self.resolve_in(sym, self.scopes.len(), self.module)
    }

    fn resolve_in(&self, sym: u32, depth: usize, module: u32) -> Resolved {
        if let Some(b) = self.scopes[..depth].iter().rev().find_map(|s| s.iter().rev().find(|(n, _)| *n == sym).map(|(_, b)| b.clone())) {
            return Resolved::Local(b);
        }
        // The world's own table, entered while compiling: no lookup of
        // the entered one per unbound name.
        let alias = self.vm.symbols.borrow().alias(sym);
        match alias {
            Some(a) => self.resolve_in(a.orig, a.env_depth.min(depth), a.module),
            None => Resolved::Global { module, sym },
        }
    }

    fn head(&mut self, sym: u32) -> Head {
        match self.resolve(sym) {
            Resolved::Local(Binding::Macro(m)) => Head::Macro(m),
            Resolved::Local(Binding::Loop(l)) => Head::Loop(l),
            Resolved::Local(Binding::Var(_)) => Head::Other,
            Resolved::Local(Binding::Subst(s)) => Head::Subst(s),
            Resolved::Global { module, sym } => match self.vm.lookup_global(module, sym) {
                Some(GlobalBinding::Macro(m)) => Head::Macro(m),
                Some(GlobalBinding::Var(g)) => Head::Global(g),
                Some(GlobalBinding::Syntax(own)) => special_form(own).map_or(Head::Other, Head::Special),
                None => match special_form(sym) {
                    Some(name) => Head::Special(name),
                    None => Head::Global(self.vm.global_var(module, sym)),
                },
            },
        }
    }

    /// free-identifier=? for macro literals: same binding (or both unbound
    /// with the same name).
    fn same_binding(&self, input: u32, literal: u32, m: &Macro) -> bool {
        let a = self.resolve(input);
        let b = self.resolve_in(literal, m.env_depth.min(self.scopes.len()), m.module);
        match (a, b) {
            (Resolved::Global { module: ma, sym: sa }, Resolved::Global { module: mb, sym: sb }) => {
                match (self.vm.keyword(ma, sa), self.vm.keyword(mb, sb)) {
                    (Some(x), Some(y)) => x == y,
                    // The same definition, whatever imports call it.
                    (None, None) => match (self.vm.lookup_global(ma, sa), self.vm.lookup_global(mb, sb)) {
                        (Some(GlobalBinding::Var(x)), Some(GlobalBinding::Var(y))) => x == y,
                        (Some(GlobalBinding::Macro(x)), Some(GlobalBinding::Macro(y))) => Rc::ptr_eq(&x, &y),
                        _ => false,
                    },
                    _ => false,
                }
            }
            (Resolved::Local(Binding::Var(x)), Resolved::Local(Binding::Var(y))) => x == y,
            (Resolved::Local(Binding::Loop(x)), Resolved::Local(Binding::Loop(y))) => x == y,
            (Resolved::Local(Binding::Macro(x)), Resolved::Local(Binding::Macro(y))) => Rc::ptr_eq(&x, &y),
            _ => false,
        }
    }

    fn expand_macro(&mut self, m: &Macro, form: &Sexp) -> R<Sexp> {
        let expanded = m.expand(form, &|input, lit| self.same_binding(input, lit, m), &self.meter);
        expanded.map_err(|e| self.halted(Error::new(e)))
    }

    /// A metered step: compiling code macros or `eval` made, or code nested
    /// deep, takes memory as expansion does.
    fn step(&mut self) -> R<()> {
        self.meter.step().map_err(|e| self.halted(Error::new(e)))
    }

    /// The expressions of `items`, in a vector made at its size. One call
    /// may have very many arguments (a long literal list, quasiquoted):
    /// the meter looks at the room for a long vector first, as for a long
    /// copy, since it is more than it sees made between its looks.
    fn exprs(&mut self, items: &[Sexp]) -> R<Vec<Expr>> {
        let bytes = items.len() * std::mem::size_of::<Expr>();
        if bytes >= crate::vm::meter::LONG {
            self.meter.reserve(bytes).map_err(|e| self.halted(Error::new(e)))?;
        }
        let mut out = Vec::with_capacity(items.len());
        for a in items {
            out.push(self.expr(a)?);
        }
        Ok(out)
    }

    /// The error to raise for `e`: the meter's if it halted.
    fn halted(&mut self, e: Error) -> Error {
        self.meter.error(self.vm).unwrap_or(e)
    }

    /// Expand macro uses at the head of `form` until it is not a macro use.
    fn expand_head<'f>(&mut self, form: &'f Sexp) -> R<Cow<'f, Sexp>> {
        let mut form = Cow::Borrowed(form);
        for _ in 0..10_000 {
            let Sexp::List(items, _, _) = &*form else { return Ok(form) };
            let Some(sym) = items.first().and_then(Sexp::sym) else { return Ok(form) };
            match self.head(sym) {
                Head::Macro(m) => form = Cow::Owned(self.expand_macro(&m, &form)?),
                _ => return Ok(form),
            }
        }
        err("macro expansion does not terminate")
    }

    /// Head special-form name of a (head-expanded) form, if any.
    fn special_of(&mut self, form: &Sexp) -> Option<&'static str> {
        let sym = form.list()?.first()?.sym()?;
        match self.head(sym) {
            Head::Special(name) => Some(name),
            _ => None,
        }
    }

    /// Reference a local from the current function, recording captures.
    fn use_var(&mut self, v: VarId) {
        let owner = self.vars[v].owner;
        let mut f = *self.fn_stack.last().unwrap();
        if self.vars[v].captured_from == f {
            return;
        }
        self.vars[v].captured_from = f;
        while f != owner {
            self.vars[v].captured = true;
            if !self.funcs[f].free.contains(&v) {
                self.funcs[f].free.push(v);
            }
            f = self.funcs[f].parent.expect("variable owner is an ancestor");
        }
    }

    // ----- top level and bodies -----

    fn toplevel(&mut self, form: &Sexp) -> R<Expr> {
        self.step()?;
        crate::nested(|| self.toplevel_step(form))
    }

    fn toplevel_step(&mut self, form: &Sexp) -> R<Expr> {
        let form = self.expand_head(form)?;
        let Some(special) = self.special_of(&form) else { return self.expr(&form) };
        let items = form.list().unwrap();
        match special {
            "begin" => Ok(Expr::Seq(items[1..].iter().map(|f| self.toplevel(f)).collect::<R<Vec<_>>>()?).or_void()),
            "define" | "%define-local" => {
                let (name, value) = define_parts(items)?;
                let sym = strip(name);
                let g = if special == "%define-local" {
                    self.vm.define_local_var(self.module, sym)?
                } else {
                    self.vm.define_var(self.module, sym)
                };
                // A variable's docstring follows its value, as in Emacs's
                // `defvar`: `(define name value "doc")`.
                // Defining it again takes the old docstring away.
                let doc = match items {
                    [_, Sexp::Sym(_), _, Sexp::Str(doc)] => Some(doc.clone()),
                    _ => None,
                };
                match doc {
                    Some(doc) => self.vm.variable_docs.insert(g, doc),
                    None => self.vm.variable_docs.remove(&g),
                };
                let procedure = matches!(value, Definiens::Procedure(..));
                let value = match value {
                    Definiens::Expr(e) if self.special_of(&e) == Some("%live-code") => self.live_code(g, &e)?,
                    value => self.definiens(name, value)?,
                };
                if let Expr::Lambda(f) = &value
                    && procedure
                    && self.module == ROOT_MODULE
                    && form.pos() != NO_POS
                {
                    self.funcs[*f].definition = Some(form.pos());
                }
                Ok(Expr::DefGlobal(g, Box::new(value)))
            }
            "define-syntax" => {
                let (name, m) = self.parse_macro(items, 0)?;
                self.vm.define_macro(self.module, strip(name), Rc::new(m));
                Ok(Expr::Void)
            }
            "define-record-type" => {
                let expanded = define_record_type(items)?;
                let typed = match (items.get(1), items.len().saturating_sub(4)) {
                    (Some(Sexp::Sym(t)), n) => {
                        let g = self.vm.define_var(self.module, strip(*t));
                        self.vm.record_types.insert(g, n);
                        Some((*t, g))
                    }
                    _ => None,
                };
                // The first definition creates a private descriptor. Capture
                // it lexically, rather than reading the public type name each
                // time a procedure runs: that name may also name a constructor.
                let forms = expanded.list().expect("record expansion");
                let (descriptor, initial) = define_parts(forms[1].list().expect("descriptor definition"))?;
                let initial = self.definiens(descriptor, initial)?;
                let captured = self.new_var();
                self.scopes.push(vec![(descriptor, Binding::Var(captured))]);
                let procedures = self.toplevel(&list([vec![core("begin")], forms[2..].to_vec()].concat()));
                self.scopes.pop();
                let compiled = Expr::Let(vec![(captured, initial)], Box::new(procedures?));
                // The type is documented unless one of its procedures has
                // its name (`(define-record-type point (point x y) ...)`).
                if let Some((t, g)) = typed {
                    let names = items[2..].iter().flat_map(|i| i.list().map_or_else(|| vec![i.clone()], |l| l.to_vec()));
                    if !names.into_iter().any(|n| n.sym().map(strip) == Some(strip(t))) {
                        let shown = symbol_name(strip(t));
                        let shown = shown.trim_start_matches('<').trim_end_matches('>');
                        self.vm.variable_docs.insert(g, format!("The type of `{shown}` records.").into());
                    }
                }
                Ok(compiled)
            }
            "require" => {
                for spec in &items[1..] {
                    match spec {
                        Sexp::Str(path) => self.vm.require_for(self.module, Some(self.file), path)?,
                        other => return err(format!("require: expected a file path string, got {}", reader::display_sexp(other))),
                    }
                }
                Ok(Expr::Void)
            }
            // Forms reached only while compiling (the host's direct
            // evaluation, or a macro-produced declaration) must finish
            // loading before compilation can continue, so these fallbacks
            // nest. The Scheme forms loop prepares literal top-level loads
            // first and runs their bodies as ordinary VM calls.
            "define-library" => {
                let dir = self.source_dir();
                self.vm.define_library(items, self.module, self.file, &dir)?;
                Ok(Expr::Void)
            }
            "import" => {
                let dir = self.vm.import_dir(self.file);
                self.vm.import_for(self.module, Some(self.file), &items[1..], &dir)?;
                Ok(Expr::Void)
            }
            "include" | "include-ci" | "cond-expand" => {
                let forms = self.spliced(special, items)?;
                Ok(Expr::Seq(forms.iter().map(|(f, file)| self.in_file(*file, |c| c.toplevel(f))).collect::<R<Vec<_>>>()?).or_void())
            }
            "provide" => {
                let syms = items[1..]
                    .iter()
                    .map(|s| s.sym().map(strip).ok_or_else(|| Error::new("provide: expected identifiers")))
                    .collect::<R<Vec<_>>>()?;
                self.vm.provide(self.module, syms);
                Ok(Expr::Void)
            }
            _ => self.expr(&form),
        }
    }

    /// The directory of the file being compiled, for `include` and libraries.
    fn source_dir(&self) -> std::path::PathBuf {
        self.vm.form_source_dir(self.file)
    }

    /// The forms `include`, `include-ci` or `cond-expand` stand for, each
    /// with the source file it is from. Lexical includes remain source
    /// splices: reading them runs no Scheme, and compiling each separately
    /// would lose the enclosing lexical bindings.
    fn spliced(&mut self, special: &str, items: &[Sexp]) -> R<Vec<(Sexp, u32)>> {
        let dir = self.source_dir();
        match special {
            "cond-expand" => {
                Ok(self.vm.cond_expand_for(self.module, Some(self.file), &items[1..], &dir)?.into_iter().map(|f| (f, self.file)).collect())
            }
            _ => Ok(self
                .vm
                .include(&items[1..], &dir, special == "include-ci")?
                .into_iter()
                .flat_map(|(forms, file)| forms.into_iter().map(move |f| (f, file)))
                .collect()),
        }
    }

    /// Compile forms read from `file`. Functions they create belong to it;
    /// the enclosing function, from another file, gets no positions for them
    /// (`at`).
    fn in_file<T>(&mut self, file: u32, compile: impl FnOnce(&mut Self) -> R<T>) -> R<T> {
        let saved = std::mem::replace(&mut self.file, file);
        let result = compile(self);
        self.file = saved;
        result
    }

    /// `pos` in the file being compiled, if the current function is from it.
    fn at(&self, pos: Pos) -> Pos {
        let same = self.fn_stack.last().is_none_or(|f| self.funcs[*f].file == self.file);
        if same { pos } else { NO_POS }
    }

    fn parse_macro(&self, items: &[Sexp], env_depth: usize) -> R<(u32, Macro)> {
        match items {
            [_, Sexp::Sym(name), spec] => Ok((*name, self.transformer(strip(*name), spec, env_depth)?)),
            _ => err("define-syntax: expected (define-syntax name (syntax-rules ...))"),
        }
    }

    /// The macro `spec` is, `(syntax-rules ...)`, for the keyword `name`.
    fn transformer(&self, name: u32, spec: &Sexp, env_depth: usize) -> R<Macro> {
        if spec.list().and_then(|l| l.first()).is_none_or(|h| !self.aux_in(h, "syntax-rules", env_depth)) {
            return err("only syntax-rules transformers are supported");
        }
        // By their own names, unless those are defined as something else.
        let own = |name: &str| Some(intern(name)).filter(|s| self.aux_in(&Sexp::Sym(*s), name, env_depth)).into_iter().collect();
        let (mut ellipses, mut wildcards): (Vec<u32>, Vec<u32>) = (own("..."), own("_"));
        let renamed = |b: &GlobalBinding| matches!(b, GlobalBinding::Syntax(s) if special_form(*s).is_none());
        let renames = self.vm.modules[self.module as usize].imports.values().any(renamed);
        // Most name them so, and hold no other name for them to look for.
        if renames || reader::contains_alias(spec) {
            self.auxiliaries(spec, env_depth, renames, &mut ellipses, &mut wildcards);
        }
        let file = &self.vm.files[self.file as usize];
        Macro::parse(name, spec, env_depth, self.module, file, (ellipses, wildcards)).map_err(Error::new)
    }

    /// The identifiers in `s` that are `...` and `_` by another name: one an
    /// import gave them (if this module `renames` any), or an alias a macro
    /// that wrote `s` made.
    fn auxiliaries(&self, s: &Sexp, env_depth: usize, renames: bool, ellipses: &mut Vec<u32>, wildcards: &mut Vec<u32>) {
        match s {
            Sexp::Sym(sym) if renames || strip(*sym) != *sym => {
                for (own, names) in [("...", ellipses), ("_", wildcards)] {
                    if !names.contains(sym) && self.aux_in(s, own, env_depth) {
                        names.push(*sym);
                    }
                }
            }
            Sexp::List(items, tail, _) => crate::nested(|| {
                items.iter().chain(tail.as_deref()).for_each(|i| self.auxiliaries(i, env_depth, renames, ellipses, wildcards));
            }),
            Sexp::Vector(items) => {
                crate::nested(|| items.iter().for_each(|i| self.auxiliaries(i, env_depth, renames, ellipses, wildcards)))
            }
            _ => {}
        }
    }

    /// A body: definitions (also from macro expansions) and expressions.
    /// Compiles as `letrec*`; expressions before the last definition become
    /// dummy bindings so mixed definitions and expressions keep their order.
    fn body(&mut self, forms: &[Sexp]) -> R<Expr> {
        self.scopes.push(Vec::new());
        let result = self.body_in_scope(forms);
        self.scopes.pop();
        result
    }

    fn body_in_scope(&mut self, forms: &[Sexp]) -> R<Expr> {
        enum Item<'a> {
            Def(u32, Definiens<'a>),
            Expr(Cow<'a, Sexp>),
        }
        // Forms are borrowed from the source; only what a macro or an include
        // makes is owned. Each has the file it is from.
        let mut queue: VecDeque<(Cow<Sexp>, u32)> = match forms {
            // Most bodies: one expression.
            [only] => {
                let form = self.expand_head(only)?;
                let defines = ["begin", "define", "define-syntax", "define-record-type", "include", "include-ci", "cond-expand"];
                if !self.special_of(&form).is_some_and(|name| defines.contains(&name)) {
                    return self.expr(&form);
                }
                [(form, self.file)].into()
            }
            forms => forms.iter().map(|f| (Cow::Borrowed(f), self.file)).collect(),
        };
        let mut items = Vec::with_capacity(forms.len());
        while let Some((form, file)) = queue.pop_front() {
            let form = self.in_file(file, |c| {
                Ok::<_, Error>(match form {
                    Cow::Borrowed(f) => c.expand_head(f)?,
                    Cow::Owned(f) => Cow::Owned(match c.expand_head(&f)? {
                        Cow::Owned(e) => e,
                        Cow::Borrowed(_) => f,
                    }),
                })
            })?;
            match (self.special_of(&form), form) {
                (Some("begin"), Cow::Borrowed(f)) => {
                    f.list().unwrap_or(&[])[1..].iter().rev().for_each(|x| queue.push_front((Cow::Borrowed(x), file)));
                }
                (Some("begin"), Cow::Owned(f)) => {
                    f.list().unwrap_or(&[])[1..].iter().rev().for_each(|x| queue.push_front((Cow::Owned(x.clone()), file)));
                }
                (Some(name @ ("include" | "include-ci" | "cond-expand")), form) => {
                    let spliced = self.in_file(file, |c| c.spliced(name, form.list().unwrap_or(&[])))?;
                    spliced.into_iter().rev().for_each(|(f, file)| queue.push_front((Cow::Owned(f), file)));
                }
                (Some("define"), Cow::Borrowed(f)) => {
                    let (name, value) = define_parts(f.list().unwrap_or(&[]))?;
                    items.push((Item::Def(name, value), file));
                }
                (Some("define"), Cow::Owned(f)) => {
                    let (name, value) = define_parts(f.list().unwrap_or(&[]))?;
                    items.push((Item::Def(name, value.into_owned()), file));
                }
                (Some("define-syntax"), form) => {
                    let depth = self.scopes.len();
                    let (name, m) = self.in_file(file, |c| c.parse_macro(form.list().unwrap_or(&[]), depth))?;
                    self.scopes.last_mut().unwrap().push((name, Binding::Macro(Rc::new(m))));
                }
                (Some("define-record-type"), form) => {
                    queue.push_front((Cow::Owned(define_record_type(form.list().unwrap_or(&[]))?), file));
                }
                (_, form) => items.push((Item::Expr(form), file)),
            }
        }
        let expr = |c: &mut Self, item: Item, file: u32| match item {
            Item::Expr(e) => c.in_file(file, |c| c.expr(&e)),
            Item::Def(..) => unreachable!("a definition after the last"),
        };
        let seq = |mut exprs: Vec<Expr>| match exprs.len() {
            0 => Expr::Void,
            1 => exprs.pop().unwrap(),
            _ => Expr::Seq(exprs),
        };
        let last_def = items.iter().rposition(|(i, _)| matches!(i, Item::Def(..)));
        let Some(last_def) = last_def else {
            return Ok(seq(items.into_iter().map(|(i, file)| expr(self, i, file)).collect::<R<_>>()?));
        };
        // Bind every defined name first (letrec* scope).
        let mut vars = Vec::new();
        for (item, _) in &items[..=last_def] {
            let v = self.new_var();
            self.vars[v].assigned = true;
            if let Item::Def(name, _) = item {
                self.scopes.last_mut().unwrap().push((*name, Binding::Var(v)));
            }
            vars.push(v);
        }
        let mut bindings = Vec::new();
        let mut rest = Vec::new();
        for (i, (item, file)) in items.into_iter().enumerate() {
            match item {
                Item::Def(name, value) => bindings.push((vars[i], self.in_file(file, |c| c.definiens(name, value))?)),
                e if i <= last_def => bindings.push((vars[i], expr(self, e, file)?)),
                e => rest.push(expr(self, e, file)?),
            }
        }
        Ok(Expr::Letrec(bindings, Box::new(seq(rest))))
    }

    /// What a definition of `name` binds.
    fn definiens(&mut self, name: u32, value: Definiens) -> R<Expr> {
        match value {
            Definiens::Expr(e) => self.named_expr(name, &e),
            Definiens::Procedure(params, body) => self.lambda(display_name(name), &params, body),
        }
    }

    fn seq(&mut self, forms: &[Sexp]) -> R<Expr> {
        Ok(match forms {
            [] => Expr::Void,
            [one] => self.expr(one)?,
            many => Expr::Seq(many.iter().map(|e| self.expr(e)).collect::<R<_>>()?),
        })
    }

    // ----- expressions -----

    fn expr(&mut self, s: &Sexp) -> R<Expr> {
        self.step()?;
        match s {
            Sexp::List(..) => crate::nested(|| self.expr_of(s)),
            _ => self.expr_of(s),
        }
    }

    fn expr_of(&mut self, s: &Sexp) -> R<Expr> {
        match s {
            Sexp::Sym(sym) => self.variable(*sym),
            Sexp::List(items, None, pos) if !items.is_empty() => self.compound(s, items, self.at(*pos)),
            // A macro use can be dotted.
            Sexp::List(items, Some(_), _) if items.first().and_then(Sexp::sym).is_some_and(|h| matches!(self.head(h), Head::Macro(_))) => {
                let expanded = self.expand_head(s)?;
                self.expr(&expanded)
            }
            Sexp::List(..) => err(format!("cannot evaluate {}", reader::display_sexp(s))),
            Sexp::Vector(_) | Sexp::Dict(_) | Sexp::Set(_) => literal(s),
            Sexp::Labeled(_, datum) => {
                let mut datum = &**datum;
                while let Sexp::Labeled(_, inner) = datum {
                    datum = inner;
                }
                if matches!(datum, Sexp::Sym(_) | Sexp::List(..) | Sexp::LabelRef(_)) {
                    err(format!("datum labels belong in literals: {}", reader::display_sexp(s)))
                } else {
                    literal(s)
                }
            }
            Sexp::LabelRef(_) => err(format!("datum labels belong in literals: {}", reader::display_sexp(s))),
            _ => Ok(Expr::Const(s.clone())),
        }
    }

    fn variable(&mut self, sym: u32) -> R<Expr> {
        match self.resolve(sym) {
            Resolved::Local(Binding::Var(v)) => {
                self.use_var(v);
                Ok(Expr::Local(v))
            }
            Resolved::Local(Binding::Subst(s)) => self.subst_value(&s),
            Resolved::Local(Binding::Loop(_)) => err(format!("loop name {} used as a value", display_name(sym))),
            Resolved::Local(Binding::Macro(_)) => err(format!("syntax {} used as a value", display_name(sym))),
            Resolved::Global { module, sym } => match self.vm.lookup_global(module, sym) {
                Some(GlobalBinding::Macro(_) | GlobalBinding::Syntax(_)) => err(format!("syntax {} used as a value", display_name(sym))),
                Some(GlobalBinding::Var(g)) => Ok(Expr::Global(g)),
                None if special_form(sym).is_some() => err(format!("syntax {} used as a value", display_name(sym))),
                None => Ok(Expr::Global(self.vm.global_var(module, sym))),
            },
        }
    }

    fn compound(&mut self, form: &Sexp, items: &[Sexp], pos: Pos) -> R<Expr> {
        let head = match items[0].sym() {
            Some(sym) => self.head(sym),
            None => Head::Other,
        };
        match head {
            Head::Macro(m) => {
                let expanded = self.expand_macro(&m, form)?;
                self.expr(&expanded)
            }
            Head::Special(name) => self.special(name, form, items, pos),
            Head::Loop(l) => {
                let args = self.exprs(&items[1..])?;
                Ok(Expr::LoopCall(l, args))
            }
            Head::Global(g) if self.reflecting => Ok(Expr::Call(Box::new(Expr::Global(g)), self.exprs(&items[1..])?, pos.into())),
            Head::Global(g) => {
                if let Some(inlined) = self.inline_call(g, &items[1..], pos)? {
                    return Ok(inlined);
                }
                let args = self.exprs(&items[1..])?;
                Ok(self.global_call(g, args, pos.into()))
            }
            Head::Subst(s) => self.apply(&s.form, &items[1..], pos, Some(&s)),
            Head::Other => self.apply(&items[0], &items[1..], pos, None),
        }
    }

    /// The slot, module and name of global `g`, as a constant.
    fn identity(&self, g: u32) -> Expr {
        Expr::Const(Sexp::list_of(vec![
            Sexp::Int(i64::from(g)),
            Sexp::Str(self.vm.module_name(self.vm.global_owner(g))),
            Sexp::Sym(reader::intern(&self.vm.global_name(g))),
        ]))
    }

    /// Call global `g`, or use it in place if it is a primitive.
    fn global_call(&self, g: u32, args: Vec<Expr>, site: CallSite) -> Expr {
        match prim_form(&self.vm.global_name(g), args.len()).filter(|_| self.vm.inlinable(g)) {
            Some(p) => fold(build_prim(p, args, site.pos)),
            None => Expr::Call(Box::new(Expr::Global(g)), args, site),
        }
    }

    fn special(&mut self, name: &str, form: &Sexp, items: &[Sexp], pos: Pos) -> R<Expr> {
        let arg = |i: usize| items.get(i).ok_or_else(|| Error::new(format!("{name}: malformed {}", reader::display_sexp(form))));
        match name {
            "quote" => literal(arg(1)?),
            "quasiquote" => {
                let expanded = quasi(arg(1)?, 1, &self.meter, &|s, name| self.aux(s, name)).map_err(|e| self.halted(e))?;
                self.expr(&expanded)
            }
            "%closed-code" => self.closed_code(items, pos),
            "%live-code" => err("%live-code: only allowed as the value of a global definition"),
            "%binding-identity" => {
                if items.len() != 2 {
                    return err("%binding-identity: expected one identifier");
                }
                let name = arg(1)?.sym().ok_or_else(|| Error::new("%binding-identity: expected an identifier"))?;
                let Resolved::Global { module, sym } = self.resolve(name) else {
                    return err("%binding-identity: expected a module binding, not a lexical variable");
                };
                let Some(GlobalBinding::Var(g)) = self.vm.lookup_global(module, sym) else {
                    return err("%binding-identity: expected a bound module variable");
                };
                // Resolve hygiene and import renames here, not in the
                // dynamically current evaluation's module. Callers keep
                // accessors whose global references retain this slot's owner.
                Ok(self.identity(g))
            }
            "unquote" | "unquote-splicing" => err(format!("{name} outside quasiquote")),
            "if" => {
                // Its shape is checked whichever branch a known test picks.
                arg(2)?;
                let c = self.expr(arg(1)?)?;
                let else_branch = |c: &mut Self| match items.get(3) {
                    Some(e) => c.expr(e),
                    None => Ok(Expr::Void),
                };
                // In an inlined definition, a test known from its arguments
                // picks a branch; the other is not compiled (it may use them
                // in ways the chosen one avoids).
                let truth = match &c {
                    // Whoever reflects this must see the test and both branches.
                    Expr::Const(s) if !self.reflecting => const_truth(s),
                    _ => None,
                };
                match truth {
                    Some(false) if self.inlining > 0 => else_branch(self),
                    Some(true) if self.inlining > 0 => self.expr(arg(2)?),
                    // Elsewhere both are compiled, for their errors, and
                    // a known test keeps only the one it picks.
                    _ => {
                        let t = self.expr(arg(2)?)?;
                        let f = else_branch(self)?;
                        Ok(match truth {
                            Some(true) => t,
                            Some(false) => f,
                            None => Expr::If(Box::new(c), Box::new(t), Box::new(f)),
                        })
                    }
                }
            }
            "set!" => {
                let target = arg(1)?.sym().ok_or_else(|| Error::new("set!: target must be an identifier"))?;
                let value = self.expr(arg(2)?)?;
                match self.resolve(target) {
                    Resolved::Local(Binding::Var(v)) => {
                        self.use_var(v);
                        self.vars[v].assigned = true;
                        self.assigns = true;
                        Ok(Expr::SetLocal(v, Box::new(value)))
                    }
                    Resolved::Local(_) => err(format!("set!: {} is not a variable", display_name(target))),
                    Resolved::Global { module, sym } => {
                        let g = self.vm.global_var(module, sym);
                        // Primitives are sealed: code elsewhere may have them
                        // inlined. A module shadows one by defining it.
                        if self.module != ROOT_MODULE && self.vm.inlinable(g) {
                            return err(format!(
                                "set!: {} is a primitive and cannot be changed; define it in this module to shadow it",
                                display_name(target)
                            ));
                        }
                        Ok(Expr::SetGlobal(g, Box::new(value)))
                    }
                }
            }
            "lambda" => self.lambda("lambda".into(), arg(1)?, &items[2..]),
            "begin" => self.seq(&items[1..]),
            "let" => match arg(1)? {
                Sexp::Sym(loop_name) => self.named_let(*loop_name, arg(2)?, &items[3..], pos),
                bindings => self.let_form(bindings, &items[2..]),
            },
            "let*" => self.let_star(arg(1)?, &items[2..]),
            "letrec" | "letrec*" => self.letrec(arg(1)?, &items[2..]),
            "cond" => self.cond(&items[1..]),
            "case" => self.case(items),
            "when" | "unless" => {
                let c = self.expr(arg(1)?)?;
                let body = self.seq(&items[2..])?;
                let (t, f) = if name == "when" { (body, Expr::Void) } else { (Expr::Void, body) };
                Ok(Expr::If(Box::new(c), Box::new(t), Box::new(f)))
            }
            "and" => self.and(&items[1..]),
            "or" => self.or(&items[1..]),
            "let-syntax" | "letrec-syntax" => {
                let bindings = arg(1)?.list().ok_or_else(|| Error::new("let-syntax: bad bindings"))?;
                self.scopes.push(Vec::new());
                // letrec-syntax transformers see each other; let-syntax ones
                // only the enclosing scope.
                let depth = if name == "letrec-syntax" { self.scopes.len() } else { self.scopes.len() - 1 };
                let result = (|| {
                    for b in bindings {
                        let Some([Sexp::Sym(n), spec]) = b.list() else { return err("let-syntax: bad binding") };
                        let m = self.transformer(strip(*n), spec, depth)?;
                        self.scopes.last_mut().unwrap().push((*n, Binding::Macro(Rc::new(m))));
                    }
                    self.body(&items[2..])
                })();
                self.scopes.pop();
                result
            }
            "guard" => self.guard(arg(1)?, &items[2..]),
            "%with-escape" => {
                let f = self.expr(arg(1)?)?;
                Ok(Expr::Escape(Box::new(f), pos))
            }
            "%return-continuation" => Ok(Expr::Capture(items.len() > 1)),
            "match" => {
                let expanded = self.match_form(items)?;
                self.expr(&expanded)
            }
            "define" | "define-syntax" | "define-record-type" => {
                err(format!("{name} is only allowed at top level or at the start of a body"))
            }
            "%define-local" | "require" | "provide" | "define-library" | "import" => err(format!("{name} is only allowed at top level")),
            "include" | "include-ci" | "cond-expand" => {
                let forms = self.spliced(name, items)?;
                let mut exprs = forms.iter().map(|(f, file)| self.in_file(*file, |c| c.expr(f))).collect::<R<Vec<_>>>()?;
                Ok(if exprs.len() == 1 { exprs.pop().unwrap() } else { Expr::Seq(exprs).or_void() })
            }
            "syntax-error" => {
                let Sexp::Str(message) = arg(1)? else { return err("syntax-error: expected a message string") };
                let irritants = items[2..].iter().map(|i| format!(" {}", reader::display_sexp(i))).collect::<String>();
                err(format!("{message}{irritants}"))
            }
            _ => unreachable!("special form {name}"),
        }
    }

    fn lambda(&mut self, name: Rc<str>, params: &Sexp, body: &[Sexp]) -> R<Expr> {
        // Docstrings come before the keyword-argument prologue.
        let (doc, body) = match body {
            [Sexp::Str(doc), rest @ ..] if !rest.is_empty() => (Some(doc.clone()), rest),
            _ => (None, body),
        };
        if let Some((desugared, new_body)) = optional_formals(&name, params, body)? {
            let e = self.lambda(name, &desugared, &new_body)?;
            if let Expr::Lambda(f) = e {
                self.funcs[f].param_names = formals_display(params);
                self.funcs[f].pos = params.pos();
                self.funcs[f].doc = doc;
            }
            return Ok(e);
        }
        let parent = *self.fn_stack.last().unwrap();
        let f = self.new_fn(name, Some(parent));
        self.funcs[f].pos = params.pos();
        self.funcs[f].param_names = formals_display(params);
        self.funcs[f].doc = doc;
        self.fn_stack.push(f);
        let (fixed, rest) = match params {
            Sexp::Sym(r) => (vec![], Some(*r)),
            Sexp::List(items, tail, _) => (items.clone(), tail.as_ref().and_then(|t| t.sym())),
            _ => return err("lambda: bad parameter list"),
        };
        let mut scope = Vec::new();
        for p in &fixed {
            let v = self.new_var();
            self.funcs[f].params.push(v);
            scope.push((p.sym().ok_or_else(|| Error::new("lambda: parameter must be an identifier"))?, Binding::Var(v)));
        }
        if let Some(r) = rest {
            let v = self.new_var();
            self.funcs[f].rest = Some(v);
            scope.push((r, Binding::Var(v)));
        }
        self.scopes.push(scope);
        let body = self.body(body);
        self.scopes.pop();
        self.fn_stack.pop();
        self.funcs[f].body = Some(body?);
        Ok(Expr::Lambda(f))
    }

    // ----- inlining -----

    /// A call of global `g` passing procedures written in place (lambdas),
    /// expanded into the body of `g`'s root-module definition: there the
    /// calls of those procedures are their bodies, with no closure or call.
    /// Guarded: when `g` holds another value than the closure it held now,
    /// the call is made as written. Not in the root module itself: the
    /// prelude is compiled at every start, and its own such calls are few.
    fn inline_call(&mut self, g: u32, args: &[Sexp], pos: Pos) -> R<Option<Expr>> {
        let closure = self.vm.globals[g as usize];
        if self.module == ROOT_MODULE || self.inlining >= MAX_INLINING || !is_kind(closure, Kind::Closure) {
            return Ok(None);
        }
        // SAFETY: a live closure's code is live (`Vm::closure_code`).
        let code = unsafe { &*self.vm.closure_code(closure) };
        let Some(t) = self.template(code) else { return Ok(None) };
        if t.params.len() != args.len() {
            return Ok(None);
        }
        let procs: Vec<_> = args.iter().map(|a| self.procedure_arg(a)).collect();
        if procs.iter().all(Option::is_none) {
            return Ok(None);
        }
        // The other arguments are evaluated once, before the guard.
        let (mut lets, mut scope, mut own) = (Vec::new(), Vec::new(), Vec::new());
        for ((&alias, arg), proc) in t.params.iter().zip(args).zip(procs) {
            let binding = match proc {
                Some(ProcArg::Passed(s)) => Binding::Subst(s),
                Some(ProcArg::Lambda) => {
                    let s = Rc::new(Subst { form: arg.clone(), var: Some(self.new_var()), used: Cell::new(false) });
                    own.push(s.clone());
                    Binding::Subst(s)
                }
                None => {
                    let v = self.new_var();
                    lets.push((v, self.expr(arg)?));
                    Binding::Var(v)
                }
            };
            scope.push((alias, binding));
        }
        let mut params = scope.clone();
        if let Some(r) = t.rest {
            let empty = Subst { form: list(vec![core("quote"), list(vec![])]), var: None, used: Cell::new(false) };
            params.push((r, Binding::Subst(Rc::new(empty))));
        }
        self.scopes.push(params);
        self.inlining += 1;
        let inlined = self.body(&t.body);
        self.inlining -= 1;
        self.scopes.pop();
        let inlined = inlined?;
        // A lambda the body uses as a value is made once, before the guard,
        // and the call without inlining shares it; else that call makes it.
        for s in own.iter().filter(|s| s.used.get()) {
            lets.push((s.var.unwrap(), self.expr(&s.form)?));
        }
        let call_args = scope
            .iter()
            .map(|(_, b)| match b {
                Binding::Var(v) => Ok(Expr::Local(*v)),
                Binding::Subst(s) if own.iter().any(|o| Rc::ptr_eq(o, s)) && !s.used.get() => self.expr(&s.form),
                Binding::Subst(s) => self.subst_value(s),
                _ => unreachable!("an inlined procedure's parameter"),
            })
            .collect::<R<Vec<_>>>()?;
        let same = Expr::Prim(Prim::EqP, vec![Expr::Global(g), Expr::Object(closure)], pos);
        let call = Expr::Call(Box::new(Expr::Global(g)), call_args, pos.into());
        let e = Expr::If(Box::new(same), Box::new(inlined), Box::new(call));
        Ok(Some(if lets.is_empty() { e } else { Expr::Let(lets, Box::new(e)) }))
    }

    /// `code`'s definition as an inline template, if it has a suitable one.
    fn template(&self, code: &Code) -> Option<Rc<Inline>> {
        code.inline
            .get_or_init(|| {
                // In its caller it would take the caller's continuation.
                if code.ops.iter().any(|op| matches!(op, Op::Capture { .. })) {
                    return None;
                }
                let text = &self.vm.files.get(code.file as usize)?.text;
                let (form, _) = reader::read_next(text.get(code.definition? as usize..)?).ok()??;
                Inline::of(&form).map(Rc::new)
            })
            .clone()
    }

    /// `arg` if it is a procedure inlining can call in place: a lambda with
    /// plain parameters, written here or passed on by an enclosing inlining.
    fn procedure_arg(&mut self, arg: &Sexp) -> Option<ProcArg> {
        match arg {
            Sexp::Sym(sym) if self.inlining > 0 => match self.resolve(*sym) {
                Resolved::Local(Binding::Subst(s)) if s.var.is_some() => Some(ProcArg::Passed(s)),
                _ => None,
            },
            Sexp::List(items, None, _) if items.first().and_then(Sexp::sym).is_some_and(|h| strip(h) == self.lambda_sym) => {
                self.plain_lambda(arg).is_some().then_some(ProcArg::Lambda)
            }
            _ => None,
        }
    }

    /// The parameters and body of `f` if it is `(lambda (param ...) body ...)`.
    fn plain_lambda<'s>(&mut self, f: &'s Sexp) -> Option<(Vec<u32>, &'s [Sexp])> {
        if self.special_of(f) != Some("lambda") {
            return None;
        }
        match f.list()? {
            [_, Sexp::List(params, None, _), body @ ..] if !body.is_empty() => {
                Some((params.iter().map(Sexp::sym).collect::<Option<_>>()?, body))
            }
            _ => None,
        }
    }

    /// A call of `f` (an inlined procedure's parameter, if `subst`): of a
    /// lambda written in place, its body with the parameters bound.
    fn apply(&mut self, f: &Sexp, args: &[Sexp], pos: Pos, subst: Option<&Rc<Subst>>) -> R<Expr> {
        if let Some((params, body)) = self.plain_lambda(f)
            && params.len() == args.len()
        {
            let inits = self.exprs(args)?;
            let vars: Vec<_> = params.iter().map(|_| self.new_var()).collect();
            self.scopes.push(params.iter().zip(&vars).map(|(p, v)| (*p, Binding::Var(*v))).collect());
            let body = self.body(body);
            self.scopes.pop();
            return Ok(Expr::Let(vars.into_iter().zip(inits).collect(), Box::new(body?)));
        }
        let callee = match subst {
            Some(s) => self.subst_value(s)?,
            None => self.expr(f)?,
        };
        let args = self.exprs(args)?;
        Ok(Expr::Call(Box::new(callee), args, pos.into()))
    }

    /// An inlined procedure's parameter used as a value: the procedure made
    /// before the inlined body (see `inline_call`), or a constant.
    fn subst_value(&mut self, s: &Subst) -> R<Expr> {
        match s.var {
            Some(v) => {
                s.used.set(true);
                self.use_var(v);
                Ok(Expr::Local(v))
            }
            None => self.expr(&s.form),
        }
    }

    fn bindings<'s>(&self, b: &'s Sexp) -> R<Vec<(u32, &'s Sexp)>> {
        b.list()
            .ok_or_else(|| Error::new("bad binding list"))?
            .iter()
            .map(|pair| match pair.list() {
                Some([Sexp::Sym(name), value]) => Ok((*name, value)),
                _ => err(format!("bad binding {}", reader::display_sexp(pair))),
            })
            .collect()
    }

    fn let_form(&mut self, bindings: &Sexp, body: &[Sexp]) -> R<Expr> {
        let bindings = self.bindings(bindings)?;
        let inits = bindings.iter().map(|(_, e)| self.expr(e)).collect::<R<Vec<_>>>()?;
        let vars: Vec<_> = bindings.iter().map(|_| self.new_var()).collect();
        self.scopes.push(bindings.iter().zip(&vars).map(|((n, _), v)| (*n, Binding::Var(*v))).collect());
        let body = self.body(body);
        self.scopes.pop();
        Ok(Expr::Let(vars.into_iter().zip(inits).collect(), Box::new(body?)))
    }

    fn let_star(&mut self, bindings: &Sexp, body: &[Sexp]) -> R<Expr> {
        let list = self.bindings(bindings)?;
        let mut out = Vec::new();
        let depth = self.scopes.len();
        let result = (|| {
            for (name, init) in &list {
                let init = self.expr(init)?;
                let v = self.new_var();
                self.scopes.push(vec![(*name, Binding::Var(v))]);
                out.push((v, init));
            }
            self.body(body)
        })();
        self.scopes.truncate(depth);
        Ok(out.into_iter().rev().fold(result?, |acc, (v, init)| Expr::Let(vec![(v, init)], Box::new(acc))))
    }

    fn letrec(&mut self, bindings: &Sexp, body: &[Sexp]) -> R<Expr> {
        let list = self.bindings(bindings)?;
        let vars: Vec<_> = list.iter().map(|_| self.new_var()).collect();
        for v in &vars {
            // Initialised after closures in the group may have captured them.
            self.vars[*v].assigned = true;
        }
        self.scopes.push(list.iter().zip(&vars).map(|((n, _), v)| (*n, Binding::Var(*v))).collect());
        let result = (|| {
            let inits = list.iter().map(|(name, e)| self.named_expr(*name, e)).collect::<R<Vec<_>>>()?;
            let body = self.body(body)?;
            Ok(Expr::Letrec(vars.iter().copied().zip(inits).collect(), Box::new(body)))
        })();
        self.scopes.pop();
        result
    }

    /// Like `expr`, but names a lambda after its binding for error messages.
    fn named_expr(&mut self, name: u32, e: &Sexp) -> R<Expr> {
        let e = self.expand_head(e)?;
        if self.special_of(&e) == Some("lambda") {
            let items = e.list().unwrap();
            if items.len() < 2 {
                return err("lambda: missing parameter list");
            }
            return self.lambda(display_name(name), &items[1], &items[2..]);
        }
        self.expr(&e)
    }

    fn named_let(&mut self, name: u32, bindings: &Sexp, body: &[Sexp], pos: Pos) -> R<Expr> {
        let binds = self.bindings(bindings)?;
        if !loopable(name, body) {
            // ((letrec ((name (lambda params body...))) name) inits...)
            let params = list(binds.iter().map(|(n, _)| Sexp::Sym(*n)).collect());
            let mut lambda = vec![core("lambda"), params];
            lambda.extend_from_slice(body);
            let letrec = list(vec![core("letrec"), list(vec![list(vec![Sexp::Sym(name), list(lambda)])]), Sexp::Sym(name)]);
            let mut call = vec![letrec];
            call.extend(binds.iter().map(|(_, e)| (*e).clone()));
            return self.expr(&Sexp::List(call, None, pos));
        }
        let inits = binds.iter().map(|(_, e)| self.expr(e)).collect::<R<Vec<_>>>()?;
        let params: Vec<_> = binds.iter().map(|_| self.new_var()).collect();
        let l = self.loops.len();
        self.loops.push(params.clone());
        let mut scope = vec![(name, Binding::Loop(l))];
        scope.extend(binds.iter().zip(&params).map(|((n, _), v)| (*n, Binding::Var(*v))));
        self.scopes.push(scope);
        let body = self.body(body);
        self.scopes.pop();
        Ok(Expr::Loop(l, inits, Box::new(body?)))
    }

    /// Whether `s` is the syntax `name` (`else`, `=>`, `unquote`): that
    /// identifier, or what an import calls it, not shadowed by a local
    /// binding.
    fn aux(&self, s: &Sexp, name: &str) -> bool {
        self.aux_in(s, name, self.scopes.len())
    }

    /// `aux` among the outermost `depth` scopes.
    fn aux_in(&self, s: &Sexp, name: &str, depth: usize) -> bool {
        s.sym().is_some_and(|sym| match self.resolve_in(sym, depth, self.module) {
            Resolved::Global { module, sym } => self.vm.keyword(module, sym).is_some_and(|own| reader::symbol_is(own, name)),
            Resolved::Local(_) => false,
        })
    }

    fn cond(&mut self, clauses: &[Sexp]) -> R<Expr> {
        crate::nested(|| self.cond_step(clauses))
    }

    fn cond_step(&mut self, clauses: &[Sexp]) -> R<Expr> {
        let Some((first, rest)) = clauses.split_first() else {
            return Ok(Expr::Void);
        };
        let clause = first.list().filter(|c| !c.is_empty()).ok_or_else(|| Error::new("cond: bad clause"))?;
        if self.aux(&clause[0], "else") {
            return self.seq(&clause[1..]);
        }
        if clause.len() == 1 {
            // (cond (test) rest...) => (or test (cond rest...))
            let test = self.expr(&clause[0])?;
            let rest = self.cond(rest)?;
            return Ok(self.or_exprs(test, rest));
        }
        if self.aux(&clause[1], "=>") {
            // (let ((t test)) (if t (f t) (cond rest...)))
            let test = self.expr(&clause[0])?;
            let f = self.expr(clause.get(2).ok_or_else(|| Error::new("cond: => needs a receiver"))?)?;
            let rest = self.cond(rest)?;
            let v = self.new_var();
            let call = Expr::Call(Box::new(f), vec![Expr::Local(v)], self.at(first.pos()).into());
            return Ok(Expr::Let(vec![(v, test)], Box::new(Expr::If(Box::new(Expr::Local(v)), Box::new(call), Box::new(rest)))));
        }
        let test = self.expr(&clause[0])?;
        let body = self.seq(&clause[1..])?;
        let rest = self.cond(rest)?;
        Ok(Expr::If(Box::new(test), Box::new(body), Box::new(rest)))
    }

    fn case(&mut self, items: &[Sexp]) -> R<Expr> {
        let key = self.expr(items.get(1).ok_or_else(|| Error::new("case: missing key"))?)?;
        let v = self.new_var();
        let mut result = Expr::Void;
        for clause in items[2..].iter().rev() {
            let clause = clause.list().filter(|c| !c.is_empty()).ok_or_else(|| Error::new("case: bad clause"))?;
            let body = match &clause[1..] {
                // (datums => f): f applied to the key.
                [arrow, f] if self.aux(arrow, "=>") => Expr::Call(Box::new(self.expr(f)?), vec![Expr::Local(v)], NO_POS.into()),
                body => self.seq(body)?,
            };
            if self.aux(&clause[0], "else") {
                result = body;
                continue;
            }
            let data = clause[0].list().ok_or_else(|| Error::new("case: datums must be a list"))?;
            if let Some(n) = reader::dangling_label(&clause[0]) {
                return err(format!("#{n}# refers to a datum label outside these case datums"));
            }
            let eqv = self.variable(intern_core("eqv?"))?;
            let Expr::Global(eqv) = eqv else { unreachable!() };
            let test = data.iter().rev().fold(Expr::Const(Sexp::Bool(false)), |acc, d| {
                let d = strip_sexp(d);
                // Immediates compare with eq?; numbers that may be boxed use eqv?.
                let cmp = match d {
                    Sexp::Int(i) if crate::value::Value::fixnum(i).is_none() => {
                        Expr::Call(Box::new(Expr::Global(eqv)), vec![Expr::Local(v), Expr::Const(d)], NO_POS.into())
                    }
                    Sexp::Float(_) | Sexp::Str(_) | Sexp::BigInt(_) | Sexp::Ratio(_) | Sexp::Complex(..) => {
                        Expr::Call(Box::new(Expr::Global(eqv)), vec![Expr::Local(v), Expr::Const(d)], NO_POS.into())
                    }
                    _ => Expr::Prim(Prim::EqP, vec![Expr::Local(v), Expr::Const(d)], NO_POS),
                };
                Expr::If(Box::new(cmp), Box::new(Expr::Const(Sexp::Bool(true))), Box::new(acc))
            });
            result = Expr::If(Box::new(test), Box::new(body), Box::new(result));
        }
        Ok(Expr::Let(vec![(v, key)], Box::new(result)))
    }

    fn and(&mut self, parts: &[Sexp]) -> R<Expr> {
        Ok(match parts {
            [] => Expr::Const(Sexp::Bool(true)),
            [one] => self.expr(one)?,
            _ => Expr::And(parts.iter().map(|part| self.expr(part)).collect::<R<_>>()?),
        })
    }

    fn or(&mut self, parts: &[Sexp]) -> R<Expr> {
        Ok(match parts {
            [] => Expr::Const(Sexp::Bool(false)),
            [one] => self.expr(one)?,
            _ => Expr::Or(parts.iter().map(|part| self.expr(part)).collect::<R<_>>()?),
        })
    }

    fn or_exprs(&mut self, first: Expr, rest: Expr) -> Expr {
        let v = self.new_var();
        Expr::Let(vec![(v, first)], Box::new(Expr::If(Box::new(Expr::Local(v)), Box::new(Expr::Local(v)), Box::new(rest))))
    }

    /// `(guard (var clause...) body...)`: clauses as in `cond`; without a
    /// matching clause the condition is raised again, where it was raised.
    fn guard(&mut self, spec: &Sexp, body: &[Sexp]) -> R<Expr> {
        let spec = spec.list().filter(|s| !s.is_empty()).ok_or_else(|| Error::new("guard: expected (var clause ...)"))?;
        let var_sym = spec[0].sym().ok_or_else(|| Error::new("guard: expected a variable"))?;
        // The condition's variable is in scope in the clauses.
        let catches_all = |c: &Sexp| match c.list().and_then(|c| c.first()) {
            Some(Sexp::Bool(true)) => true,
            Some(test) => test.sym() != Some(var_sym) && self.aux(test, "else"),
            None => false,
        };
        let falls_through = !spec[1..].last().is_some_and(catches_all);
        // Until the prelude defines what this expands to, `raise` will do.
        if falls_through && self.vm.lookup_global(ROOT_MODULE, intern("%raise-again")).is_some() {
            return self.expr(&guard_raising_again(var_sym, &spec[1..], body));
        }
        let body = self.body(body)?;
        let var = self.new_var();
        self.scopes.push(vec![(var_sym, Binding::Var(var))]);
        let mut clauses = spec[1..].to_vec();
        clauses.push(list(vec![core("else"), list(vec![core("raise"), Sexp::Sym(var_sym)])]));
        let handler = self.cond(&clauses);
        self.scopes.pop();
        Ok(Expr::Guard { var, body: Box::new(body), handler: Box::new(handler?) })
    }

    // ----- match -----

    /// `(match e [pattern body ...] [pattern #:when guard body ...] ...)` as a
    /// `cond` over inline tests; bindings are accessor expressions on the
    /// subject, bound with `let*` once a clause's tests pass.
    fn match_form(&mut self, items: &[Sexp]) -> R<Sexp> {
        let subject = items.get(1).ok_or_else(|| Error::new("match: missing subject"))?;
        let v = Sexp::Sym(make_alias(intern("subject"), 0, ROOT_MODULE));
        let mut clauses = vec![core("cond")];
        for clause in &items[2..] {
            let parts = clause.list().filter(|p| !p.is_empty()).ok_or_else(|| Error::new("match: clause must be [pattern body ...]"))?;
            let (guard, body) = match &parts[1..] {
                [Sexp::Keyword(k), g, body @ ..] if &*symbol_name(*k) == "when" => (Some(g.clone()), body),
                body => (None, body),
            };
            let mut tests = vec![core("and")];
            let mut binds = Vec::new();
            self.pattern(&parts[0], v.clone(), &mut tests, &mut binds)?;
            let let_binds = list(binds.into_iter().map(|(name, e)| list(vec![name, e])).collect());
            if let Some(g) = guard {
                tests.push(list(vec![core("let*"), let_binds.clone(), g]));
            }
            let mut b = vec![core("let*"), let_binds];
            b.extend(body.iter().cloned());
            if body.is_empty() {
                b.push(list(vec![core("void")]));
            }
            clauses.push(list(vec![list(tests), list(b)]));
        }
        clauses.push(list(vec![core("else"), list(vec![core("%match-error"), v.clone()])]));
        Ok(list(vec![core("let"), list(vec![list(vec![v, subject.clone()])]), list(clauses)]))
    }

    fn pattern(&mut self, p: &Sexp, acc: Sexp, tests: &mut Vec<Sexp>, binds: &mut Vec<(Sexp, Sexp)>) -> R<()> {
        crate::nested(|| self.pattern_step(p, acc, tests, binds))
    }

    fn pattern_step(&mut self, p: &Sexp, acc: Sexp, tests: &mut Vec<Sexp>, binds: &mut Vec<(Sexp, Sexp)>) -> R<()> {
        let call = |f: &str, args: Vec<Sexp>| list([vec![core(f)], args].concat());
        match p {
            Sexp::Sym(s) => match &*symbol_name(strip(*s)) {
                "_" => {}
                "..." => return err("match: misplaced ..."),
                _ => {
                    if binds.iter().any(|(b, _)| b == p) {
                        return err(format!("match: duplicate pattern variable {}", display_name(*s)));
                    }
                    binds.push((p.clone(), acc));
                }
            },
            Sexp::Vector(items) => self.vector_pattern(items, acc, tests, binds)?,
            Sexp::List(items, tail, _) => {
                let head = items.first().and_then(Sexp::sym).map(|h| symbol_name(strip(h)));
                match (head.as_deref(), tail) {
                    (Some("quote"), None) => tests.push(call("equal?", vec![acc, p.clone()])),
                    (Some("?"), None) if items.len() >= 2 => {
                        tests.push(list(vec![items[1].clone(), acc.clone()]));
                        for sub in &items[2..] {
                            self.pattern(sub, acc.clone(), tests, binds)?;
                        }
                    }
                    (Some("and"), None) => {
                        for sub in &items[1..] {
                            self.pattern(sub, acc.clone(), tests, binds)?;
                        }
                    }
                    (Some(op @ ("or" | "not")), None) => {
                        let mut alternatives = vec![core(if op == "or" { "or" } else { "and" })];
                        for sub in &items[1..] {
                            let mut t = vec![core("and")];
                            let mut b = Vec::new();
                            self.pattern(sub, acc.clone(), &mut t, &mut b)?;
                            if !b.is_empty() {
                                return err(format!("match: {op} patterns cannot bind variables"));
                            }
                            alternatives.push(list(t));
                        }
                        let test = list(alternatives);
                        tests.push(if op == "not" { call("not", vec![test]) } else { test });
                    }
                    (Some("cons"), None) if items.len() == 3 => {
                        tests.push(call("pair?", vec![acc.clone()]));
                        self.pattern(&items[1], call("car", vec![acc.clone()]), tests, binds)?;
                        self.pattern(&items[2], call("cdr", vec![acc]), tests, binds)?;
                    }
                    (Some("list"), None) => self.list_pattern(&items[1..], None, acc, tests, binds)?,
                    (Some("vector"), None) => self.vector_pattern(&items[1..], acc, tests, binds)?,
                    (Some(_), None) if self.record_pattern(&items[0], items.len() - 1) => {
                        let rtd = items[0].clone();
                        tests.push(call("%record?", vec![acc.clone(), rtd.clone()]));
                        for (i, sub) in items[1..].iter().enumerate() {
                            let field = call("%record-ref", vec![acc.clone(), rtd.clone(), Sexp::Int(i as i64)]);
                            self.pattern(sub, field, tests, binds)?;
                        }
                    }
                    _ => self.list_pattern(items, tail.as_deref(), acc, tests, binds)?,
                }
            }
            literal => tests.push(call("equal?", vec![acc, literal.clone()])),
        }
        Ok(())
    }

    fn record_pattern(&mut self, head: &Sexp, nfields: usize) -> bool {
        let Some(sym) = head.sym() else { return false };
        match self.resolve(sym) {
            Resolved::Global { module, sym } => match self.vm.lookup_global(module, sym) {
                Some(GlobalBinding::Var(g)) => self.vm.record_types.get(&g) == Some(&nfields),
                _ => false,
            },
            Resolved::Local(_) => false,
        }
    }

    fn list_pattern(
        &mut self,
        items: &[Sexp],
        tail: Option<&Sexp>,
        acc: Sexp,
        tests: &mut Vec<Sexp>,
        binds: &mut Vec<(Sexp, Sexp)>,
    ) -> R<()> {
        let call = |f: &str, args: Vec<Sexp>| list([vec![core(f)], args].concat());
        // The tail after `i` elements: at most 7 `cdr`s, on `list-tail` past
        // 8, not `i` nested `cdr`s each element's tests would repeat (code
        // quadratic in the length).
        let tail_at = |i: usize| {
            let base = if i < 8 { acc.clone() } else { call("list-tail", vec![acc.clone(), Sexp::Int((i - i % 8) as i64)]) };
            (0..i % 8).fold(base, |c, _| call("cdr", vec![c]))
        };
        for (i, item) in items.iter().enumerate() {
            let cur = tail_at(i);
            if items.get(i + 1).is_some_and(|n| n.is_sym("...")) {
                if i + 2 != items.len() || tail.is_some() {
                    return err("match: ... must end the list pattern");
                }
                // Every remaining element matches `item`; variables bind to lists.
                let x = Sexp::Sym(make_alias(intern("x"), 0, ROOT_MODULE));
                let mut t = vec![core("and")];
                let mut b = Vec::new();
                self.pattern(item, x.clone(), &mut t, &mut b)?;
                let lambda = |body: Sexp| list(vec![core("lambda"), list(vec![x.clone()]), body]);
                tests.push(call("%list-all?", vec![lambda(list(t)), cur.clone()]));
                for (name, e) in b {
                    binds.push((name, call("map", vec![lambda(e), cur.clone()])));
                }
                return Ok(());
            }
            tests.push(call("pair?", vec![cur.clone()]));
            self.pattern(item, call("car", vec![cur]), tests, binds)?;
        }
        let cur = tail_at(items.len());
        match tail {
            Some(t) => self.pattern(t, cur, tests, binds),
            None => {
                tests.push(call("null?", vec![cur]));
                Ok(())
            }
        }
    }

    fn vector_pattern(&mut self, items: &[Sexp], acc: Sexp, tests: &mut Vec<Sexp>, binds: &mut Vec<(Sexp, Sexp)>) -> R<()> {
        let call = |f: &str, args: Vec<Sexp>| list([vec![core(f)], args].concat());
        tests.push(call("vector?", vec![acc.clone()]));
        tests.push(call("=", vec![call("vector-length", vec![acc.clone()]), Sexp::Int(items.len() as i64)]));
        for (i, item) in items.iter().enumerate() {
            self.pattern(item, call("vector-ref", vec![acc.clone(), Sexp::Int(i as i64)]), tests, binds)?;
        }
        Ok(())
    }

    // ----- code generation -----

    fn generate(&mut self, f: FnId) -> R<u32> {
        let body = self.funcs[f].body.take().expect("function body");
        if self.assigns {
            optimize::resumed(&body).into_iter().for_each(|v| self.vars[v].shared = true);
        }
        let mut g = Gen::default();
        let info = &self.funcs[f];
        let (params, rest, free, name) = (info.params.clone(), info.rest, info.free.clone(), info.name.clone());
        let (pos, param_names, doc, file, definition) = (info.pos, info.param_names.clone(), info.doc.clone(), info.file, info.definition);
        for p in params.iter().chain(rest.iter()) {
            let r = g.alloc();
            g.locs.insert(*p, Loc::Reg(r));
        }
        if free.len() > usize::from(u16::MAX) {
            return err(format!("{name}: captures more than {} variables", u16::MAX));
        }
        for (i, v) in free.iter().enumerate() {
            g.locs.insert(*v, Loc::Cap(i as u16));
        }
        for p in params.iter().chain(rest.iter()) {
            if self.boxed(*p) {
                let Loc::Reg(r) = g.locs[p] else { unreachable!() };
                g.emit(Op::MkBox { r });
            }
        }
        self.expr_to(&mut g, &body, Dest::Return, &[])?;
        // Parameters and call arguments each take a register, so their
        // counts fit a `Reg` when the frame does.
        let frame_size = Reg::try_from(g.max)
            .map_err(|_| Error::new(format!("{name}: needs more than {} registers for its variables and temporaries", Reg::MAX)))?;
        let code = Code {
            handle: std::cell::Cell::new(crate::value::Value::VOID),
            name,
            ops: g.ops.into(),
            consts: g.consts,
            nparams: params.len() as u16,
            rest: rest.is_some(),
            frame_size: frame_size.max(1),
            // Set where the closure is made (`Vm::set_captures`), once its
            // maker's registers are known; as many now, so that what the
            // code is charged is what it holds.
            captures: vec![CapSrc::Cap(0); free.len()].into(),
            file,
            spans: g.spans.into(),
            inlines: if g.inline_sites.is_empty() {
                None
            } else {
                Some(Rc::new(InlineMap { scopes: g.inline_scopes.into_boxed_slice(), sites: g.inline_sites.into_boxed_slice() }))
            },
            pos,
            params: param_names.into(),
            doc,
            jit: Default::default(),
            generation: self.vm.modules[self.module as usize].generation,
            evaluated_in: self.funcs[f].parent.is_none().then_some(self.module),
            definition,
            inline: Default::default(),
            uses: Box::default(),
            charged: None,
        };
        self.vm.add_code(code)
    }

    fn boxed(&self, v: VarId) -> bool {
        self.vars[v].shared || self.vars[v].assigned && self.vars[v].captured
    }

    fn constant(&mut self, g: &mut Gen, s: &Sexp, dst: Reg) {
        if let Sexp::Int(i) = s
            && let Ok(i) = i32::try_from(*i)
        {
            g.emit(Op::LoadI { dst, i });
            return;
        }
        let v = self.vm.constant_metered(s, &self.meter);
        let k = g.const_idx(v);
        g.emit(Op::LoadK { dst, k });
    }

    /// Register holding `e`'s value, avoiding a move for unboxed locals.
    fn operand(&mut self, g: &mut Gen, e: &Expr) -> R<Reg> {
        if let Expr::Local(v) = e
            && let Some(Loc::Reg(r)) = g.locs.get(v)
            && !self.boxed(*v)
        {
            return Ok(*r);
        }
        let r = g.alloc();
        self.expr_to(g, e, Dest::Reg(r), &[])?;
        Ok(r)
    }

    fn expr_to(&mut self, g: &mut Gen, e: &Expr, dest: Dest, tails: &[LoopId]) -> R<()> {
        let mark = g.next;
        let result = match e {
            Expr::Const(_) | Expr::Object(_) | Expr::Void | Expr::Local(_) | Expr::Global(_) => self.expr_inner(g, e, dest, tails),
            _ => crate::nested(|| self.expr_inner(g, e, dest, tails)),
        };
        g.next = mark;
        result
    }

    fn expr_inner(&mut self, g: &mut Gen, e: &Expr, dest: Dest, tails: &[LoopId]) -> R<()> {
        match e {
            Expr::Const(s) => {
                if !matches!(dest, Dest::Effect) {
                    let r = g.target(dest);
                    self.constant(g, s, r);
                    g.finish(r, dest);
                }
            }
            Expr::Void => self.void_result(g, dest),
            Expr::Inlined { name, site, body } => {
                g.flush_inline_site(false);
                let parent = g.scope;
                let id = g.inline_scopes.len() as u32;
                g.inline_scopes.push(InlineScope { name: name.clone(), parent, call_pos: site.pos, tail: site.tail });
                g.scope = Some(id);
                self.expr_to(g, body, dest, tails)?;
                g.flush_inline_site(false);
                g.scope = parent;
            }
            Expr::Tick(body) => {
                // A counted forward edge uses the same interpreter/JIT poll
                // as a loop back edge, without introducing another opcode.
                g.emit(Op::Loop { t: g.ops.len() as u32 + 1 });
                self.expr_to(g, body, dest, tails)?;
            }
            Expr::Object(v) => {
                if !matches!(dest, Dest::Effect) {
                    let r = g.target(dest);
                    let k = g.const_idx(*v);
                    g.emit(Op::LoadK { dst: r, k });
                    g.finish(r, dest);
                }
            }
            Expr::Local(v) => {
                if matches!(dest, Dest::Effect) {
                    return Ok(());
                }
                let boxed = self.boxed(*v);
                match g.locs[v] {
                    Loc::Reg(r) if !boxed => g.finish(r, dest),
                    Loc::Reg(r) => {
                        let d = g.target(dest);
                        g.emit(Op::Unbox { dst: d, r });
                        g.finish(d, dest);
                    }
                    Loc::Cap(i) => {
                        let d = g.target(dest);
                        g.emit(if boxed { Op::GetCB { dst: d, i } } else { Op::GetC { dst: d, i } });
                        g.finish(d, dest);
                    }
                }
            }
            Expr::Global(gi) => {
                let d = g.target(dest);
                g.emit(Op::GetG { dst: d, g: *gi });
                g.finish(d, dest);
            }
            Expr::SetLocal(v, value) => {
                let boxed = self.boxed(*v);
                match g.locs[v] {
                    Loc::Reg(r) if !boxed => self.expr_to(g, value, Dest::Reg(r), &[])?,
                    Loc::Reg(r) => {
                        let x = self.operand(g, value)?;
                        g.emit(Op::SetBox { r, src: x });
                    }
                    Loc::Cap(i) => {
                        let x = self.operand(g, value)?;
                        g.emit(Op::SetCB { i, src: x });
                    }
                }
                self.void_result(g, dest);
            }
            Expr::SetGlobal(gi, value) | Expr::DefGlobal(gi, value) => {
                let x = self.operand(g, value)?;
                g.emit(Op::SetG { g: *gi, src: x });
                self.void_result(g, dest);
            }
            Expr::If(c, t, f) => {
                let (c, t, f) = match &**c {
                    Expr::Prim(Prim::Not, args, _) => (&args[0], f, t),
                    _ => (&**c, t, f),
                };
                let else_jumps = self.test(g, c)?;
                self.expr_to(g, t, dest, tails)?;
                let end = (!matches!(dest, Dest::Return)).then(|| g.emit_jump());
                g.patch_all(&else_jumps);
                self.expr_to(g, f, dest, tails)?;
                if let Some(end) = end {
                    g.patch_all(&[end]);
                }
            }
            Expr::And(es) => {
                let (last, init) = es.split_last().expect("non-empty conjunction");
                let false_value = Expr::Const(Sexp::Bool(false));
                let mut false_jumps = Vec::new();
                let mut end_jumps = Vec::new();
                for e in init {
                    if let Expr::Prim(Prim::Not, args, _) = e {
                        // As for If, invert the branches, not the comparison result.
                        let continue_jumps = self.test(g, &args[0])?;
                        self.expr_to(g, &false_value, dest, &[])?;
                        if !matches!(dest, Dest::Return) {
                            end_jumps.push(g.emit_jump());
                        }
                        g.patch_all(&continue_jumps);
                    } else {
                        false_jumps.extend(self.test(g, e)?);
                    }
                }
                self.expr_to(g, last, dest, tails)?;
                if !false_jumps.is_empty() {
                    if !matches!(dest, Dest::Return) {
                        end_jumps.push(g.emit_jump());
                    }
                    g.patch_all(&false_jumps);
                    self.expr_to(g, &false_value, dest, &[])?;
                }
                g.patch_all(&end_jumps);
            }
            Expr::Or(es) => {
                let (last, init) = es.split_last().expect("non-empty disjunction");
                let r = g.alloc();
                let mut end_jumps = Vec::new();
                for e in init {
                    self.expr_to(g, e, Dest::Reg(r), &[])?;
                    let next = g.ops.len();
                    g.emit(Op::Jf { c: r, t: 0 });
                    g.finish(r, dest);
                    if !matches!(dest, Dest::Return) {
                        end_jumps.push(g.emit_jump());
                    }
                    g.patch_all(&[next]);
                }
                self.expr_to(g, last, dest, tails)?;
                g.patch_all(&end_jumps);
            }
            Expr::Seq(es) => {
                let (last, init) = es.split_last().expect("non-empty sequence");
                for e in init {
                    self.expr_to(g, e, Dest::Effect, &[])?;
                }
                self.expr_to(g, last, dest, tails)?;
            }
            Expr::Lambda(f) => {
                let code = self.generate(*f)?;
                let captures = self.funcs[*f]
                    .free
                    .iter()
                    .map(|v| match g.locs[v] {
                        Loc::Reg(r) => CapSrc::Reg(r),
                        Loc::Cap(i) => CapSrc::Cap(i),
                    })
                    .collect();
                self.vm.set_captures(code, captures);
                if !matches!(dest, Dest::Effect) {
                    let d = g.target(dest);
                    g.emit(Op::Closure { dst: d, code });
                    g.finish(d, dest);
                }
            }
            Expr::Call(f, args, site) => {
                let saved = g.at(site.pos);
                // For global callees, use the destination as the call base when it
                // is the topmost register, so the result needs no move. The callee
                // is only stored at call time, so the destination (which may be a
                // variable read by the arguments) is not clobbered early.
                let base = match dest {
                    Dest::Reg(d) if u32::from(d) + 1 == g.next && matches!(**f, Expr::Global(_)) => d,
                    _ => g.alloc(),
                };
                let global = match **f {
                    Expr::Global(gi) => Some(gi),
                    _ => {
                        self.expr_to(g, f, Dest::Reg(base), &[])?;
                        None
                    }
                };
                for a in args {
                    let slot = g.alloc();
                    self.expr_to(g, a, Dest::Reg(slot), &[])?;
                }
                let n = args.len() as u16;
                let tail = matches!(dest, Dest::Return);
                g.emit_call(
                    match (global, tail) {
                        (Some(gi), true) => Op::TailCallG { base, n, g: gi },
                        (Some(gi), false) => Op::CallG { base, n, g: gi },
                        (None, true) => Op::TailCall { base, n },
                        (None, false) => Op::Call { base, n },
                    },
                    site.tail && !tail,
                );
                if !tail {
                    g.finish(base, dest);
                }
                g.pos = saved;
            }
            Expr::Prim(p, args, pos) => {
                let saved = g.at(*pos);
                self.prim(g, *p, args, dest)?;
                g.pos = saved;
            }
            Expr::Let(bindings, body) => {
                for (v, init) in bindings {
                    let r = g.alloc();
                    self.expr_to(g, init, Dest::Reg(r), &[])?;
                    g.locs.insert(*v, Loc::Reg(r));
                    if self.boxed(*v) {
                        g.emit(Op::MkBox { r });
                    }
                }
                self.expr_to(g, body, dest, tails)?;
            }
            Expr::Letrec(bindings, body) => {
                for (v, _) in bindings {
                    let r = g.alloc();
                    g.locs.insert(*v, Loc::Reg(r));
                    if self.boxed(*v) {
                        self.constant(g, &Sexp::Bool(false), r);
                        g.emit(Op::MkBox { r });
                    }
                }
                for (v, init) in bindings {
                    let Loc::Reg(r) = g.locs[v] else { unreachable!() };
                    if self.boxed(*v) {
                        let x = self.operand(g, init)?;
                        g.emit(Op::SetBox { r, src: x });
                    } else {
                        self.expr_to(g, init, Dest::Reg(r), &[])?;
                    }
                }
                self.expr_to(g, body, dest, tails)?;
            }
            Expr::Loop(l, inits, body) => {
                let params = self.loops[*l].clone();
                let regs: Vec<Reg> = params.iter().map(|_| g.alloc()).collect();
                for (init, r) in inits.iter().zip(&regs) {
                    self.expr_to(g, init, Dest::Reg(*r), &[])?;
                }
                for (v, r) in params.iter().zip(&regs) {
                    g.locs.insert(*v, Loc::Reg(*r));
                }
                let head = g.ops.len() as u32;
                for (v, r) in params.iter().zip(&regs) {
                    if self.boxed(*v) {
                        g.emit(Op::MkBox { r: *r });
                    }
                }
                g.loops.insert(*l, (head, regs));
                let mut inner = tails.to_vec();
                inner.push(*l);
                self.expr_to(g, body, dest, &inner)?;
            }
            Expr::LoopCall(l, args) => {
                if !tails.contains(l) {
                    return err("internal error: loop call outside tail position");
                }
                let (head, regs) = g.loops[l].clone();
                if regs.len() != args.len() {
                    return err(format!("loop expects {} arguments, got {}", regs.len(), args.len()));
                }
                // Evaluate all arguments before assigning (parallel assignment).
                let temps: Vec<Reg> = args.iter().map(|a| self.operand(g, a)).collect::<R<_>>()?;
                let staged: Vec<Reg> = temps
                    .iter()
                    .zip(&regs)
                    .map(|(t, r)| {
                        if t == r || !regs.contains(t) {
                            *t
                        } else {
                            let s = g.alloc();
                            g.emit(Op::Mov { dst: s, src: *t });
                            s
                        }
                    })
                    .collect();
                for (s, r) in staged.iter().zip(&regs) {
                    if s != r {
                        g.emit(Op::Mov { dst: *r, src: *s });
                    }
                }
                g.emit(Op::Loop { t: head });
            }
            Expr::Capture(try_) => {
                let k = g.alloc();
                g.emit(Op::Capture { dst: k, try_: *try_ });
                g.finish(k, dest);
            }
            Expr::Escape(f, pos) => {
                let saved = g.at(*pos);
                let res = g.alloc();
                let base = g.alloc();
                let k = g.alloc();
                g.emit(Op::PushEscape { k, dst: res, t: 0 });
                let push = g.ops.len() - 1;
                self.expr_to(g, f, Dest::Reg(base), &[])?;
                g.emit(Op::Call { base, n: 1 });
                g.emit(Op::Mov { dst: res, src: base });
                g.emit(Op::PopHandler);
                let here = g.ops.len() as u32;
                if let Op::PushEscape { t, .. } = &mut g.ops[push] {
                    *t = here;
                }
                g.finish(res, dest);
                g.pos = saved;
            }
            Expr::Guard { var, body, handler } => {
                let res = g.alloc();
                let cond = g.alloc();
                g.emit(Op::PushHandler { dst: cond, t: 0 });
                let push = g.ops.len() - 1;
                self.expr_to(g, body, Dest::Reg(res), &[])?;
                g.emit(Op::PopHandler);
                let end = g.emit_jump();
                let here = g.ops.len() as u32;
                if let Op::PushHandler { t, .. } = &mut g.ops[push] {
                    *t = here;
                }
                g.locs.insert(*var, Loc::Reg(cond));
                if self.boxed(*var) {
                    g.emit(Op::MkBox { r: cond });
                }
                self.expr_to(g, handler, Dest::Reg(res), &[])?;
                g.patch_all(&[end]);
                g.finish(res, dest);
            }
        }
        Ok(())
    }

    fn void_result(&mut self, g: &mut Gen, dest: Dest) {
        if !matches!(dest, Dest::Effect) {
            let r = g.target(dest);
            let k = g.const_idx(crate::value::Value::VOID);
            g.emit(Op::LoadK { dst: r, k });
            g.finish(r, dest);
        }
    }

    fn prim(&mut self, g: &mut Gen, p: Prim, args: &[Expr], dest: Dest) -> R<()> {
        // (+ x k) / (- x k) / (+ k x) with a small constant.
        // Keep subtraction distinct so (- x i64::MIN) never overflows negation,
        // (- -0.0 0) preserves -0.0, and type errors name `-`.
        enum ImmOp {
            Add,
            Sub,
        }
        let imm_op = match (p, args) {
            (Prim::Add, [a, Expr::Const(Sexp::Int(k))]) | (Prim::Add, [Expr::Const(Sexp::Int(k)), a]) => {
                i16::try_from(*k).ok().map(|i| (a, ImmOp::Add, i))
            }
            (Prim::Sub, [a, Expr::Const(Sexp::Int(k))]) => i16::try_from(*k).ok().map(|i| (a, ImmOp::Sub, i)),
            _ => None,
        };
        if let Some((a, op, i)) = imm_op {
            let a = self.operand(g, a)?;
            let d = g.target(dest);
            g.emit(match op {
                ImmOp::Add => Op::AddI { dst: d, a, i },
                ImmOp::Sub => Op::SubI { dst: d, a, i },
            });
            g.finish(d, dest);
            return Ok(());
        }
        let regs = args.iter().map(|a| self.operand(g, a)).collect::<R<Vec<_>>>()?;
        if p == Prim::VSet {
            g.emit(Op::VSet { v: regs[0], i: regs[1], x: regs[2] });
            self.void_result(g, dest);
            return Ok(());
        }
        let d = g.target(dest);
        let (a, b) = (regs[0], regs.get(1).copied().unwrap_or(0));
        g.emit(match p {
            Prim::Add => Op::Add { dst: d, a, b },
            Prim::Sub => Op::Sub { dst: d, a, b },
            Prim::Mul => Op::Mul { dst: d, a, b },
            Prim::Quo => Op::Quo { dst: d, a, b },
            Prim::Rem => Op::Rem { dst: d, a, b },
            Prim::Mod => Op::Mod { dst: d, a, b },
            Prim::Lt => Op::Lt { dst: d, a, b },
            Prim::Gt => Op::Lt { dst: d, a: b, b: a },
            Prim::Le => Op::Le { dst: d, a, b },
            Prim::Ge => Op::Le { dst: d, a: b, b: a },
            Prim::NumEq => Op::NumEq { dst: d, a, b },
            Prim::Car => Op::Car { dst: d, a },
            Prim::Cdr => Op::Cdr { dst: d, a },
            Prim::Cons => Op::Cons { dst: d, a, b },
            Prim::NullP => Op::NullP { dst: d, a },
            Prim::PairP => Op::PairP { dst: d, a },
            Prim::Not => Op::Not { dst: d, a },
            Prim::EqP => Op::EqP { dst: d, a, b },
            Prim::VRef => Op::VRef { dst: d, v: a, i: b },
            Prim::VSet => unreachable!(),
        });
        g.finish(d, dest);
        Ok(())
    }

    /// Emit a test that falls through when `c` is true; returns the jumps
    /// taken when it is false, to be patched to the else branch.
    fn test(&mut self, g: &mut Gen, c: &Expr) -> R<Vec<usize>> {
        match c {
            Expr::If(..) | Expr::And(_) | Expr::Or(_) => crate::nested(|| self.test_step(g, c)),
            _ => self.test_step(g, c),
        }
    }

    fn test_step(&mut self, g: &mut Gen, c: &Expr) -> R<Vec<usize>> {
        let mark = g.next;
        let saved = g.pos;
        if let Expr::Prim(_, _, pos) = c {
            g.at(*pos);
        }
        let jumps = match c {
            Expr::Const(Sexp::Bool(true)) => vec![],
            Expr::Prim(p @ (Prim::Lt | Prim::Gt | Prim::NumEq), args, _) if matches!(&args[1], Expr::Const(Sexp::Int(k)) if i16::try_from(*k).is_ok()) =>
            {
                let Expr::Const(Sexp::Int(k)) = args[1] else { unreachable!() };
                let a = self.operand(g, &args[0])?;
                let i = k as i16;
                g.emit(match p {
                    Prim::Lt => Op::JNLtI { a, i, t: 0 },
                    Prim::Gt => Op::JNGtI { a, i, t: 0 },
                    _ => Op::JNEqI { a, i, t: 0 },
                });
                vec![g.ops.len() - 1]
            }
            Expr::Prim(p @ (Prim::Lt | Prim::Gt | Prim::Le | Prim::Ge | Prim::NumEq | Prim::EqP), args, _) => {
                let a = self.operand(g, &args[0])?;
                let b = self.operand(g, &args[1])?;
                g.emit(match p {
                    Prim::Lt => Op::JNLt { a, b, t: 0 },
                    Prim::Gt => Op::JNLt { a: b, b: a, t: 0 },
                    Prim::Le => Op::JNLe { a, b, t: 0 },
                    Prim::Ge => Op::JNLe { a: b, b: a, t: 0 },
                    Prim::NumEq => Op::JNNumEq { a, b, t: 0 },
                    _ => Op::JNEq { a, b, t: 0 },
                });
                vec![g.ops.len() - 1]
            }
            Expr::Prim(p @ (Prim::NullP | Prim::PairP), args, _) => {
                let a = self.operand(g, &args[0])?;
                g.emit(if *p == Prim::NullP { Op::JNNull { a, t: 0 } } else { Op::JNPair { a, t: 0 } });
                vec![g.ops.len() - 1]
            }
            Expr::Prim(Prim::Not, args, _) => {
                let a = self.operand(g, &args[0])?;
                g.emit(Op::Jt { c: a, t: 0 });
                vec![g.ops.len() - 1]
            }
            Expr::And(es) => {
                let mut jumps = Vec::new();
                for e in es {
                    jumps.extend(self.test(g, e)?);
                }
                jumps
            }
            // Both failures go to else without materializing a boolean.
            Expr::If(a, b, f) if matches!(**f, Expr::Const(Sexp::Bool(false))) => {
                let mut jumps = self.test(g, a)?;
                jumps.extend(self.test(g, b)?);
                jumps
            }
            // Either success falls through, likewise (`case` tests are
            // built this way): on `a` jump over `f`'s test to the fall-
            // through, on its failure run that test.
            Expr::If(a, t, f) if matches!(**t, Expr::Const(Sexp::Bool(true))) => {
                let false_jumps = self.test(g, a)?;
                let true_jump = g.emit_jump();
                g.patch_all(&false_jumps);
                let jumps = self.test(g, f)?;
                g.patch_all(&[true_jump]);
                jumps
            }
            Expr::Or(es) => {
                let (last, init) = es.split_last().expect("non-empty disjunction");
                let mut true_jumps = Vec::new();
                for e in init {
                    let false_jumps = self.test(g, e)?;
                    true_jumps.push(g.emit_jump());
                    g.patch_all(&false_jumps);
                }
                let jumps = self.test(g, last)?;
                g.patch_all(&true_jumps);
                jumps
            }
            _ => {
                let r = self.operand(g, c)?;
                g.emit(Op::Jf { c: r, t: 0 });
                vec![g.ops.len() - 1]
            }
        };
        g.next = mark;
        g.pos = saved;
        Ok(jumps)
    }
}

trait OrVoid {
    fn or_void(self) -> Expr;
}
impl OrVoid for Expr {
    fn or_void(self) -> Expr {
        if matches!(&self, Expr::Seq(v) if v.is_empty()) { Expr::Void } else { self }
    }
}

/// Like `Sexp`, use an iterative fallback for deeply nested expressions.
impl Drop for Expr {
    #[inline]
    fn drop(&mut self) {
        if matches!(self, Expr::Const(_) | Expr::Object(_) | Expr::Local(_) | Expr::Global(_) | Expr::Lambda(_) | Expr::Void)
            || stacker::remaining_stack().is_some_and(|remaining| remaining >= crate::STACK_RED_ZONE)
        {
            return;
        }
        drop_expr(self);
    }
}

#[cold]
#[inline(never)]
fn drop_expr(e: &mut Expr) {
    fn detach(e: &mut Expr, stack: &mut Vec<Expr>) {
        let mut take = |x: &mut Expr| {
            if !matches!(x, Expr::Const(_) | Expr::Object(_) | Expr::Local(_) | Expr::Global(_) | Expr::Lambda(_) | Expr::Void) {
                stack.push(std::mem::replace(x, Expr::Void));
            }
        };
        match e {
            Expr::SetLocal(_, x) | Expr::SetGlobal(_, x) | Expr::DefGlobal(_, x) | Expr::Escape(x, _) | Expr::Tick(x) => take(x),
            Expr::Inlined { body, .. } => take(body),
            Expr::If(c, t, f) => [c, t, f].into_iter().for_each(|x| take(x)),
            // Draining prevents the processed node's drop from scanning its children again.
            Expr::And(xs) | Expr::Or(xs) | Expr::Seq(xs) | Expr::Prim(_, xs, _) | Expr::LoopCall(_, xs) => {
                xs.drain(..).for_each(|mut x| take(&mut x))
            }
            Expr::Call(f, xs, _) | Expr::Loop(_, xs, f) => {
                take(f);
                xs.drain(..).for_each(|mut x| take(&mut x));
            }
            Expr::Let(bs, body) | Expr::Letrec(bs, body) => {
                take(body);
                bs.drain(..).for_each(|(_, mut x)| take(&mut x));
            }
            Expr::Guard { body, handler, .. } => {
                take(body);
                take(handler);
            }
            Expr::Const(_) | Expr::Object(_) | Expr::Local(_) | Expr::Global(_) | Expr::Lambda(_) | Expr::Capture(_) | Expr::Void => {}
        }
    }
    let mut stack = Vec::new();
    detach(e, &mut stack);
    while let Some(mut e) = stack.pop() {
        detach(&mut e, &mut stack);
    }
}

fn intern_core(name: &str) -> u32 {
    core(name).sym().unwrap()
}

enum PrimForm {
    Direct(Prim),
    Fold(Prim),
    Negate,
    Zero,
}

fn prim_form(name: &str, nargs: usize) -> Option<PrimForm> {
    match (name, nargs) {
        ("+" | "*", n) if n > 2 => Some(PrimForm::Fold(prim(name, 2)?)),
        ("-", 1) => Some(PrimForm::Negate),
        ("zero?", 1) => Some(PrimForm::Zero),
        _ => prim(name, nargs).map(PrimForm::Direct),
    }
}

/// What an inlined procedure's parameter stands for (`Binding::Subst`).
struct Subst {
    /// A lambda, called in place, or a constant.
    form: Sexp,
    /// For a lambda: the variable holding it made as a procedure, if `used`.
    var: Option<VarId>,
    used: Cell<bool>,
}

/// A procedure argument to an inlined call (`Compiler::procedure_arg`).
enum ProcArg {
    /// A lambda written there.
    Lambda,
    /// One passed on by an enclosing inlined call.
    Passed(Rc<Subst>),
}

/// Inlined calls nest at most this deep (`map` inlines `%map1`; a lambda
/// passed to it may call `map` again).
const MAX_INLINING: usize = 4;
/// Definitions larger than this (in nodes) are not inlined.
const MAX_INLINE_SIZE: usize = 80;

/// A small procedure defined at the root module's top level, for inlining
/// calls that pass it lambdas (`Compiler::inline_call`). Renamed as a
/// macro's template is: its free identifiers keep meaning the root module's
/// bindings, and those it binds cannot capture the caller's. Nested copies
/// share these names; each shadows the enclosing one, as a lexical scope.
#[derive(Debug)]
pub(crate) struct Inline {
    params: Vec<u32>,
    rest: Option<u32>,
    body: Vec<Sexp>,
}

impl Inline {
    /// The template of `(define (name param ...) body ...)`: none for a
    /// definition that assigns (its parameters would need to be variables),
    /// refers to itself (inlining would not end) or is large.
    fn of(form: &Sexp) -> Option<Inline> {
        let (name, Definiens::Procedure(params, body)) = define_parts(form.list()?).ok()? else { return None };
        let (params, rest) = match &params {
            Sexp::Sym(r) => (vec![], Some(*r)),
            Sexp::List(items, tail, _) => {
                let rest = match tail.as_deref() {
                    Some(t) => Some(t.sym()?),
                    None => None,
                };
                (items.iter().map(Sexp::sym).collect::<Option<_>>()?, rest)
            }
            _ => return None,
        };
        let body = match body {
            [Sexp::Str(_), rest @ ..] if !rest.is_empty() => rest,
            body => body,
        };
        fn size(s: &Sexp, name: u32) -> Option<usize> {
            match s {
                Sexp::Sym(x) if *x == name || special_form(*x) == Some("set!") => None,
                Sexp::List(items, tail, _) => items.iter().chain(tail.as_deref()).try_fold(1, |n, i| Some(n + size(i, name)?)),
                Sexp::Vector(items) | Sexp::Dict(items) | Sexp::Set(items) => items.iter().try_fold(1, |n, i| Some(n + size(i, name)?)),
                _ => Some(1),
            }
        }
        let n = body.iter().try_fold(0, |n, f| Some(n + size(f, name)?))?;
        if n > MAX_INLINE_SIZE {
            return None;
        }
        let mut renames = FxHashMap::default();
        let mut alias = |sym: u32| *renames.entry(sym).or_insert_with(|| make_alias(sym, 0, ROOT_MODULE));
        let (params, rest) = (params.into_iter().map(&mut alias).collect(), rest.map(&mut alias));
        Some(Inline { params, rest, body: body.iter().map(|f| rename(f, &mut alias)).collect() })
    }
}

/// `s` with each symbol replaced by its `alias` (see `Inline`). Its
/// positions are in another file, so they are dropped.
fn rename(s: &Sexp, alias: &mut impl FnMut(u32) -> u32) -> Sexp {
    match s {
        Sexp::Sym(x) => Sexp::Sym(alias(*x)),
        Sexp::List(items, tail, _) => {
            Sexp::List(items.iter().map(|i| rename(i, alias)).collect(), tail.as_ref().map(|t| Box::new(rename(t, alias))), NO_POS)
        }
        Sexp::Vector(items) => Sexp::Vector(items.iter().map(|i| rename(i, alias)).collect()),
        Sexp::Dict(items) => Sexp::Dict(items.iter().map(|i| rename(i, alias)).collect()),
        Sexp::Set(items) => Sexp::Set(items.iter().map(|i| rename(i, alias)).collect()),
        Sexp::Labeled(n, d) => Sexp::Labeled(*n, Box::new(rename(d, alias))),
        other => other.clone(),
    }
}

/// The datum behind any datum labels wrapping it (`#0=#f` is `#f`).
fn unlabel(mut s: &Sexp) -> &Sexp {
    while let Sexp::Labeled(_, d) = s {
        s = d;
    }
    s
}

/// Whether a constant's value is true, if that is visible in the datum
/// itself: a label reference's is not.
fn const_truth(s: &Sexp) -> Option<bool> {
    match unlabel(s) {
        Sexp::Bool(false) => Some(false),
        Sexp::LabelRef(_) => None,
        _ => Some(true),
    }
}

/// `e` with an operation on known values computed: tests of constants
/// (from inlining: `(null? '())`) and exact integer arithmetic and
/// comparisons on two integer literals. Computed in `i128` and only
/// folded when the result is an `i64` literal like the inputs, so what
/// the operation would make of them at run time is unchanged.
fn fold(e: Expr) -> Expr {
    match folded_constant(&e) {
        Some(c) => Expr::Const(c),
        None => e,
    }
}

/// Compute without consuming the tree so the optimizer can decline folds
/// that would introduce a shared boxed constant after propagation.
fn folded_constant(e: &Expr) -> Option<Sexp> {
    let ints = |args: &[Expr]| match args {
        [Expr::Const(Sexp::Int(a)), Expr::Const(Sexp::Int(b))] => Some((i128::from(*a), i128::from(*b))),
        _ => None,
    };
    match e {
        Expr::Prim(Prim::NullP, args, _) => match &args[0] {
            Expr::Const(c) => match unlabel(c) {
                Sexp::List(items, None, _) => Some(Sexp::Bool(items.is_empty())),
                Sexp::LabelRef(_) => None,
                _ => Some(Sexp::Bool(false)),
            },
            _ => None,
        },
        Expr::Prim(Prim::PairP, args, _) => match &args[0] {
            Expr::Const(c) => match unlabel(c) {
                Sexp::List(items, _, _) => Some(Sexp::Bool(!items.is_empty())),
                Sexp::LabelRef(_) => None,
                _ => Some(Sexp::Bool(false)),
            },
            _ => None,
        },
        Expr::Prim(Prim::Not, args, _) => match &args[0] {
            Expr::Const(c) => const_truth(c).map(|t| Sexp::Bool(!t)),
            _ => None,
        },
        Expr::Prim(p, args, _) => ints(args).and_then(|(a, b)| {
            let n = |v: i128| i64::try_from(v).ok().map(Sexp::Int);
            match p {
                Prim::Add => n(a + b),
                Prim::Sub => n(a - b),
                Prim::Mul => n(a * b),
                Prim::Quo if b != 0 => n(a / b),
                Prim::Rem if b != 0 => n(a % b),
                Prim::Mod if b != 0 => n(((a % b) + b) % b),
                Prim::Lt => Some(Sexp::Bool(a < b)),
                Prim::Gt => Some(Sexp::Bool(a > b)),
                Prim::Le => Some(Sexp::Bool(a <= b)),
                Prim::Ge => Some(Sexp::Bool(a >= b)),
                Prim::NumEq => Some(Sexp::Bool(a == b)),
                _ => None,
            }
        }),
        _ => None,
    }
}

fn build_prim(p: PrimForm, mut args: Vec<Expr>, pos: Pos) -> Expr {
    match p {
        PrimForm::Direct(p) => Expr::Prim(p, args, pos),
        PrimForm::Fold(p) => {
            let rest = args.split_off(1);
            let first = args.pop().unwrap();
            rest.into_iter().fold(first, |acc, a| fold(Expr::Prim(p, vec![acc, a], pos)))
        }
        PrimForm::Negate => Expr::Prim(Prim::Sub, vec![Expr::Const(Sexp::Int(0)), args.pop().unwrap()], pos),
        PrimForm::Zero => Expr::Prim(Prim::NumEq, vec![args.pop().unwrap(), Expr::Const(Sexp::Int(0))], pos),
    }
}

/// Optional (`[x default]`) and keyword (`#:k x`, `#:k [x default]`) formals
/// become a rest parameter parsed by `%parse-args`, then `let*` bindings so
/// defaults can refer to earlier parameters. A call passing none of them
/// parses nothing (`args` is `#f`) and takes every default. `None` if the
/// formals are plain.
fn optional_formals(name: &str, params: &Sexp, body: &[Sexp]) -> R<Option<(Sexp, Vec<Sexp>)>> {
    let Sexp::List(items, tail, _) = params else { return Ok(None) };
    if !items.iter().any(|i| matches!(i, Sexp::Keyword(_) | Sexp::List(..))) {
        return Ok(None);
    }
    let bad = |what: &str| Error::new(format!("{name}: {what}"));
    let mut required = Vec::new();
    let mut optional: Vec<(Sexp, Sexp)> = Vec::new();
    let mut keywords: Vec<(u32, Sexp, Option<Sexp>)> = Vec::new();
    let mut i = 0;
    while i < items.len() {
        match &items[i] {
            Sexp::Keyword(k) => {
                let spec = items.get(i + 1).ok_or_else(|| bad("keyword without a parameter"))?;
                let (var, default) = match spec {
                    Sexp::Sym(_) => (spec.clone(), None),
                    Sexp::List(d, None, _) if d.len() == 2 && d[0].sym().is_some() => (d[0].clone(), Some(d[1].clone())),
                    _ => return Err(bad("keyword parameter must be x or [x default]")),
                };
                keywords.push((*k, var, default));
                i += 2;
                continue;
            }
            Sexp::List(d, None, _) if d.len() == 2 && d[0].sym().is_some() => optional.push((d[0].clone(), d[1].clone())),
            Sexp::Sym(_) if optional.is_empty() && keywords.is_empty() => required.push(items[i].clone()),
            Sexp::Sym(_) => return Err(bad("required parameter after optional or keyword parameters")),
            _ => return Err(bad("malformed parameter")),
        }
        i += 1;
    }
    let rest_var = tail.as_deref().cloned();
    let rest = Sexp::Sym(make_alias(intern("rest"), 0, ROOT_MODULE));
    let args = Sexp::Sym(make_alias(intern("args"), 0, ROOT_MODULE));
    let quote = |s: Sexp| list(vec![core("quote"), s]);
    let call = |f: &str, a: Vec<Sexp>| list([vec![core(f)], a].concat());
    let parse = call(
        "%parse-args",
        vec![
            rest.clone(),
            Sexp::Int(optional.len() as i64),
            quote(list(keywords.iter().map(|(k, _, _)| Sexp::Keyword(*k)).collect())),
            quote(Sexp::Sym(intern(name))),
            Sexp::Bool(rest_var.is_some()),
        ],
    );
    // (if (if args (%unset? (vector-ref args i)) #t) default (vector-ref args i))
    let slot = |i: usize, default: Sexp| {
        let get = || call("vector-ref", vec![args.clone(), Sexp::Int(i as i64)]);
        let unset = list(vec![core("if"), args.clone(), call("%unset?", vec![get()]), Sexp::Bool(true)]);
        list(vec![core("if"), unset, default, get()])
    };
    let parse = list(vec![core("if"), call("null?", vec![rest.clone()]), Sexp::Bool(false), parse]);
    let mut binds = vec![list(vec![args.clone(), parse])];
    for (i, (var, default)) in optional.iter().enumerate() {
        binds.push(list(vec![var.clone(), slot(i, default.clone())]));
    }
    for (j, (k, var, default)) in keywords.iter().enumerate() {
        let default = default.clone().unwrap_or_else(|| call("%missing-keyword", vec![quote(Sexp::Sym(intern(name))), Sexp::Keyword(*k)]));
        binds.push(list(vec![var.clone(), slot(optional.len() + j, default)]));
    }
    if let Some(r) = rest_var {
        let given = call("vector-ref", vec![args.clone(), Sexp::Int((optional.len() + keywords.len()) as i64)]);
        binds.push(list(vec![r, list(vec![core("if"), args.clone(), given, quote(Sexp::list_of(vec![]))])]));
    }
    let mut new_body = vec![core("let*"), list(binds)];
    new_body.extend(body.iter().cloned());
    Ok(Some((Sexp::List(required, Some(Box::new(rest)), NO_POS), vec![list(new_body)])))
}

/// Parameter list as written, for `help`.
fn formals_display(params: &Sexp) -> Vec<Rc<str>> {
    match params {
        Sexp::Sym(r) => vec![format!(". {}", display_name(*r)).into()],
        Sexp::List(items, tail, _) => items
            .iter()
            .map(|p| match p {
                Sexp::Sym(s) => reader::display_symbol(*s),
                _ => reader::display_sexp(p).into(),
            })
            .chain(tail.iter().map(|t| format!(". {}", reader::display_sexp(t)).into()))
            .collect(),
        _ => vec![],
    }
}

/// `(define name value)` or `(define (name . params) body...)`, also curried
/// `(define ((name a) b) ...)`.
/// What a definition binds: an expression, or a procedure's parameters and
/// body, which are not copied into a `lambda` form.
enum Definiens<'a> {
    Expr(Cow<'a, Sexp>),
    Procedure(Sexp, &'a [Sexp]),
}

impl Definiens<'_> {
    fn into_owned(self) -> Definiens<'static> {
        match self {
            Definiens::Expr(e) => Definiens::Expr(Cow::Owned(e.into_owned())),
            Definiens::Procedure(params, body) => {
                let lambda = [core("lambda"), params].into_iter().chain(body.iter().cloned()).collect();
                Definiens::Expr(Cow::Owned(list(lambda)))
            }
        }
    }
}

/// The name and definiens of `(define name value [doc])` or `(define (name
/// . params) body ...)`, also curried: `(define ((name a) b) ...)`.
fn define_parts(items: &[Sexp]) -> R<(u32, Definiens<'_>)> {
    crate::nested(|| define_parts_step(items))
}

fn define_parts_step(items: &[Sexp]) -> R<(u32, Definiens<'_>)> {
    match items.get(1) {
        Some(Sexp::Sym(_)) if items.len() > 4 || (items.len() == 4 && !matches!(items[3], Sexp::Str(_))) => {
            err("define: expected (define name value [doc])")
        }
        Some(Sexp::Sym(name)) => {
            Ok((*name, Definiens::Expr(items.get(2).map_or_else(|| Cow::Owned(list(vec![core("void")])), Cow::Borrowed))))
        }
        Some(Sexp::List(sig, rest, pos)) if !sig.is_empty() => {
            let params = Sexp::List(sig[1..].to_vec(), rest.clone(), *pos);
            match &sig[0] {
                Sexp::Sym(name) => Ok((*name, Definiens::Procedure(params, &items[2..]))),
                inner @ Sexp::List(..) => {
                    let lambda = [core("lambda"), params].into_iter().chain(items[2..].iter().cloned()).collect();
                    let outer = [items[0].clone(), inner.clone(), Sexp::List(lambda, None, *pos)];
                    let (name, value) = define_parts(&outer)?;
                    Ok((name, value.into_owned()))
                }
                _ => err("define: bad name"),
            }
        }
        _ => err("define: malformed definition"),
    }
}

/// `(define-record-type name (ctor field ...) pred (field accessor [modifier]) ...)`
fn define_record_type(items: &[Sexp]) -> R<Sexp> {
    let bad = || Error::new("define-record-type: expected (define-record-type name (ctor field ...) pred (field accessor [modifier]) ...)");
    let (type_name, ctor, pred) = match items {
        [_, Sexp::Sym(t), c, Sexp::Sym(p), ..] => (*t, c, *p),
        _ => return Err(bad()),
    };
    let specs = items[4..].iter().map(|f| f.list().filter(|l| !l.is_empty()).ok_or_else(bad)).collect::<R<Vec<_>>>()?;
    let fields: Vec<u32> = specs.iter().map(|s| s[0].sym().ok_or_else(bad)).collect::<R<_>>()?;
    let rtd = Sexp::Sym(make_alias(type_name, 0, ROOT_MODULE));
    let quote = |s: Sexp| list(vec![core("quote"), s]);
    let field_syms = list(fields.iter().map(|f| Sexp::Sym(strip(*f))).collect());
    let shown_name = symbol_name(strip(type_name));
    let shown_name = shown_name.trim_start_matches('<').trim_end_matches('>');
    let mut out = vec![
        core("begin"),
        list(vec![core("define"), rtd.clone(), list(vec![core("%make-rtd"), quote(Sexp::Sym(intern(shown_name))), quote(field_syms)])]),
        list(vec![core("define"), Sexp::Sym(type_name), rtd.clone()]),
    ];
    let (ctor_name, ctor_fields) = match ctor {
        Sexp::Sym(c) => (Some(*c), fields.clone()),
        Sexp::List(c, None, _) if !c.is_empty() => {
            (Some(c[0].sym().ok_or_else(bad)?), c[1..].iter().map(|f| f.sym().ok_or_else(bad)).collect::<R<_>>()?)
        }
        Sexp::Bool(false) => (None, vec![]),
        _ => return Err(bad()),
    };
    // Each procedure is documented as what it does, and defined where its
    // part of the form is (the predicate where the constructor is).
    let doc = |text: String| Sexp::Str(text.into());
    let at = |s: &Sexp| s.pos();
    let header = |pos, items: Vec<Sexp>| Sexp::List(items, None, pos);
    let ctor_pos = if ctor.pos() != reader::NO_POS { ctor.pos() } else { specs.first().map_or(reader::NO_POS, |s| s[0].pos()) };
    let shown = format!("`{shown_name}`");
    if let Some(ctor_name) = ctor_name {
        let params: Vec<Sexp> = ctor_fields.iter().map(|f| Sexp::Sym(make_alias(*f, 0, ROOT_MODULE))).collect();
        let mut make = vec![core("%record"), rtd.clone()];
        for f in &fields {
            make.push(match ctor_fields.iter().position(|c| c == f) {
                Some(i) => params[i].clone(),
                None => Sexp::Bool(false),
            });
        }
        let names: Vec<String> = ctor_fields.iter().map(|f| symbol_name(strip(*f)).to_uppercase()).collect();
        let text = match names.as_slice() {
            [] => format!("Make a {shown} record."),
            [one] => format!("Make a {shown} record of {one}."),
            [init @ .., last] => format!("Make a {shown} record.\n{}", wrap(&format!("Its fields are {} and {last}.", init.join(", ")))),
        };
        out.push(list(vec![core("define"), header(ctor_pos, [vec![Sexp::Sym(ctor_name)], params].concat()), doc(text), list(make)]));
    }
    let v = Sexp::Sym(make_alias(intern("record"), 0, ROOT_MODULE));
    let obj = Sexp::Sym(make_alias(intern("obj"), 0, ROOT_MODULE));
    let x = Sexp::Sym(make_alias(intern("value"), 0, ROOT_MODULE));
    out.push(list(vec![
        core("define"),
        header(ctor_pos, vec![Sexp::Sym(pred), obj.clone()]),
        doc(format!("Return #t if OBJ is a {shown} record.")),
        list(vec![core("%record?"), obj, rtd.clone()]),
    ]));
    for (i, spec) in specs.iter().enumerate() {
        let idx = Sexp::Int(i as i64);
        let field_name = symbol_name(strip(fields[i]));
        if let Some(acc) = spec.get(1) {
            out.push(list(vec![
                core("define"),
                header(at(&items[4 + i]), vec![acc.clone(), v.clone()]),
                doc(format!("Return the `{field_name}` field of RECORD, a {shown} record.")),
                list(vec![core("%record-ref"), v.clone(), rtd.clone(), idx.clone()]),
            ]));
        }
        if let Some(modifier) = spec.get(2) {
            out.push(list(vec![
                core("define"),
                header(at(&items[4 + i]), vec![modifier.clone(), v.clone(), x.clone()]),
                doc(format!("Set the `{field_name}` field of RECORD, a {shown} record, to VALUE.")),
                list(vec![core("%record-set!"), v.clone(), rtd.clone(), idx, x.clone()]),
            ]));
        }
    }
    Ok(list(out))
}

/// `text` broken into lines of at most `doc::FIRST_LINE_MAX` characters at
/// spaces.
fn wrap(text: &str) -> String {
    let mut lines: Vec<String> = vec![String::new()];
    for word in text.split(' ') {
        let line = lines.last_mut().unwrap();
        if !line.is_empty() && line.len() + 1 + word.len() > crate::doc::FIRST_LINE_MAX {
            lines.push(word.to_string());
        } else {
            if !line.is_empty() {
                line.push(' ');
            }
            line.push_str(word);
        }
    }
    lines.join("\n")
}

/// A literal datum; its label references must be to labels within it.
fn literal(s: &Sexp) -> R<Expr> {
    match reader::dangling_label(s) {
        Some(n) => err(format!("#{n}# refers to a datum label outside this literal")),
        None => Ok(Expr::Const(strip_sexp(s))),
    }
}

/// `guard` whose clauses may all fail, as R7RS 7.3 has it: they are tried
/// at the guard, and with none the condition is raised again where it was
/// raised, entered again, for the handlers outside:
///
/// ((%with-escape (lambda (leave)
///    (%guarded
///      (lambda (condition)
///        ((%at-raise condition (lambda (again)
///           (leave (lambda ()
///             (let ((var condition))
///               (cond clause ... (else (%raise-again again condition))))))))))
///      (lambda () (let ((value (let () body ...))) (lambda () value)))))))
fn guard_raising_again(var: u32, clauses: &[Sexp], body: &[Sexp]) -> Sexp {
    let fresh = |name: &str| Sexp::Sym(make_alias(intern(name), 0, ROOT_MODULE));
    let lambda = |params: Vec<Sexp>, body: Sexp| list(vec![core("lambda"), list(params), body]);
    let bind = |v: Sexp, value: Sexp, body: Sexp| list(vec![core("let"), list(vec![list(vec![v, value])]), body]);
    let (leave, again, condition, value) = (fresh("leave"), fresh("again"), fresh("condition"), fresh("value"));
    let none = list(vec![core("else"), list(vec![core("%raise-again"), again.clone(), condition.clone()])]);
    let cond = list([vec![core("cond")], clauses.to_vec(), vec![none]].concat());
    let tried = lambda(vec![], bind(Sexp::Sym(var), condition.clone(), cond));
    let at_guard = lambda(vec![again], list(vec![leave.clone(), tried]));
    let handler = lambda(vec![condition.clone()], list(vec![list(vec![core("%at-raise"), condition, at_guard])]));
    let body = list([vec![core("let"), list(vec![])], body.to_vec()].concat());
    let protected = lambda(vec![], bind(value.clone(), body, lambda(vec![], value)));
    let handled = list(vec![core("%guarded"), handler, protected]);
    list(vec![list(vec![core("%with-escape"), lambda(vec![leave], handled)])])
}

/// Quasiquote expansion into list construction with root-module procedures.
/// The expansion of quasiquoted `s`, each part a metered step: a long
/// quasiquoted list expands to a deep nest of conses.
fn quasi(s: &Sexp, depth: usize, meter: &Meter, is: Keyword) -> R<Sexp> {
    meter.step().map_err(Error::new)?;
    crate::nested(|| quasi_step(s, depth, meter, is))
}

/// Whether an identifier is the syntax of a name (`Compiler::aux`).
type Keyword<'a> = &'a dyn Fn(&Sexp, &str) -> bool;

fn quasi_step(s: &Sexp, depth: usize, meter: &Meter, is: Keyword) -> R<Sexp> {
    let quote = |s: &Sexp| list(vec![core("quote"), s.clone()]);
    match s {
        Sexp::List(items, None, _) if items.len() == 2 && is(&items[0], "unquote") => {
            if depth == 1 {
                Ok(items[1].clone())
            } else {
                Ok(list(vec![core("list"), quote(&items[0]), quasi(&items[1], depth - 1, meter, is)?]))
            }
        }
        // A splice inside a nested quasiquote: its operand one level less
        // deep, as an unquote's is. At depth 1 the list around it splices.
        Sexp::List(items, None, _) if items.len() == 2 && depth > 1 && is(&items[0], "unquote-splicing") => {
            Ok(list(vec![core("list"), quote(&items[0]), quasi(&items[1], depth - 1, meter, is)?]))
        }
        Sexp::List(items, None, _) if items.len() == 2 && is(&items[0], "quasiquote") => {
            Ok(list(vec![core("list"), quote(&items[0]), quasi(&items[1], depth + 1, meter, is)?]))
        }
        Sexp::List(items, tail, _) => {
            // `(a . ,x)` reads as (a unquote x): its last two items are
            // the tail (unquote x), unquoted, not two items. A vector's
            // items are only items.
            let n = items.len();
            if tail.is_none() && n >= 3 && depth == 1 && is(&items[n - 2], "unquote-splicing") {
                return err("unquote-splicing in the tail of a list: there is nothing to splice it into");
            }
            match tail {
                None if n >= 3 && (is(&items[n - 2], "unquote") || is(&items[n - 2], "quasiquote")) => {
                    quasi_items(&items[..n - 2], Some(&Sexp::list_of(items[n - 2..].to_vec())), depth, meter, is)
                }
                _ => quasi_items(items, tail.as_deref(), depth, meter, is),
            }
        }
        Sexp::Vector(items) => Ok(list(vec![core("list->vector"), quasi_items(items, None, depth, meter, is)?])),
        Sexp::Dict(items) | Sexp::Set(items) => {
            let make = core(if matches!(s, Sexp::Dict(_)) { "dict" } else { "set" });
            Ok(list(vec![core("apply"), make, quasi_items(items, None, depth, meter, is)?]))
        }
        other => Ok(quote(other)),
    }
}

/// The list of quasiquoted ITEMS, each expanded (spliced where it is
/// `,@`), ending in quasiquoted TAIL or the empty list.
fn quasi_items(items: &[Sexp], tail: Option<&Sexp>, depth: usize, meter: &Meter, is: Keyword) -> R<Sexp> {
    let mut acc = match tail {
        Some(t) => quasi(t, depth, meter, is)?,
        None => list(vec![core("quote"), Sexp::list_of(vec![])]),
    };
    for item in items.iter().rev() {
        acc = match item.list() {
            Some([h, e]) if depth == 1 && is(h, "unquote-splicing") => list(vec![core("append"), e.clone(), acc]),
            _ => list(vec![core("cons"), quasi(item, depth, meter, is)?, acc]),
        };
    }
    Ok(acc)
}

#[derive(Clone, Copy)]
enum Dest {
    Reg(Reg),
    Return,
    Effect,
}

#[derive(Clone, Copy)]
enum Loc {
    Reg(Reg),
    Cap(u16),
}

struct Gen {
    ops: Vec<Op>,
    spans: Vec<u32>,
    inline_scopes: Vec<InlineScope>,
    inline_sites: Vec<InlineSite>,
    scope: Option<u32>,
    trace_start: u32,
    pos: Pos,
    consts: Vec<crate::value::Value>,
    /// The next free register and the most in use, which may exceed what a
    /// `Reg` holds: `generate` then rejects the function.
    next: u32,
    max: u32,
    locs: FxHashMap<VarId, Loc>,
    loops: FxHashMap<LoopId, (u32, Vec<Reg>)>,
}

impl Default for Gen {
    fn default() -> Self {
        Gen {
            ops: Vec::new(),
            spans: Vec::new(),
            inline_scopes: Vec::new(),
            inline_sites: Vec::new(),
            scope: None,
            trace_start: 0,
            pos: NO_POS,
            consts: Vec::new(),
            next: 0,
            max: 0,
            locs: FxHashMap::default(),
            loops: FxHashMap::default(),
        }
    }
}

impl Gen {
    /// The constant pool index of `v`, shared between its occurrences.
    /// Only immediates are looked for, and only in a small pool: a heap
    /// constant was just materialised and cannot already be there, and
    /// scanning a large pool (thousands of distinct literals in one
    /// function) would cost more than the sharing ever saves.
    fn const_idx(&mut self, v: crate::value::Value) -> u32 {
        let sharing = if v.is_ptr() || self.consts.len() > 256 { None } else { self.consts.iter().position(|c| *c == v) };
        match sharing {
            Some(i) => i as u32,
            None => {
                self.consts.push(v);
                self.consts.len() as u32 - 1
            }
        }
    }
    fn emit(&mut self, op: Op) {
        self.ops.push(op);
        self.spans.push(self.pos);
    }
    fn emit_call(&mut self, op: Op, tail_call: bool) {
        if tail_call && self.scope.is_some() {
            self.flush_inline_site(false);
            self.emit(op);
            self.flush_inline_site(true);
        } else {
            self.emit(op);
        }
    }
    // Only scope boundaries and logical tail calls split ranges: ordinary
    // instruction emission does no extra work, even with the passes enabled.
    fn flush_inline_site(&mut self, tail_call: bool) {
        let end = self.ops.len() as u32;
        if let Some(scope) = self.scope
            && self.trace_start < end
        {
            match self.inline_sites.last_mut() {
                Some(last) if last.end == self.trace_start && last.scope == scope && last.tail_call == tail_call => last.end = end,
                _ => self.inline_sites.push(InlineSite { start: self.trace_start, end, scope, tail_call }),
            }
        }
        self.trace_start = end;
    }
    /// Set the current source position (if known); returns the previous one.
    fn at(&mut self, pos: Pos) -> Pos {
        let saved = self.pos;
        if pos != NO_POS {
            self.pos = pos;
        }
        saved
    }
    /// A fresh register; past the last one, a placeholder (see `next`).
    fn alloc(&mut self) -> Reg {
        let r = self.next;
        self.next += 1;
        self.max = self.max.max(self.next);
        Reg::try_from(r).unwrap_or(Reg::MAX)
    }
    fn target(&mut self, dest: Dest) -> Reg {
        match dest {
            Dest::Reg(r) => r,
            _ => self.alloc(),
        }
    }
    fn finish(&mut self, r: Reg, dest: Dest) {
        match dest {
            Dest::Reg(d) if d != r => self.emit(Op::Mov { dst: d, src: r }),
            Dest::Return => self.emit(Op::Ret { r }),
            _ => {}
        }
    }
    fn emit_jump(&mut self) -> usize {
        self.emit(Op::Jmp { t: 0 });
        self.ops.len() - 1
    }
    fn patch_all(&mut self, jumps: &[usize]) {
        let here = self.ops.len() as u32;
        for &j in jumps {
            match &mut self.ops[j] {
                Op::Jmp { t }
                | Op::Jf { t, .. }
                | Op::Jt { t, .. }
                | Op::JNLt { t, .. }
                | Op::JNLe { t, .. }
                | Op::JNNumEq { t, .. }
                | Op::JNEq { t, .. }
                | Op::JNNull { t, .. }
                | Op::JNLtI { t, .. }
                | Op::JNGtI { t, .. }
                | Op::JNEqI { t, .. }
                | Op::JNPair { t, .. } => *t = here,
                other => panic!("patching non-jump {other:?}"),
            }
        }
    }
}

/// A named let is a loop when its name only appears as the operator of calls
/// in tail position of its body (syntactically, under this file's desugaring).
fn loopable(name: u32, body: &[Sexp]) -> bool {
    body_tail_only(body, name, true)
}

fn body_tail_only(forms: &[Sexp], name: u32, tail: bool) -> bool {
    let n = forms.len();
    forms.iter().enumerate().all(|(i, f)| tail_only(f, name, tail && i + 1 == n))
}

fn tail_only(s: &Sexp, name: u32, tail: bool) -> bool {
    match s {
        Sexp::List(..) => crate::nested(|| tail_only_step(s, name, tail)),
        _ => tail_only_step(s, name, tail),
    }
}

fn tail_only_step(s: &Sexp, name: u32, tail: bool) -> bool {
    let none = |xs: &[Sexp]| xs.iter().all(|x| tail_only(x, name, false));
    match s {
        Sexp::Sym(x) => *x != name,
        Sexp::Vector(_) | Sexp::Dict(_) | Sexp::Set(_) => true,
        Sexp::List(items, Some(rest), _) => none(items) && tail_only(rest, name, false),
        Sexp::List(items, None, _) => {
            let Some((head, args)) = items.split_first() else { return true };
            if head.sym() == Some(name) {
                return tail && none(args);
            }
            let Some(h) = head.sym() else { return none(items) };
            match special_form(strip(h)) {
                Some("quote") => true,
                Some("if") => none(&args[..1.min(args.len())]) && args.iter().skip(1).all(|a| tail_only(a, name, tail)),
                Some("begin") => body_tail_only(args, name, tail),
                Some("when" | "unless") => none(&args[..1.min(args.len())]) && body_tail_only(&args[1.min(args.len())..], name, tail),
                Some("and" | "or") => body_tail_only(args, name, tail),
                Some("cond") => args.iter().all(|clause| match clause.list() {
                    Some([test]) => tail_only(test, name, false),
                    Some([test, arrow, f]) if arrow.is_sym("=>") => tail_only(test, name, false) && tail_only(f, name, false),
                    Some([test, body @ ..]) => (test.is_sym("else") || tail_only(test, name, false)) && body_tail_only(body, name, tail),
                    _ => false,
                }),
                Some("case") => {
                    none(&args[..1.min(args.len())])
                        && args.iter().skip(1).all(|clause| match clause.list() {
                            Some([_, body @ ..]) => body_tail_only(body, name, tail),
                            _ => false,
                        })
                }
                Some("let" | "let*" | "letrec" | "letrec*") => match args {
                    [Sexp::Sym(inner), bindings, body @ ..] => {
                        *inner != name && bindings_ok(bindings, name) && body_tail_only(body, name, tail && loopable(*inner, body))
                    }
                    [bindings, body @ ..] => bindings_ok(bindings, name) && body_tail_only(body, name, tail),
                    _ => false,
                },
                _ => none(items),
            }
        }
        _ => true,
    }
}

fn bindings_ok(bindings: &Sexp, name: u32) -> bool {
    bindings.list().is_some_and(|bs| {
        bs.iter().all(|b| match b.list() {
            Some([_, init]) => tail_only(init, name, false),
            _ => false,
        })
    })
}
