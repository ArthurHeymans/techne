//! Reflect the compiler's own resolved expression, not a second expansion of
//! the source. Only direct calls may cross the boundary. The receiver gets
//! the procedure compiled from that same expression, so what it checks is
//! what runs.
//!
//! `%closed-code` lifts the globals called to immutable lexical captures, so
//! that the receiver sees exactly the procedures the code will call, even
//! across a subsequent set! or reload. `%live-code` leaves the calls as they
//! are in any definition and tells the receiver which bindings they use.

use super::*;

/// The globals that reflected code calls, in the order of their numbers.
enum Callees {
    Live(Vec<u32>),
    /// Each with the variable that captures its value.
    Closed(Vec<(u32, VarId)>),
}

struct Reflection {
    /// The first variable of the code. Local numbers count from it.
    base: VarId,
    callees: Callees,
}

impl Reflection {
    /// The form that reflects, for messages.
    fn form(&self) -> &'static str {
        match self.callees {
            Callees::Live(_) => "%live-code",
            Callees::Closed(_) => "%closed-code",
        }
    }
}

impl Compiler<'_> {
    /// The value of global `g`, defined as FORM: what the receiver returns.
    pub(super) fn live_code(&mut self, g: u32, form: &Sexp) -> R<Expr> {
        let Some([_, receiver, params, body @ ..]) = form.list() else {
            return err("%live-code: expected receiver, parameters and body");
        };
        if body.is_empty() || !params.list().is_some_and(|ps| ps.iter().all(|p| p.sym().is_some())) {
            return err("%live-code: expected a fixed-arity procedure");
        }
        let receiver = self.expr(receiver)?;
        let mut r = Reflection { base: self.vars.len(), callees: Callees::Live(vec![]) };
        let f = self.reflecting(self.vm.global_name(g), params, body)?;
        if !self.funcs[f].free.is_empty() {
            return err("%live-code: cannot capture a lexical variable");
        }
        let tree = self.reflect_body(f, &mut r)?;
        let Callees::Live(slots) = r.callees else { unreachable!() };
        let slots = list(slots.into_iter().map(|g| Sexp::Int(i64::from(g))).collect());
        // It keeps the module of the binding, as any reference to it does.
        let binding = self.new_fn("binding".into(), self.fn_stack.last().copied());
        self.funcs[binding].body = Some(Expr::Global(g));
        let args = vec![Expr::Lambda(f), Expr::Const(tree), Expr::Const(slots), self.identity(g), Expr::Lambda(binding)];
        Ok(Expr::Call(Box::new(receiver), args, self.at(form.pos()).into()))
    }

    /// Compile a procedure without inlining or dropping any of its code.
    fn reflecting(&mut self, name: Rc<str>, params: &Sexp, body: &[Sexp]) -> R<FnId> {
        self.reflecting = true;
        let proc = self.lambda(name, params, body);
        self.reflecting = false;
        let Expr::Lambda(f) = proc? else { return err("%closed-code: expected a lambda") };
        Ok(f)
    }

    fn reflect_body(&mut self, f: FnId, r: &mut Reflection) -> R<Sexp> {
        let mut body = self.funcs[f].body.take().unwrap();
        let tree = self.reflect_expr(&mut body, r, 0);
        self.funcs[f].body = Some(body);
        tree
    }

    pub(super) fn closed_code(&mut self, items: &[Sexp], pos: Pos) -> R<Expr> {
        // With a docstring the first name is the procedure's own, as in
        // `define`, but bound to this closure rather than to a global.
        let (receiver, header, body) = match items {
            [_, receiver, header, _] => (receiver, header, &items[3..]),
            [_, receiver, header, Sexp::Str(_), _] => (receiver, header, &items[3..]),
            _ => return err("%closed-code: expected receiver, parameters and expression"),
        };
        let names = header.list().filter(|ps| !self.reflecting && ps.iter().all(|p| p.sym().is_some()));
        let Some(names) = names else { return err("%closed-code: expected a non-nested fixed-arity procedure") };
        let (own, params) = match (body, names) {
            ([_], _) => (None, names),
            (_, [own, params @ ..]) => (own.sym(), params),
            _ => return err("%closed-code: expected a procedure name"),
        };
        let receiver = self.expr(receiver)?;
        let mut r = Reflection { base: self.vars.len(), callees: Callees::Closed(vec![]) };
        let own = own.map(|name| (name, self.new_var()));
        if let Some((_, v)) = own {
            // As in `letrec`: the closure captures it before it has a value.
            self.vars[v].assigned = true;
        }
        self.scopes.push(own.iter().map(|&(name, v)| (name, Binding::Var(v))).collect());
        let title = own.map_or("closed".into(), |(name, _)| display_name(name));
        let f = self.reflecting(title, &list(params.to_vec()), body);
        self.scopes.pop();
        let f = f?;
        if self.funcs[f].free.iter().any(|v| own.is_none_or(|(_, own)| own != *v)) {
            return err("%closed-code: cannot capture a lexical variable or shadowed operator");
        }
        let tree = self.reflect_body(f, &mut r)?;
        let Callees::Closed(captures) = r.callees else { unreachable!() };
        let mut args = vec![own.map_or(Expr::Lambda(f), |(_, v)| Expr::Local(v)), Expr::Const(tree)];
        let mut bindings = Vec::new();
        for (global, local) in captures {
            self.vars[local].captured = true;
            self.funcs[f].free.push(local);
            bindings.push((local, Expr::Global(global)));
            args.push(Expr::Local(local));
        }
        let mut call = Expr::Call(Box::new(receiver), args, pos.into());
        if let Some((_, v)) = own {
            call = Expr::Letrec(vec![(v, Expr::Lambda(f))], Box::new(call));
        }
        Ok(Expr::Let(bindings, Box::new(call)))
    }

    fn reflect_expr(&mut self, e: &mut Expr, r: &mut Reflection, depth: usize) -> R<Sexp> {
        self.step()?;
        // The provers' evaluators have a fixed depth.
        if matches!(r.callees, Callees::Closed(_)) && depth > 128 {
            return err("%closed-code: expression too deep");
        }
        crate::nested(|| self.reflect_node(e, r, depth))
    }

    fn reflect_node(&mut self, e: &mut Expr, r: &mut Reflection, depth: usize) -> R<Sexp> {
        let tag = |name| Sexp::Sym(intern(name));
        let base = r.base;
        let id = |v: VarId| Sexp::Int((v - base) as i64);
        if let Expr::Call(callee, xs, site) = e
            && let Expr::Global(g) = **callee
        {
            let i = match &mut r.callees {
                Callees::Live(slots) => slots.iter().position(|slot| *slot == g).unwrap_or_else(|| {
                    slots.push(g);
                    slots.len() - 1
                }),
                Callees::Closed(captures) => captures.iter().position(|(slot, _)| *slot == g).unwrap_or_else(|| {
                    captures.push((g, self.new_var()));
                    captures.len() - 1
                }),
            };
            let name = self.vm.global_name(g);
            let native = self.vm.inlinable(g);
            let mut form = vec![tag("call"), Sexp::Int(i as i64), Sexp::Sym(intern(&name)), Sexp::Bool(native)];
            for x in xs.iter_mut() {
                form.push(self.reflect_expr(x, r, depth + 1)?);
            }
            // The receiver has the identity of the callee. The code itself
            // can use a primitive in place, as `compound` would have.
            match prim_form(&name, xs.len()).filter(|_| native) {
                Some(p) => *e = fold(build_prim(p, std::mem::take(xs), site.pos)),
                None => {
                    if let Callees::Closed(captures) = &r.callees {
                        **callee = Expr::Local(captures[i].1);
                    }
                }
            }
            return Ok(list(form));
        }
        // A datum label on an atom has no meaning left.
        if let Expr::Const(s @ Sexp::Labeled(..)) = e
            && let datum @ (Sexp::Int(_) | Sexp::BigInt(_) | Sexp::Bool(_) | Sexp::Str(_)) = unlabel(s)
        {
            *e = Expr::Const(datum.clone());
        }
        let mut sub = |e: &mut Expr| self.reflect_expr(e, r, depth + 1);
        Ok(match e {
            Expr::Const(s @ (Sexp::Int(_) | Sexp::BigInt(_) | Sexp::Bool(_))) => s.clone(),
            // Preserve labels, diagnostics and the no-value branch of unless.
            // Keep literals tagged so none can be mistaken for an IR node.
            Expr::Const(s @ (Sexp::Sym(_) | Sexp::Keyword(_) | Sexp::Str(_))) => list(vec![tag("literal"), s.clone()]),
            Expr::Const(s) if s.list().is_some_and(<[_]>::is_empty) => list(vec![tag("literal"), s.clone()]),
            Expr::Void => list(vec![tag("void")]),
            Expr::Local(v) => list(vec![tag("local"), id(*v)]),
            Expr::If(c, t, f) => list(vec![tag("if"), sub(c)?, sub(t)?, sub(f)?]),
            Expr::Let(bs, body) => {
                let binds = bs.iter_mut().map(|(v, x)| Ok(list(vec![id(*v), sub(x)?]))).collect::<R<_>>()?;
                list(vec![tag("let"), list(binds), sub(body)?])
            }
            // The procedure being defined, or a parameter. The receiver
            // decides which it may call.
            Expr::Call(callee, xs, _) if matches!(**callee, Expr::Local(_)) => {
                let Expr::Local(v) = **callee else { unreachable!() };
                let mut form = vec![tag("call-local"), id(v)];
                for x in xs {
                    form.push(self.reflect_expr(x, r, depth + 1)?);
                }
                list(form)
            }
            Expr::Call(..) => return err(format!("{}: cannot use a computed procedure here", r.form())),
            Expr::Seq(xs) | Expr::And(xs) | Expr::Or(xs) => {
                let args = xs.iter_mut().map(sub).collect::<R<Vec<_>>>()?;
                let head = match e {
                    Expr::Seq(_) => "begin",
                    Expr::And(_) => "and",
                    _ => "or",
                };
                list(std::iter::once(tag(head)).chain(args).collect())
            }
            other => {
                let what = match other {
                    Expr::Lambda(_) => "lambda",
                    Expr::SetLocal(..) | Expr::SetGlobal(..) => "set!",
                    Expr::Global(_) => "a global variable as a value",
                    Expr::Letrec(..) | Expr::Loop(..) | Expr::LoopCall(..) => "a local procedure or loop",
                    Expr::Const(_) => "this literal",
                    _ => "this form",
                };
                return err(format!("{}: cannot use {what} here", r.form()));
            }
        })
    }
}
