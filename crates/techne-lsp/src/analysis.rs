//! Syntactic analysis of a techne Lisp file: definitions, scopes and the
//! binding each identifier refers to. The file is read by the VM's own
//! reader (`read_syntax`, with spans), so it parses exactly as the VM does.
//! Nothing is evaluated (a language server must not run user code), so
//! macros are not expanded: the core binding forms and the prelude's binding
//! macros are understood directly, a library's as it declares them
//! (`shape.rs`), and identifiers inside other macro uses are resolved but
//! not reported as unbound.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use techne_vm::reader::{Sexp, Syntax, SyntaxKind, read_syntax, symbol_name};

use crate::shape::{Fit, Match, Shape, Use};

/// Macros by the name a file uses them under, with the shapes of those
/// that declare one.
pub type Macros = HashMap<String, Option<Arc<Shape>>>;

/// Give names the meaning that `defs` has for them, the first for each.
/// Whether any was or is now a macro.
pub fn redefine<'d>(macros: &mut Macros, defs: impl Iterator<Item = &'d Def>) -> bool {
    let mut seen = HashSet::new();
    let mut changed = false;
    for def in defs.filter(|d| seen.insert(d.name.as_str())) {
        changed |= match def.kind {
            DefKind::Macro => {
                macros.insert(def.name.clone(), def.shape.clone());
                true
            }
            _ => macros.remove(&def.name).is_some(),
        };
    }
    changed
}

pub type Span = (u32, u32);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DefKind {
    Function,
    Variable,
    Macro,
    Record,
    Generic,
    Local,
}

#[derive(Clone, Debug)]
pub struct Def {
    pub name: String,
    /// The defining occurrence of the name.
    pub span: Span,
    /// Where the binding is visible (whole file for top-level definitions).
    pub scope: Span,
    pub kind: DefKind,
    /// Header such as `(greet name #:greeting [greeting "hello"])`.
    pub signature: Option<String>,
    pub doc: Option<String>,
    /// A macro's, if its file declares one.
    pub shape: Option<Arc<Shape>>,
    /// Defined by a form that has no place for a docstring.
    pub no_doc: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Target {
    Def(usize),
    Unresolved,
}

#[derive(Clone, Debug)]
pub struct Ref {
    pub name: String,
    pub span: Span,
    pub target: Target,
    /// Only references in evaluated positions are checked for unbound names.
    pub checked: bool,
}

/// A library export: the name inside the library, and the name importers see.
pub type Export = (String, String);

#[derive(Default, Debug)]
pub struct Analysis {
    pub error: Option<(String, u32)>,
    pub defs: Vec<Def>,
    pub refs: Vec<Ref>,
    pub requires: Vec<(String, Span)>,
    pub provides: Vec<String>,
    /// The import sets of top-level `import` forms.
    pub imports: Vec<Syntax>,
    /// Libraries the file defines: name and exports.
    pub libraries: Vec<(Vec<String>, Vec<Export>)>,
    /// Files `include`d, at top level or by a library, relative to the file.
    pub includes: Vec<(String, Span)>,
    /// Top-level forms with a head that this file does not define, and that
    /// head. It may be an imported macro that defines names.
    pub foreign_forms: Vec<(String, Span)>,
    /// Faults in `define-syntax-shape` declarations.
    pub faults: Vec<(String, Span)>,
}

impl Analysis {
    pub fn top_level(&self) -> impl Iterator<Item = &Def> {
        self.defs.iter().filter(|d| d.kind != DefKind::Local)
    }

    /// The reference or definition name at byte offset `pos`.
    pub fn at(&self, pos: u32) -> Option<(&str, Option<&Def>)> {
        if let Some(r) = self.refs.iter().find(|r| r.span.0 <= pos && pos <= r.span.1) {
            let def = match r.target {
                Target::Def(i) => Some(&self.defs[i]),
                Target::Unresolved => None,
            };
            return Some((&r.name, def));
        }
        self.defs.iter().find(|d| d.span.0 <= pos && pos <= d.span.1).map(|d| (d.name.as_str(), Some(d)))
    }

    /// Whether a top-level form headed by a name that is not `known`
    /// mentions one of `names`, and so may define it. All names if empty.
    pub fn may_define(&self, names: &HashSet<&str>, known: impl Fn(&str) -> bool) -> bool {
        self.foreign_forms.iter().filter(|(head, _)| !known(head)).any(|(_, form)| {
            let within = |r: &Ref| form.0 <= r.span.0 && r.span.1 <= form.1;
            names.is_empty() || self.refs.iter().any(|r| r.target == Target::Unresolved && names.contains(r.name.as_str()) && within(r))
        })
    }

    /// Bindings visible at `pos` (locals in scope and top-level definitions).
    pub fn visible_at(&self, pos: u32) -> impl Iterator<Item = &Def> {
        self.defs.iter().filter(move |d| d.kind != DefKind::Local || (d.scope.0 <= pos && pos <= d.scope.1))
    }
}

/// Identifiers that are syntax, not variable references.
const SYNTAX_WORDS: &[&str] = &["else", "=>", "_", "...", "unquote", "unquote-splicing"];

/// Type names accepted by `define-method` besides record types.
const TYPE_NAMES: &[&str] = &[
    "t",
    "number",
    "integer",
    "float",
    "string",
    "symbol",
    "keyword",
    "char",
    "list",
    "pair",
    "null",
    "vector",
    "procedure",
    "boolean",
    "hash-table",
    "record",
    "void",
    "eof",
    "foreign",
];

pub fn ident(e: &Syntax) -> Option<(String, Span)> {
    e.sym().map(|s| (symbol_name(s).to_string(), e.span))
}

/// Name of a form's head.
pub fn head(items: &[Syntax]) -> Option<String> {
    items.first()?.sym().map(|s| symbol_name(s).to_string())
}

/// The items of a list, dotted or not.
pub fn list(e: &Syntax) -> Option<&[Syntax]> {
    match &e.kind {
        SyntaxKind::List(items, _) => Some(items),
        _ => None,
    }
}

/// The docstring of `(syntax-rules [ellipsis] (literal ...) "doc" rule ...)`.
fn syntax_rules_doc(items: &[Syntax]) -> Option<String> {
    let after = if items.get(1).is_some_and(|i| i.sym().is_some()) { 3 } else { 2 };
    (head(items).as_deref() == Some("syntax-rules")).then(|| items.get(after).and_then(string_lit)).flatten()
}

pub fn string_lit(e: &Syntax) -> Option<String> {
    match &e.kind {
        SyntaxKind::Atom(Sexp::Str(s)) => Some(s.to_string()),
        _ => None,
    }
}

/// The parts of a library name such as `(srfi 1)`.
pub fn library_name(name: &Syntax) -> Vec<String> {
    list(name)
        .unwrap_or(&[])
        .iter()
        .map(|p| match &p.kind {
            SyntaxKind::Atom(Sexp::Sym(s)) => symbol_name(*s).to_string(),
            SyntaxKind::Atom(Sexp::Int(i)) => i.to_string(),
            _ => String::new(),
        })
        .collect()
}

/// `items[from..]`, empty when there are fewer items.
fn from(items: &[Syntax], i: usize) -> &[Syntax] {
    &items[i.min(items.len())..]
}

struct Walker<'s> {
    source: &'s str,
    a: Analysis,
    /// Innermost last: (name, def index).
    env: Vec<(String, usize)>,
    top: Vec<(String, usize)>,
    /// Macros defined elsewhere (required files, the runtime) and those of
    /// this file that declare a shape.
    macros: Macros,
    /// Inside a use of a macro the walker does not know: references are
    /// resolved but not checked, since the macro may bind them.
    in_macro: usize,
}

