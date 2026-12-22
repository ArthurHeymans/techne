//! Reflect the compiler's own resolved expression, not a second expansion of
//! the source. Only direct calls may cross the boundary. Lift those globals
//! to immutable lexical captures so the receiver sees exactly the procedures
//! the compiled code will call, even across a subsequent set! or reload.

use super::*;

impl Compiler<'_> {
    pub(super) fn closed_code(&mut self, items: &[Sexp], pos: Pos) -> R<Expr> {
        let [_, receiver, params, body] = items else { return err("%closed-code: expected receiver, parameters and expression") };
        if self.reflecting || !params.list().is_some_and(|ps| ps.iter().all(|p| p.sym().is_some())) {
            return err("%closed-code: expected a non-nested fixed-arity procedure");
        }
        let receiver = self.expr(receiver)?;
        let base = self.vars.len();
        self.reflecting = true;
        let proc = self.lambda("closed".into(), params, std::slice::from_ref(body));
        self.reflecting = false;
        let Expr::Lambda(f) = proc? else { return err("%closed-code: expected a lambda") };
        if !self.funcs[f].free.is_empty() {
            return err("%closed-code: cannot capture a lexical variable or shadowed operator");
        }
        let mut expr = self.funcs[f].body.take().unwrap();
        let mut captures = Vec::new();
        let data = self.reflect_expr(&mut expr, base, &mut captures, 0)?;
        self.funcs[f].body = Some(expr);
        let mut args = vec![Expr::Lambda(f), Expr::Const(data)];
        let mut bindings = Vec::new();
        for (global, local) in captures {
            self.vars[local].captured = true;
            self.funcs[f].free.push(local);
            bindings.push((local, Expr::Global(global)));
            args.push(Expr::Local(local));
        }
        Ok(Expr::Let(bindings, Box::new(Expr::Call(Box::new(receiver), args, pos.into()))))
    }

    fn reflect_expr(&mut self, e: &mut Expr, base: usize, captures: &mut Vec<(u32, VarId)>, depth: usize) -> R<Sexp> {
        self.step()?;
        if depth > 128 {
            return err("%closed-code: expression too deep");
        }
        crate::nested(|| self.reflect_node(e, base, captures, depth))
    }

    fn reflect_node(&mut self, e: &mut Expr, base: usize, captures: &mut Vec<(u32, VarId)>, depth: usize) -> R<Sexp> {
        let tag = |name| Sexp::Sym(intern(name));
        let id = |v: VarId| Sexp::Int((v - base) as i64);
        if let Expr::Call(callee, xs, site) = e
            && let Expr::Global(g) = **callee
        {
            let i = match captures.iter().position(|(slot, _)| *slot == g) {
                Some(i) => i,
                None => {
                    captures.push((g, self.new_var()));
                    captures.len() - 1
                }
            };
            let name = self.vm.global_name(g);
            let native = self.vm.inlinable(g);
            let mut form = vec![tag("call"), Sexp::Int(i as i64), Sexp::Sym(intern(&name)), Sexp::Bool(native)];
            for x in xs.iter_mut() {
                form.push(self.reflect_expr(x, base, captures, depth + 1)?);
            }
            // The receiver has the identity of the callee. The code itself
            // can use a primitive in place, as `compound` would have.
            match prim_form(&name, xs.len()).filter(|_| native) {
                Some(p) => *e = fold(build_prim(p, std::mem::take(xs), site.pos)),
                None => **callee = Expr::Local(captures[i].1),
            }
            return Ok(list(form));
        }
        let mut sub = |e: &mut Expr| self.reflect_expr(e, base, captures, depth + 1);
        Ok(match e {
            Expr::Const(s @ (Sexp::Int(_) | Sexp::BigInt(_) | Sexp::Bool(_))) => s.clone(),
            // Preserve labels, diagnostics and the no-value branch of unless.
            // Keep literals tagged so none can be mistaken for an IR node.
            Expr::Const(s @ (Sexp::Sym(_) | Sexp::Keyword(_) | Sexp::Str(_))) => list(vec![tag("literal"), s.clone()]),
            Expr::Void => list(vec![tag("void")]),
            Expr::Local(v) => list(vec![tag("local"), id(*v)]),
            Expr::If(c, t, f) => list(vec![tag("if"), sub(c)?, sub(t)?, sub(f)?]),
            Expr::Let(bs, body) => {
                let binds = bs.iter_mut().map(|(v, x)| Ok(list(vec![id(*v), sub(x)?]))).collect::<R<_>>()?;
                list(vec![tag("let"), list(binds), sub(body)?])
            }
            Expr::Call(..) => return err("%closed-code: indirect or shadowed call"),
            Expr::Seq(xs) | Expr::And(xs) | Expr::Or(xs) => {
                let args = xs.iter_mut().map(sub).collect::<R<Vec<_>>>()?;
                let head = match e {
                    Expr::Seq(_) => "begin",
                    Expr::And(_) => "and",
                    _ => "or",
                };
                list(std::iter::once(tag(head)).chain(args).collect())
            }
            _ => return err("%closed-code: expected closed first-order code without mutation"),
        })
    }
}
