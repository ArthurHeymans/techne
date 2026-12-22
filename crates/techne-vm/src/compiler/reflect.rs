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
            Expr::Seq(_) | Expr::And(_) | Expr::Or(_) | Expr::Call(..) => {
                let (mut form, args) = match e {
                    Expr::Seq(xs) => (vec![tag("begin")], xs),
                    Expr::And(xs) => (vec![tag("and")], xs),
                    Expr::Or(xs) => (vec![tag("or")], xs),
                    Expr::Call(callee, xs, _) => {
                        let Expr::Global(g) = **callee else { return err("%closed-code: indirect or shadowed call") };
                        let i = match captures.iter().position(|(slot, _)| *slot == g) {
                            Some(i) => i,
                            None => {
                                captures.push((g, self.new_var()));
                                captures.len() - 1
                            }
                        };
                        **callee = Expr::Local(captures[i].1);
                        let name = Sexp::Sym(intern(&self.vm.global_name(g)));
                        (vec![tag("call"), Sexp::Int(i as i64), name, Sexp::Bool(self.vm.inlinable(g))], xs)
                    }
                    _ => unreachable!(),
                };
                for x in args {
                    form.push(self.reflect_expr(x, base, captures, depth + 1)?);
                }
                list(form)
            }
            _ => return err("%closed-code: expected closed first-order code without mutation"),
        })
    }
}