/// Call `f` on `e` or, for `begin` and a library's body, the forms inside.
fn top_forms<'a>(e: &'a Syntax, f: &mut impl FnMut(&'a [Syntax], Span)) {
    let Some(items) = list(e) else { return };
    match head(items).as_deref() {
        Some("begin") => from(items, 1).iter().for_each(|e| top_forms(e, f)),
        Some("define-library") => {
            let bodies = from(items, 2).iter().filter(|d| list(d).and_then(head).as_deref() == Some("begin"));
            bodies.for_each(|e| top_forms(e, f));
        }
        _ => f(items, e.span),
    }
}

/// Analyse `source`; `macros` has the macros it can use from elsewhere.
pub fn analyze(source: &str, macros: &Macros) -> Analysis {
    let exprs = match read_syntax(source) {
        Ok(e) => e,
        Err(e) => return Analysis { error: Some((e.message, e.pos.unwrap_or(0))), ..Analysis::default() },
    };
    let mut w = Walker { source, a: Analysis::default(), env: Vec::new(), top: Vec::new(), macros: Macros::new(), in_macro: 0 };
    let whole = (0, source.len() as u32);
    let mut own: HashMap<String, Arc<Shape>> = HashMap::new();
    let mut declared = Vec::new();
    for e in &exprs {
        top_forms(e, &mut |items, span| {
            if head(items).as_deref() == Some("define-syntax-shape") {
                match Shape::declared(items, span) {
                    Ok((name, shape)) => {
                        declared.push((name.clone(), items[1].span));
                        own.insert(name, Arc::new(shape));
                    }
                    Err(fault) => w.a.faults.push(fault),
                }
            }
        });
    }
    // Top-level definitions are visible everywhere in the file. Those of the
    // language come first: one may have the name of an imported macro.
    for e in &exprs {
        w.collect_defs(e, whole, true);
    }
    w.macros = macros.clone();
    redefine(&mut w.macros, w.a.defs.iter());
    w.macros.extend(own.iter().map(|(n, s)| (n.clone(), Some(s.clone()))));
    if w.macros.values().any(Option::is_some) {
        w.a.defs.clear();
        for e in &exprs {
            w.collect_defs(e, whole, true);
        }
    }
    for def in w.a.defs.iter_mut().filter(|d| d.kind == DefKind::Macro) {
        def.shape = own.get(&def.name).cloned();
    }
    for (name, span) in declared {
        if !w.a.defs.iter().any(|d| d.kind == DefKind::Macro && d.name == name) {
            w.a.faults.push((format!("Declare the shape of {name} in the file that defines the macro"), span));
        }
    }
    w.top = w.a.defs.iter().enumerate().map(|(i, d)| (d.name.clone(), i)).collect();
    for e in &exprs {
        top_forms(e, &mut |items, span| {
            w.a.foreign_forms.extend(head(items).filter(|h| !w.top.iter().any(|(n, _)| n == h)).map(|h| (h, span)));
        });
    }
    for e in &exprs {
        w.walk(e);
    }
    w.a
}

impl Walker<'_> {
    fn text(&self, span: Span) -> String {
        self.source.get(span.0 as usize..span.1 as usize).unwrap_or("").to_string()
    }

    fn add_def(&mut self, name: &str, span: Span, scope: Span, kind: DefKind, signature: Option<String>, doc: Option<String>) -> usize {
        self.a.defs.push(Def { name: name.to_string(), span, scope, kind, signature, doc, shape: None, no_doc: false });
        self.a.defs.len() - 1
    }

    /// Record the definitions a body-level form introduces (for letrec*
    /// scoping); returns their indices.
    fn collect_defs(&mut self, e: &Syntax, scope: Span, top: bool) -> Vec<usize> {
        let Some(items) = list(e) else { return vec![] };
        let kind_fn = if top { DefKind::Function } else { DefKind::Local };
        let kind_var = if top { DefKind::Variable } else { DefKind::Local };
        let mut out = Vec::new();
        match head(items).as_deref() {
            Some("define") => match items.get(1) {
                Some(x) if x.sym().is_some() => {
                    let (n, s) = ident(x).unwrap();
                    let is_lambda = items.get(2).and_then(list).and_then(head).as_deref() == Some("lambda");
                    // (define name value "doc"), or a lambda's own docstring.
                    let doc = match items.len() {
                        4 => items.get(3).and_then(string_lit),
                        _ => items.get(2).and_then(list).filter(|l| l.len() > 3).and_then(|l| string_lit(&l[2])),
                    };
                    out.push(self.add_def(&n, s, scope, if is_lambda { kind_fn } else { kind_var }, None, doc));
                }
                Some(sig) if list(sig).is_some() => {
                    // (define (name . params) [doc] body...), also curried.
                    let mut name = list(sig).and_then(|l| l.first());
                    while let Some(inner) = name.and_then(list) {
                        name = inner.first();
                    }
                    if let Some((n, s)) = name.and_then(ident) {
                        let doc = if items.len() > 3 { items.get(2).and_then(string_lit) } else { None };
                        out.push(self.add_def(&n, s, scope, kind_fn, Some(self.text(sig.span)), doc));
                    }
                }
                _ => {}
            },
            Some("define-syntax") => {
                if let Some((n, s)) = items.get(1).and_then(ident) {
                    let doc = items.get(2).and_then(list).and_then(syntax_rules_doc);
                    out.push(self.add_def(&n, s, scope, if top { DefKind::Macro } else { DefKind::Local }, None, doc));
                }
            }
            Some("define-generic") => {
                let target = items.get(1).map(|x| list(x).and_then(|l| l.first()).unwrap_or(x));
                if let Some((n, s)) = target.and_then(ident) {
                    let sig = items.get(1).filter(|x| list(x).is_some()).map(|x| self.text(x.span));
                    out.push(self.add_def(&n, s, scope, if top { DefKind::Generic } else { DefKind::Local }, sig, None));
                }
            }
            Some("define-values") => match items.get(1) {
                Some(formals) if formals.sym().is_some() => {
                    let (n, s) = ident(formals).unwrap();
                    out.push(self.add_def(&n, s, scope, kind_var, None, None));
                }
                Some(formals) => {
                    let tail = match &formals.kind {
                        SyntaxKind::List(_, Some(t)) => Some(&**t),
                        _ => None,
                    };
                    for (n, s) in list(formals).unwrap_or(&[]).iter().chain(tail).filter_map(ident) {
                        out.push(self.add_def(&n, s, scope, kind_var, None, None));
                    }
                }
                None => {}
            },
            Some("define-record-type") => {
                let kind = if top { DefKind::Record } else { DefKind::Local };
                if let Some((n, s)) = items.get(1).and_then(ident) {
                    out.push(self.add_def(&n, s, scope, kind, Some(format!("record type {n}")), None));
                }
                if let Some(ctor) = items.get(2) {
                    let ctor_name = list(ctor).and_then(|l| l.first()).unwrap_or(ctor);
                    if let Some((n, s)) = ident(ctor_name) {
                        out.push(self.add_def(&n, s, scope, kind_fn, Some(self.text(ctor.span)), None));
                    }
                }
                if let Some((n, s)) = items.get(3).and_then(ident) {
                    out.push(self.add_def(&n, s, scope, kind_fn, Some(format!("({n} value)")), None));
                }
                for field in from(items, 4).iter().filter_map(list) {
                    for (n, s) in from(field, 1).iter().filter_map(ident) {
                        out.push(self.add_def(&n, s, scope, kind_fn, None, None));
                    }
                }
            }
            Some("begin") => {
                for f in from(items, 1) {
                    out.extend(self.collect_defs(f, scope, top));
                }
            }
            // A library's definitions, as the file's: the library's body is
            // in the file, and what it exports is used after it.
            Some("define-library") => {
                for decl in from(items, 2).iter().filter(|d| list(d).and_then(head).as_deref() == Some("begin")) {
                    out.extend(self.collect_defs(decl, scope, top));
                }
            }
            Some(name) => {
                let Some(shape) = self.shape(name) else { return out };
                let (m, _) = shape.matched(items);
                self.define_by_shape(&shape, &mut Use::new(&shape, &m), scope, top, &mut out);
            }
            None => {}
        }
        out
    }

    /// The shape of the macro that `name` means here, if it declares one.
    fn shape(&self, name: &str) -> Option<Arc<Shape>> {
        let shape = self.macros.get(name)?.as_ref()?;
        match self.env.iter().rev().chain(self.top.iter().rev()).find(|(n, _)| n == name) {
            Some((_, i)) => self.a.defs[*i].shape.clone(),
            None => Some(shape.clone()),
        }
    }

    /// Record what a macro use defines, in each of its repeats.
    fn define_by_shape(&mut self, shape: &Shape, use_: &mut Use, scope: Span, top: bool, out: &mut Vec<usize>) {
        let m = use_.here();
        for (var, doc_var) in &shape.defines {
            let doc = doc_var.as_ref().and_then(|d| {
                let run = use_.seen(d).into_iter().next()?;
                // A string alone in a body is its value, not a docstring.
                if run.many && run.forms.len() == 1 { None } else { string_lit(run.forms.first()?) }
            });
            for run in m.runs.iter().filter(|r| shape.name_of(r) == var) {
                let header = m.headers.iter().find(|(place, _)| *place == run.place).map(|(_, span)| self.text(*span));
                let kind = match (top, &header) {
                    (false, _) => DefKind::Local,
                    (true, Some(_)) => DefKind::Function,
                    (true, None) => DefKind::Variable,
                };
                for (n, s) in run.forms.iter().filter_map(|e| ident(e)) {
                    let i = self.add_def(&n, s, scope, kind, header.clone(), doc.clone());
                    self.a.defs[i].no_doc = doc_var.is_none();
                    out.push(i);
                }
            }
        }
        use_.each_repeat(|use_| self.define_by_shape(shape, use_, scope, top, out));
    }

    /// Walk the code in a macro use. Each form sees what binds in it, in
    /// the same repeats. `bound` has the definitions made for binders.
    fn walk_by_shape(&mut self, shape: &Shape, use_: &mut Use, bound: &mut HashMap<Span, Vec<(String, usize)>>) {
        let m = use_.here();
        for run in m.runs.iter().filter(|r| !r.forms.is_empty() && shape.is_code(shape.name_of(r))) {
            let mark = self.env.len();
            let scope = (run.forms[0].span.0, run.forms[run.forms.len() - 1].span.1);
            let binders =
                shape.binds.iter().filter(|(_, seen_by)| seen_by.iter().any(|v| v == shape.name_of(run))).flat_map(|(binders, _)| binders);
            for binder in binders.flat_map(|b| use_.seen(b)) {
                for e in &binder.forms {
                    // One definition, however many forms see it.
                    if let Some(names) = bound.get(&e.span) {
                        for (_, i) in names {
                            let seen = &mut self.a.defs[*i].scope;
                            *seen = (seen.0.min(scope.0), seen.1.max(scope.1));
                        }
                        self.env.extend(names.iter().cloned());
                        continue;
                    }
                    let first = self.env.len();
                    if binder.many {
                        self.bind_params(std::slice::from_ref(*e), scope)
                    } else {
                        self.bind_formals(e, scope)
                    }
                    bound.insert(e.span, self.env[first..].to_vec());
                }
            }
            if run.many {
                self.body(run.forms.iter().copied(), scope);
            } else {
                self.walk(run.forms[0]);
            }
            self.env.truncate(mark);
        }
        use_.each_repeat(|use_| self.walk_by_shape(shape, use_, bound));
    }

    fn reference(&mut self, name: &str, span: Span, checked: bool) {
        if SYNTAX_WORDS.contains(&name) {
            return;
        }
        // Special forms (`if`, `lambda`...) are syntax unless shadowed.
        let shadowed = self.env.iter().chain(self.top.iter()).any(|(n, _)| n == name);
        if !shadowed && techne_vm::compiler::is_special_form(name) {
            return;
        }
        let target = self
            .env
            .iter()
            .rev()
            .chain(self.top.iter().rev())
            .find(|(n, _)| n == name)
            .map_or(Target::Unresolved, |(_, i)| Target::Def(*i));
        let checked = checked && self.in_macro == 0;
        self.a.refs.push(Ref { name: name.to_string(), span, target, checked });
    }

    fn bind_local(&mut self, e: &Syntax, scope: Span) {
        if let Some((n, s)) = ident(e) {
            let i = self.add_def(&n, s, scope, DefKind::Local, None, None);
            self.env.push((n, i));
        }
    }

    /// Bind a parameter list: identifiers, `[x default]`, keywords, rest.
    fn bind_formals(&mut self, formals: &Syntax, scope: Span) {
        match &formals.kind {
            SyntaxKind::Atom(_) => self.bind_local(formals, scope),
            SyntaxKind::List(items, tail) => {
                self.bind_params(items, scope);
                if let Some(t) = tail {
                    self.bind_local(t, scope);
                }
            }
            _ => {}
        }
    }

    fn bind_params(&mut self, params: &[Syntax], scope: Span) {
        for p in params {
            match list(p) {
                Some([var, default]) => {
                    self.walk(default);
                    self.bind_local(var, scope);
                }
                _ => self.bind_local(p, scope),
            }
        }
    }

    /// A body: internal definitions are visible to the whole body.
    fn body<'e>(&mut self, forms: impl IntoIterator<Item = &'e Syntax> + Clone, scope: Span) {
        let mark = self.env.len();
        let defs: Vec<usize> = forms.clone().into_iter().flat_map(|f| self.collect_defs(f, scope, false)).collect();
        for i in defs {
            let name = self.a.defs[i].name.clone();
            self.env.push((name, i));
        }
        forms.into_iter().for_each(|f| self.walk(f));
        self.env.truncate(mark);
    }

    fn walk_all(&mut self, forms: &[Syntax]) {
        for f in forms {
            self.walk(f);
        }
    }

    fn walk(&mut self, e: &Syntax) {
        match &e.kind {
            SyntaxKind::Atom(Sexp::Sym(_)) => {
                let (n, s) = ident(e).unwrap();
                self.reference(&n, s, true);
            }
            SyntaxKind::List(items, tail) => {
                self.walk_form(items, e.span);
                if let Some(t) = tail {
                    self.walk(t);
                }
            }
            _ => {}
        }
    }

    fn include(&mut self, names: &[Syntax]) {
        self.a.includes.extend(names.iter().filter_map(|n| string_lit(n).map(|s| (s, n.span))));
    }

    /// Whether `name` names a macro the walker does not know the shape of.
    fn is_macro(&self, name: &str) -> bool {
        let local = self.env.iter().rev().chain(self.top.iter().rev()).find(|(n, _)| n == name);
        match local {
            Some((_, i)) => self.a.defs[*i].kind == DefKind::Macro,
            None => self.macros.contains_key(name),
        }
    }

    fn walk_form(&mut self, items: &[Syntax], span: Span) {
        let mark = self.env.len();
        let h = head(items);
        match h.as_deref() {
            Some(
                "quote" | "quasiquote" | "define-syntax" | "define-syntax-shape" | "let-syntax" | "letrec-syntax" | "syntax-rules" | "help",
            ) => {}
            Some("include" | "include-ci") => self.include(from(items, 1)),
            Some("import") => self.a.imports.extend(from(items, 1).iter().cloned()),
            Some("require") => {
                for r in from(items, 1) {
                    if let Some(path) = string_lit(r) {
                        self.a.requires.push((path, r.span));
                    }
                }
            }
            Some("provide") => {
                for p in from(items, 1) {
                    if let Some((n, s)) = ident(p) {
                        self.a.provides.push(n.clone());
                        self.reference(&n, s, true);
                    }
                }
            }
            Some("define-library") => {
                let name = items.get(1).map(library_name).unwrap_or_default();
                let mut exports = Vec::new();
                for decl in from(items, 2).iter().filter_map(list) {
                    match head(decl).as_deref() {
                        Some("begin") => self.walk_all(from(decl, 1)),
                        Some("import") => self.a.imports.extend(from(decl, 1).iter().cloned()),
                        Some("include" | "include-ci") => self.include(from(decl, 1)),
                        Some("export") => {
                            for spec in from(decl, 1) {
                                let parts: Vec<(String, Span)> = match list(spec) {
                                    Some([_, inside, outside]) => [inside, outside].into_iter().filter_map(ident).collect(),
                                    _ => ident(spec).into_iter().collect(),
                                };
                                if let Some((inside, s)) = parts.first() {
                                    self.reference(inside, *s, true);
                                    let outside = parts.last().map_or(inside.clone(), |(o, _)| o.clone());
                                    exports.push((inside.clone(), outside));
                                }
                            }
                        }
                        _ => {}
                    }
                }
                self.a.libraries.push((name, exports));
            }
            // Requirements are features, not variables.
            Some("cond-expand") => {
                for clause in from(items, 1).iter().filter_map(list) {
                    self.walk_all(from(clause, 1));
                }
            }
            Some("define") => match items.get(1) {
                Some(sig) if list(sig).is_some() => {
                    // The name is bound by collect_defs; parameters scope the body.
                    self.bind_formals_after_name(sig, span);
                    self.body(from(items, 2), span);
                }
                _ => self.walk_all(from(items, 2)),
            },
            Some("lambda") => {
                if let Some(f) = items.get(1) {
                    self.bind_formals(f, span);
                }
                self.body(from(items, 2), span);
            }
            Some(form @ ("let" | "let*" | "letrec" | "letrec*")) => {
                let named = form == "let" && items.get(1).is_some_and(|x| x.sym().is_some());
                let (bindings, body) = if named { (items.get(2), from(items, 3)) } else { (items.get(1), from(items, 2)) };
                let pairs: Vec<&[Syntax]> = bindings.and_then(list).unwrap_or(&[]).iter().filter_map(list).collect();
                let init = |w: &mut Self, p: &[Syntax]| {
                    if let Some(e) = p.get(1) {
                        w.walk(e);
                    }
                };
                match form {
                    // Each init sees the variables bound before it.
                    "let*" => {
                        for p in &pairs {
                            init(self, p);
                            self.bind_local(&p[0], span);
                        }
                    }
                    // Inits see all the variables.
                    "letrec" | "letrec*" => {
                        for p in &pairs {
                            self.bind_local(&p[0], span);
                        }
                        for p in &pairs {
                            init(self, p);
                        }
                    }
                    // Plain and named let: inits see the outer scope.
                    _ => {
                        for p in &pairs {
                            init(self, p);
                        }
                        if named {
                            self.bind_local(&items[1], span);
                        }
                        for p in &pairs {
                            self.bind_local(&p[0], span);
                        }
                    }
                }
                self.body(body, span);
            }
            Some("do") => {
                let specs: Vec<&[Syntax]> = items.get(1).and_then(list).unwrap_or(&[]).iter().filter_map(list).collect();
                for s in &specs {
                    if let Some(init) = s.get(1) {
                        self.walk(init);
                    }
                }
                for s in &specs {
                    self.bind_local(&s[0], span);
                }
                for s in &specs {
                    self.walk_all(from(s, 2));
                }
                self.walk_all(from(items, 2));
            }
            Some("receive") => {
                if let Some(e) = items.get(2) {
                    self.walk(e);
                }
                if let Some(f) = items.get(1) {
                    self.bind_formals(f, span);
                }
                self.body(from(items, 3), span);
            }
            Some("let-values" | "let*-values") => {
                for b in items.get(1).and_then(list).unwrap_or(&[]).iter().filter_map(list) {
                    if let Some(e) = b.get(1) {
                        self.walk(e);
                    }
                    self.bind_formals(&b[0], span);
                }
                self.body(from(items, 2), span);
            }
            Some("define-values") => {
                if let Some(e) = items.get(2) {
                    self.walk(e);
                }
            }
            Some("case-lambda") => {
                for clause in from(items, 1).iter().filter_map(list) {
                    let m = self.env.len();
                    if let Some(f) = clause.first() {
                        self.bind_formals(f, span);
                    }
                    self.body(from(clause, 1), span);
                    self.env.truncate(m);
                }
            }
            Some("define-record-type" | "define-generic") => {}
            Some("define-method") => {
                if let Some(sig) = items.get(1).and_then(list) {
                    if let Some((n, s)) = sig.first().and_then(ident) {
                        self.reference(&n, s, true);
                    }
                    for p in from(sig, 1) {
                        match list(p) {
                            Some([var, ty]) => {
                                if let Some((tn, ts)) = ident(ty)
                                    && !TYPE_NAMES.contains(&tn.as_str())
                                {
                                    self.reference(&tn, ts, true);
                                }
                                self.bind_local(var, span);
                            }
                            _ => self.bind_local(p, span),
                        }
                    }
                }
                self.body(from(items, 2), span);
            }
            Some("guard") => {
                self.body(from(items, 2), span);
                if let Some(spec) = items.get(1).and_then(list) {
                    let m = self.env.len();
                    if let Some(v) = spec.first() {
                        self.bind_local(v, span);
                    }
                    for clause in from(spec, 1).iter().filter_map(list) {
                        self.walk_all(clause);
                    }
                    self.env.truncate(m);
                }
            }
            // (restart-case expr (name formals body...) ...)
            Some("restart-case") => {
                if let Some(e) = items.get(1) {
                    self.walk(e);
                }
                for clause in from(items, 2).iter().filter_map(list) {
                    let m = self.env.len();
                    if let Some(f) = clause.get(1) {
                        self.bind_formals(f, span);
                    }
                    self.body(from(clause, 2), span);
                    self.env.truncate(m);
                }
            }
            Some("match-let") => {
                let pairs: Vec<&[Syntax]> = items.get(1).and_then(list).unwrap_or(&[]).iter().filter_map(list).collect();
                for p in &pairs {
                    if let Some(e) = p.get(1) {
                        self.walk(e);
                    }
                }
                for p in &pairs {
                    self.bind_pattern(&p[0], span, false);
                }
                self.body(from(items, 2), span);
            }
            Some("case") => {
                if let Some(k) = items.get(1) {
                    self.walk(k);
                }
                for clause in from(items, 2).iter().filter_map(list) {
                    self.walk_all(from(clause, 1));
                }
            }
            Some(m @ ("match" | "match-lambda")) => {
                let clauses = if m == "match" {
                    if let Some(subject) = items.get(1) {
                        self.walk(subject);
                    }
                    from(items, 2)
                } else {
                    from(items, 1)
                };
                for clause in clauses.iter().filter_map(list) {
                    let m = self.env.len();
                    if let Some(pat) = clause.first() {
                        self.bind_pattern(pat, span, false);
                    }
                    self.walk_all(from(clause, 1));
                    self.env.truncate(m);
                }
            }
            Some(name) if self.is_macro(name) => {
                let (n, s) = ident(&items[0]).unwrap();
                self.reference(&n, s, false);
                let shape = self.shape(name);
                let (m, fit) = shape.as_ref().map_or((Match::default(), Fit::Misfit), |s| s.matched(items));
                // What it binds is unknown, or not all typed yet.
                let unsure = usize::from(fit != Fit::Complete);
                self.in_macro += unsure;
                match shape {
                    Some(shape) if fit != Fit::Misfit => self.walk_by_shape(&shape, &mut Use::new(&shape, &m), &mut HashMap::new()),
                    _ => self.walk_all(from(items, 1)),
                }
                self.in_macro -= unsure;
            }
            _ => self.walk_all(items),
        }
        self.env.truncate(mark);
    }

    /// The parameters of `(define (name . params) ...)`, also curried
    /// (`(define ((f a) b) ...)`): everything but the innermost name.
    fn bind_formals_after_name(&mut self, sig: &Syntax, scope: Span) {
        let SyntaxKind::List(items, tail) = &sig.kind else { return };
        if let Some(inner) = items.first().filter(|f| list(f).is_some()) {
            self.bind_formals_after_name(inner, scope);
        }
        self.bind_params(from(items, 1), scope);
        if let Some(t) = tail {
            self.bind_local(t, scope);
        }
    }

    /// Pattern variables of a `match` pattern. List heads (`list`, `cons`,
    /// `?`, record types) are constructors; predicates are references.
    fn bind_pattern(&mut self, pat: &Syntax, scope: Span, in_head: bool) {
        match &pat.kind {
            SyntaxKind::Atom(Sexp::Sym(_)) => {
                let (n, s) = ident(pat).unwrap();
                if in_head {
                    if !matches!(n.as_str(), "list" | "cons" | "vector" | "?" | "and" | "or" | "not") {
                        self.reference(&n, s, false);
                    }
                } else if !SYNTAX_WORDS.contains(&n.as_str()) {
                    self.bind_local(pat, scope);
                }
            }
            SyntaxKind::List(items, _) => {
                if head(items).as_deref() == Some("quote") {
                    return;
                }
                let is_pred = head(items).as_deref() == Some("?");
                for (i, sub) in items.iter().enumerate() {
                    if is_pred && i == 1 {
                        self.walk(sub);
                    } else {
                        self.bind_pattern(sub, scope, i == 0);
                    }
                }
            }
            _ => {}
        }
    }
}

/// Unresolved references that are not built-ins: (name, span).
pub fn unbound<'a>(a: &'a Analysis, known: &'a HashSet<String>) -> impl Iterator<Item = &'a Ref> {
    a.refs.iter().filter(move |r| r.checked && r.target == Target::Unresolved && !known.contains(&r.name))
}

/// What checkdoc finds in a file (runtime/TECHNE-VM.md, "Docstrings"):
/// each name the file provides, or a library it defines exports, without
/// a docstring or with one that breaks the convention, and the docstrings
/// of the editor's definitions (`define-command`, `define-mode`...) that
/// do. Each is a message and the span it is about.
pub fn checkdoc(source: &str, a: &Analysis) -> Vec<(String, Span)> {
    use techne_vm::doc::{Subject, param_names, problems};
    let exported: HashSet<&str> = a
        .provides
        .iter()
        .map(String::as_str)
        .chain(a.libraries.iter().flat_map(|(_, e)| e.iter().map(|(inner, _)| inner.as_str())))
        .collect();
    let mut out = Vec::new();
    let mut check = |name: &str, doc: Option<&str>, subject: Subject, params: &[String], span: Span| match doc {
        None => out.push((format!("Document `{name}` with a docstring."), span)),
        Some(doc) => out.extend(problems(doc, subject, &param_names(params)).into_iter().map(|p| (format!("{name}: {p}"), span))),
    };
    // The editor's definitions take their docstring as an argument.
    // Check it by the rules for its kind only.
    let mut checked = HashSet::new();
    let Ok(forms) = read_syntax(source) else { return out };
    let mut forms: Vec<&Syntax> = forms.iter().collect();
    while let Some(form) = forms.pop() {
        let Some(items) = list(form) else { continue };
        let (subject, name_at, doc_at) = match head(items).as_deref() {
            Some("begin") => {
                forms.extend(&items[1..]);
                continue;
            }
            Some("define-command" | "define-view") => (Subject::Command, 1, 2),
            Some("define-action") => (Subject::Command, 2, 3),
            Some("define-mode" | "define-minor-mode" | "define-hook") => (Subject::Other, 1, 2),
            Some("define-option") => (Subject::Other, 1, 3),
            _ => continue,
        };
        let name = items.get(name_at).map(|n| list(n).and_then(|l| l.first()).unwrap_or(n));
        let (Some((name, span)), Some(doc)) = (name.and_then(ident), items.get(doc_at)) else { continue };
        checked.insert(span);
        // A docstring computed by code is not checked.
        if let Some(doc) = string_lit(doc) {
            check(&name, Some(&doc), subject, &[], span);
        }
    }
    for def in
        a.top_level().filter(|d| exported.contains(d.name.as_str()) && !d.name.starts_with('%') && !d.no_doc && !checked.contains(&d.span))
    {
        let subject = if def.kind == DefKind::Function { Subject::Procedure } else { Subject::Other };
        let params = def.signature.as_deref().map(signature_params).unwrap_or_default();
        check(&def.name, def.doc.as_deref(), subject, &params, def.span);
    }
    out.sort_by_key(|(_, span)| span.0);
    out
}

/// The parameters of a signature such as `(f a [b 1] #:k k . rest)`, as
/// written.
fn signature_params(sig: &str) -> Vec<String> {
    let Ok(forms) = read_syntax(sig) else { return vec![] };
    let Some(SyntaxKind::List(items, tail)) = forms.first().map(|f| &f.kind) else { return vec![] };
    let text = |s: &Syntax| sig[s.span.0 as usize..s.span.1 as usize].to_string();
    items.iter().skip(1).map(text).chain(tail.iter().map(|t| format!(". {}", text(t)))).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn def_at<'a>(a: &'a Analysis, src: &str, needle: &str, nth: usize) -> Option<&'a Def> {
        let pos = src.match_indices(needle).nth(nth).unwrap().0 as u32;
        a.at(pos).and_then(|(_, d)| d)
    }

    /// The macros of Techne's own libraries that declare shapes.
    fn library_macros() -> Macros {
        let sources = [
            include_str!("../../../lisp/techne/verify.sld"),
            include_str!("../../../lisp/techne/verify/theory.scm"),
            include_str!("../../../lisp/techne/types.scm"),
        ];
        let mut macros = Macros::new();
        for source in sources {
            let a = analyze(source, &Macros::new());
            assert_eq!(a.faults, vec![]);
            macros.extend(a.defs.into_iter().filter(|d| d.shape.is_some()).map(|d| (d.name, d.shape)));
        }
        macros
    }

    #[test]
    fn library_macros_scope_as_declared() {
        let macros = library_macros();
        let read = |src: &str| analyze(src, &macros);
        let src = r#"(define-verified-integer (gap a b) "Distance." #:requires (<= a b) #:ensures (r) (>= r 0) (- b a)) (gap 1 3)"#;
        let a = read(src);
        let d = def_at(&a, src, "gap", 1).unwrap();
        assert_eq!((d.signature.as_deref(), d.doc.as_deref()), (Some("(gap a b)"), Some("Distance.")));
        assert_eq!(def_at(&a, src, "r 0", 0).unwrap().kind, DefKind::Local);
        assert_eq!(def_at(&a, src, "b a", 0).unwrap().name, "b");

        let src = include_str!("../../../verify/lean/withdraw.scm");
        let a = read(src);
        assert_eq!(def_at(&a, src, "old cost", 0).unwrap().name, "old");
        assert_eq!(def_at(&a, src, "balance)", 0).unwrap().name, "balance");

        let src = r#"(define-total (same (xs (List A)) (n Integer)) (List A) "Return XS." #:forall (A) #:measure n xs)
(define-theorem (t (same Integer) (ys (List B)) (n Integer)) "Doc." #:forall (B) #:by (recursion same ys n) #:use (same)
  (equal? (same ys n) ys))"#;
        let a = read(src);
        let same = def_at(&a, src, "same ys n) #:use", 0).unwrap();
        assert_eq!((same.kind, same.doc.as_deref()), (DefKind::Function, Some("Return XS.")));
        assert_eq!(def_at(&a, src, "same)\n", 0).unwrap().kind, DefKind::Function, "a lemma cannot be a parameter");
        assert_eq!(def_at(&a, src, "same ys n) ys", 0).unwrap().kind, DefKind::Local);
        assert_eq!(def_at(&a, src, "ys n) #:use", 0).unwrap().kind, DefKind::Local);
        assert_eq!(def_at(&a, src, "A)) (n", 0).unwrap().name, "A");
        assert_eq!(def_at(&a, src, "n xs", 0).unwrap().name, "n");
        // A parameter may share its type variable's name.
        let src = r#"(define-total (id (A A)) A "Return A." #:forall (A) A)"#;
        let a = read(src);
        let (variable, value) = (def_at(&a, src, "A \"", 0).unwrap(), def_at(&a, src, "A)", 2).unwrap());
        assert_eq!(def_at(&a, src, "A))", 0).unwrap().span, variable.span);
        assert_ne!(variable.span, value.span);

        let src = r#"(define-types s (Thing) (display (Thing -> Thing)))
(define-checked s (show x) (Thing -> Thing) "Show X." (define y x) (display y))
(define-checked s (one) (-> String) "a value") (show one)"#;
        let a = read(src);
        assert_eq!(def_at(&a, src, "show one", 0).unwrap().doc.as_deref(), Some("Show X."));
        assert_eq!(def_at(&a, src, "one)", 1).unwrap().doc, None);
        assert_eq!(def_at(&a, src, "x) (display", 0).unwrap().kind, DefKind::Local);
        assert_eq!(def_at(&a, src, "y))", 0).unwrap().kind, DefKind::Local);
        assert_eq!(def_at(&a, src, "s (show", 0).unwrap().name, "s");
        assert!(!a.refs.iter().any(|r| r.name == "Thing" || r.name == "->"), "types are not references");
    }

    #[test]
    fn a_use_being_typed_still_defines_and_a_misfit_reports_nothing_unbound() {
        let macros = library_macros();
        let a = analyze("(define-total (f (x Integer)) Integer)", &macros);
        assert_eq!(a.top_level().map(|d| d.name.as_str()).collect::<Vec<_>>(), ["f"]);
        let a = analyze("(define-total (f (x Integer)) Integer \"Doc.\" x mystery)", &macros);
        assert!(a.refs.iter().all(|r| !r.checked || r.name != "mystery"));
        // An operand may be missing in the middle, so its neighbours are too.
        for src in ["(define-total (f (x Integer)) Integer x)", "(define-theorem (t (x Integer)) (= x x))"] {
            let a = analyze(src, &macros);
            assert!(a.refs.iter().all(|r| !r.checked || r.name != "x"), "{src}");
        }
        // Not a variable, nothing to repeat, and no such macro here.
        for bad in ["(_ x) (bind (y) x)", "(_ ... x)", "(_ ((optional x) ...))", "(_ x)"] {
            let macro_ = if bad == "(_ x)" { "" } else { "(define-syntax m (syntax-rules ()))" };
            let a = analyze(&format!("{macro_} (define-syntax-shape m {bad})"), &Macros::new());
            assert_eq!(a.faults.len(), 1, "{bad}");
        }
    }

    /// The analysis of USE with a macro `m` of the shape, and the names it
    /// reports as unbound.
    fn with_shape(shape: &str, use_: &str) -> (Analysis, String, Vec<String>) {
        let src = format!("(define-syntax m (syntax-rules ()))\n(define-syntax-shape m {shape})\n{use_}");
        let a = analyze(&src, &Macros::new());
        assert_eq!(a.faults, vec![]);
        let known = HashSet::from(["list".to_string()]);
        let names = unbound(&a, &known).map(|r| r.name.clone()).collect();
        (a, src, names)
    }

    #[test]
    fn each_repeat_of_an_operand_has_its_own_names() {
        let (a, src, _) = with_shape("(_ (name value doc) ...) (define name doc)", "(m (one 1 \"First.\") (two 2 \"Second.\")) one two");
        let doc = |nth| def_at(&a, &src, if nth == 1 { "one two" } else { "two" }, if nth == 1 { 0 } else { 1 }).unwrap().doc.clone();
        assert_eq!((doc(1).as_deref(), doc(2).as_deref()), (Some("First."), Some("Second.")));

        let clauses = "(_ ((x ...) body ...) ...) (bind (x) body)";
        let (a, src, names) = with_shape(clauses, "(m ((a) a) ((a b) a) (() b))");
        assert_eq!(names, ["b"], "a clause does not see another's names");
        assert_eq!(def_at(&a, &src, "a) ((a b)", 0).unwrap().span.0 as usize, src.find("a) a)").unwrap());

        // A name bound outside the repeats is seen in all of them, and a
        // name bound in each is seen by a body after them.
        let (_, _, names) = with_shape("(_ (x ...) (y init) ... body) (bind (x) init) (bind (y) body)", "(m (a) (b a) (c a) (list b c a))");
        assert_eq!(names, ["a"]);
    }

    #[test]
    fn options_come_in_any_order() {
        let shape = "(_ (name x) (optional #:a a) (optional #:b ('one b)) (optional #:b ('two c)) (optional #:d d) body) (define name) (bind (x) body)";
        let (_, _, mut names) = with_shape(shape, "(m (f x) #:d p #:b (two q) #:a x x) (m (g x) #:a 1 x) (f g)");
        names.sort();
        assert_eq!(names, ["p", "q", "x"], "an option does not see the parameter");
    }

    /// Two places for one name, one of them in a repeat.
    #[test]
    fn a_name_with_places_at_two_depths_binds_from_both() {
        let shape = "(_ (optional #:self s) ((optional #:own s) body) ...) (bind (s) body)";
        let (_, _, names) = with_shape(shape, "(m #:self a (a) (#:own b b) (#:own c a) (b))");
        assert_eq!(names, ["b"], "an own name is seen in its repeat only");
    }

    #[test]
    fn operands_with_a_tail_a_default_and_a_later_keyword() {
        let (_, _, names) =
            with_shape("(_ (name . formals) body ...) (define name) (bind (formals) body)", "(m (f a [b nope] . r) (list a b r) b)");
        assert_eq!(names, ["nope"], "a default is read once");
        let (_, _, names) = with_shape("(_ (name x ...) body) (define name) (bind (x) body)", "(m (f a . r) r)");
        assert_eq!(names, Vec::<String>::new(), "a tail the pattern lacks is a misfit");
        let (_, _, names) = with_shape("(_ (x) . body) (bind (x) body)", "(m (a) (define b a) (list a b c))");
        assert_eq!(names, ["c"], "the operands can have a tail as well");
        // An optional operand is there only if the others are too.
        let (a, src, _) = with_shape("(_ (optional doc) name) (define name doc)", "(m foo) (m \"Doc.\" bar) foo bar");
        assert_eq!(def_at(&a, &src, "foo bar", 0).unwrap().name, "foo");
        assert_eq!(def_at(&a, &src, "bar", 1).unwrap().doc.as_deref(), Some("Doc."));
        let (_, _, names) = with_shape("(_ name (optional type) value) (define name) (ignore type)", "(m foo nope) (m foo type 1)");
        assert_eq!(names, ["nope"]);
        // Nor does one take a word that comes later in the pattern.
        let words = "(_ name ... 'in (optional doc) (optional #:k k) body) (define name doc)";
        let (_, _, names) = with_shape(words, "(m foo bar in #:k 1 nope) foo bar in");
        assert_eq!(names, ["nope", "in"]);
        let keyword = "(_ name clause ... (optional #:doc d) body) (define name d)";
        let (a, src, _) = with_shape(keyword, "(m f 1 2 #:doc \"Doc.\" 3) (f)");
        assert_eq!(def_at(&a, &src, "f)", 0).unwrap().doc.as_deref(), Some("Doc."));
    }

    #[test]
    fn a_shape_belongs_to_the_macro_and_not_to_its_name() {
        let macros = library_macros();
        for src in [
            "(define (h define-types) (define-types ghost (1)) (list ghost))",
            "(let ((define-types list)) (define-types ghost (1)) (list ghost))",
            "(define-syntax define-types (syntax-rules ())) (define-types ghost (1)) (list ghost)",
        ] {
            let a = analyze(src, &macros);
            assert!(!a.defs.iter().any(|d| d.name == "ghost"), "{src}");
            assert!(a.refs.iter().any(|r| r.checked && r.name == "ghost"), "{src}");
        }
    }

    #[test]
    fn resolves_scopes() {
        let src = r#"(define (greet name #:greeting [greeting "hi"]) "Doc." (string-append greeting name))
(define (f x) (let ((y x)) (let loop ((i y)) (if (< i 3) (loop (+ i 1)) (g i)))))
(define (g z) (match z [(list a b) (+ a b)] [(? number? n) n] [_ 0]))
(define-record-type point (make-point x y) point? (x point-x))
(point-x (make-point 1 2))
(restart-case (f 1) (use-value (v) v) (skip () 'skipped))
(match-let ([(list p q) (list 1 2)]) (+ p q))
(help undefined-but-quoted)
(unknown-thing 1)"#;
        let a = analyze(src, &Macros::new());
        assert!(a.error.is_none());
        let greet = def_at(&a, src, "greeting name", 0).unwrap();
        assert_eq!(greet.kind, DefKind::Local);
        let g = def_at(&a, src, "(g i)", 0);
        assert!(g.is_none(), "position of the list, not the identifier");
        let pos = src.find("(g i)").unwrap() as u32 + 1;
        let (_, d) = a.at(pos).unwrap();
        assert_eq!(d.unwrap().name, "g");
        assert_eq!(d.unwrap().signature.as_deref(), Some("(g z)"));
        let (_, d) = a.at(src.find("loop (+").unwrap() as u32).unwrap();
        assert_eq!(d.unwrap().kind, DefKind::Local);
        let (_, d) = a.at(src.find("(+ a b)").unwrap() as u32 + 3).unwrap();
        assert_eq!(d.unwrap().name, "a");
        let (_, d) = a.at(src.find("point-x (make").unwrap() as u32).unwrap();
        assert_eq!(d.unwrap().kind, DefKind::Function);
        let greet_def = a.top_level().find(|d| d.name == "greet").unwrap();
        assert_eq!(greet_def.doc.as_deref(), Some("Doc."));
        let known: HashSet<String> = ["string-append", "<", "+", "number?", "list"].iter().map(|s| s.to_string()).collect();
        let unbound: Vec<_> = unbound(&a, &known).map(|r| r.name.as_str()).collect();
        assert_eq!(unbound, vec!["unknown-thing"]);
    }

    #[test]
    fn reads_as_the_vm_does() {
        // Syntax Steel's lexer got wrong: `fn` is an ordinary name, `+x` one
        // identifier, `|a b|` one symbol; datum comments and labels read.
        let src = "(define (fn +x) (list +x '|a b| #;(ignored) '#0=(1 . #0#)))\n(fn 1)";
        let a = analyze(src, &Macros::new());
        assert!(a.error.is_none(), "{:?}", a.error);
        let (_, d) = a.at(src.rfind("fn 1").unwrap() as u32).unwrap();
        assert_eq!(d.unwrap().name, "fn");
        let (_, d) = a.at(src.rfind("+x)").unwrap() as u32).unwrap();
        assert_eq!(d.unwrap().kind, DefKind::Local);
        let known: HashSet<String> = ["list"].iter().map(|s| s.to_string()).collect();
        assert_eq!(unbound(&a, &known).count(), 0);
    }

    #[test]
    fn macro_uses_are_not_reported_unbound() {
        // A macro that binds `it`: references inside its use resolve where
        // they can but are not reported.
        let src =
            "(define-syntax with-it (syntax-rules () \"Bind IT.\" ((_ e body) (let ((it e)) body))))\n(with-it 1 (+ it 1))\n(my-macro y)";
        let macros = Macros::from([("my-macro".to_string(), None)]);
        let a = analyze(src, &macros);
        let known: HashSet<String> = ["+"].iter().map(|s| s.to_string()).collect();
        assert_eq!(unbound(&a, &known).map(|r| r.name.as_str()).collect::<Vec<_>>(), Vec::<&str>::new());
        let (_, d) = a.at(src.find("with-it 1").unwrap() as u32).unwrap();
        assert_eq!(d.unwrap().kind, DefKind::Macro);
        assert_eq!(d.unwrap().doc.as_deref(), Some("Bind IT."));
    }

    #[test]
    fn checkdoc_finds_what_is_provided_without_a_docstring() {
        let src = "(provide f g h)\n(define (f x) \"Return X.\" x)\n(define (g x) x)\n(define (h a [b 1]) \"returns A\" a)\n(define (k) 1)\n\
                   (define-command (save-it s n) \"Saves it.\" #t)";
        let a = analyze(src, &Macros::new());
        let found: Vec<String> = checkdoc(src, &a).into_iter().map(|(m, _)| m).collect();
        assert_eq!(
            found,
            [
                "Document `g` with a docstring.",
                "h: Start the first line with a capital letter.",
                "h: Make the first line a complete sentence, ending with a period.",
                "h: Use the imperative: \"Return\", not \"returns\".",
                "h: Name the parameter B in the docstring.",
                "save-it: Use the imperative: \"Save\", not \"Saves\".",
            ]
        );
    }

    #[test]
    fn libraries() {
        let src =
            "(define-library (lib) (export f (rename g h)) (import (scheme base)) (begin (define (f) (g)) (define (g) 1)))\n(import (lib))";
        let a = analyze(src, &Macros::new());
        let known: HashSet<String> = HashSet::new();
        assert_eq!(unbound(&a, &known).map(|r| r.name.as_str()).collect::<Vec<_>>(), Vec::<&str>::new());
        assert!(a.top_level().any(|d| d.name == "g"));
    }

    #[test]
    fn reports_reader_errors() {
        let a = analyze("(define (f x)\n  (+ x 1)", &Macros::new());
        let (msg, pos) = a.error.unwrap();
        assert!(msg.contains("expected )"), "{msg}");
        assert!(msg.contains("opened at 1:1"), "{msg}");
        assert_eq!(pos as usize, "(define (f x)\n  (+ x 1)".len());
    }
}
