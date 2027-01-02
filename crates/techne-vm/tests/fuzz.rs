//! Differential fuzzing: random programs must behave the same under the
//! interpreter and the JIT (compiling synchronously, in the background,
//! under GC stress, and without inlining).
//!
//! Every run checks the heap at each collection (`TECHNE_GC_VERIFY`): a
//! stale root fails at the collection after it went stale, naming the
//! slot, where otherwise it fails later or not at all depending on what
//! was allocated where it points.
//!
//! `TECHNE_FUZZ_SEEDS` (default 40) and `TECHNE_FUZZ_START` (default 0) pick
//! the seeds. A mismatch leaves the program in the temp directory and names
//! the seed, so `TECHNE_FUZZ_START=<seed> TECHNE_FUZZ_SEEDS=1` reproduces it.
//!
//! Programs are well-typed by construction, mostly, and always terminate:
//! loops count to small constants, recursion goes through a depth argument
//! that decreases, and functions only call earlier ones. Some expressions are
//! deliberately ill-typed or overflow, to exercise error paths; every test
//! call is wrapped in a `guard` that prints the condition.

use std::{
    fmt::Write as _,
    process::{Command, Stdio},
    time::{Duration, Instant},
};

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        // xorshift64*
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
    fn chance(&mut self, percent: usize) -> bool {
        self.below(100) < percent
    }
    fn pick<'a, T>(&mut self, items: &'a [T]) -> &'a T {
        &items[self.below(items.len())]
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Ty {
    Int,
    Num,
    Bool,
    List,
    Vec,
    Str,
}

const TYPES: [Ty; 6] = [Ty::Int, Ty::Num, Ty::Bool, Ty::List, Ty::Vec, Ty::Str];

struct Fun {
    name: String,
    params: Vec<Ty>,
    ret: Ty,
}

/// Variables in scope with their types; `mutable` ones may be `set!`.
#[derive(Clone, Default)]
struct Env {
    vars: Vec<(String, Ty)>,
}

impl Env {
    fn with(&self, name: &str, ty: Ty) -> Env {
        let mut e = self.clone();
        e.vars.push((name.to_string(), ty));
        e
    }
    fn of(&self, ty: Ty) -> Vec<&str> {
        self.vars.iter().filter(|(_, t)| *t == ty).map(|(n, _)| n.as_str()).collect()
    }
}

/// Loop counters (`i…`) and the recursion depth are never assigned, so
/// loops and recursion still terminate.
fn assignable(var: &str) -> bool {
    var != "depth" && !var.starts_with('i')
}

struct Gen {
    rng: Rng,
    funs: Vec<Fun>,
    /// Small global functions without a depth (`hN`), which compiled
    /// callers may run inline; calls may use those below `helper_limit`.
    helpers: Vec<Fun>,
    helper_limit: usize,
    /// Functions up to this index may be called.
    current: Option<usize>,
    /// The function being generated, which calls itself with a smaller depth.
    this: Option<usize>,
    fresh: usize,
}

impl Gen {
    fn name(&mut self, prefix: &str) -> String {
        self.fresh += 1;
        format!("{prefix}{}", self.fresh)
    }

    fn expr(&mut self, ty: Ty, env: &Env, depth: usize) -> String {
        // Occasionally a variable of another type: type errors.
        if self.rng.chance(2) && !env.vars.is_empty() {
            return self.rng.pick(&env.vars).0.clone();
        }
        let vars = env.of(ty);
        if depth == 0 || self.rng.chance(20) {
            if !vars.is_empty() && self.rng.chance(70) {
                return self.rng.pick(&vars).to_string();
            }
            return self.literal(ty);
        }
        let d = depth - 1;
        // Forms that work for any type.
        match self.rng.below(14) {
            0 => {
                return format!("(if {} {} {})", self.expr(Ty::Bool, env, d), self.expr(ty, env, d), self.expr(ty, env, d));
            }
            1 => {
                let x = self.name("x");
                let t = *self.rng.pick(&TYPES);
                let init = self.expr(t, env, d);
                return format!("(let (({x} {init})) {})", self.expr(ty, &env.with(&x, t), d));
            }
            2 => {
                // A counted loop accumulating a value of this type.
                let (i, acc) = (self.name("i"), self.name("acc"));
                let k = self.rng.below(4) + 1;
                let init = self.expr(ty, env, d);
                let inner = env.with(&i, Ty::Int).with(&acc, ty);
                let step = self.expr(ty, &inner, d);
                return format!(
                    "(let {} (({i} 0) ({acc} {init})) (if (< {i} {k}) ({} (+ {i} 1) {step}) {acc}))",
                    self.loop_name(),
                    self.last_loop()
                );
            }
            3 => {
                // A closure, applied: parameters, captures.
                let x = self.name("x");
                let t = *self.rng.pick(&TYPES);
                let body = self.expr(ty, &env.with(&x, t), d);
                return format!("((lambda ({x}) {body}) {})", self.expr(t, env, d));
            }
            4 => {
                // Mutation of a captured variable through a closure.
                let (c, f) = (self.name("c"), self.name("f"));
                let init = self.expr(ty, env, d);
                let inner = env.with(&c, ty);
                let update = self.expr(ty, &inner, d);
                return format!("(let (({c} {init})) (let (({f} (lambda () (set! {c} {update})))) ({f}) ({f}) {c}))");
            }
            5 => {
                let body = self.expr(ty, env, d);
                let handler = self.expr(ty, env, d);
                let e = self.name("e");
                return format!("(guard ({e} (#t {handler})) {body})");
            }
            6 if self.rng.chance(30) => {
                return format!("(begin (raise {}) {})", self.expr(Ty::Int, env, d), self.literal(ty));
            }
            7 | 8 => {
                if let Some(call) = self.call(ty, env, d) {
                    return call;
                }
            }
            _ => {}
        }
        self.typed(ty, env, d, &vars)
    }

    fn loop_name(&mut self) -> String {
        self.fresh += 1;
        format!("loop{}", self.fresh)
    }
    fn last_loop(&self) -> String {
        format!("loop{}", self.fresh)
    }

    fn literal(&mut self, ty: Ty) -> String {
        match ty {
            Ty::Int => match self.rng.below(10) {
                0 => self.rng.pick(&["140737488355327", "-140737488355328", "2147483648", "-1"]).to_string(),
                _ => (self.rng.below(40) as i64 - 10).to_string(),
            },
            Ty::Num => self.rng.pick(&["0.5", "-2.25", "3.0", "1e10", "0.0", "7"]).to_string(),
            Ty::Bool => self.rng.pick(&["#t", "#f"]).to_string(),
            Ty::List => self.rng.pick(&["'()", "'(1 2 3)", "'(5)", "(list 4 -2 9 0)"]).to_string(),
            Ty::Vec => self.rng.pick(&["(vector 1 2 3)", "(make-vector 4 0)", "(vector)"]).to_string(),
            Ty::Str => self.rng.pick(&["\"ab\"", "\"\"", "\"xyz\"", "\"λx\""]).to_string(),
        }
    }

    fn typed(&mut self, ty: Ty, env: &Env, d: usize, vars: &[&str]) -> String {
        let e = |g: &mut Gen, t: Ty| g.expr(t, env, d);
        match ty {
            Ty::Int => match self.rng.below(18) {
                0 => format!("(+ {} {})", e(self, Ty::Int), e(self, Ty::Int)),
                1 => format!("(- {} {})", e(self, Ty::Int), e(self, Ty::Int)),
                2 => format!("(* {} {})", e(self, Ty::Int), e(self, Ty::Int)),
                3 => {
                    let op = *self.rng.pick(&["quotient", "remainder", "modulo"]);
                    let divisor = if self.rng.chance(80) { self.rng.pick(&["3", "-7", "2", "1"]).to_string() } else { e(self, Ty::Int) };
                    format!("({op} {} {divisor})", e(self, Ty::Int))
                }
                4 => format!("(length {})", e(self, Ty::List)),
                5 => format!("(vector-length {})", e(self, Ty::Vec)),
                6 => format!("(string-length {})", e(self, Ty::Str)),
                7 => format!("(car {})", e(self, Ty::List)),
                8 => {
                    let v = self.name("v");
                    let vec = e(self, Ty::Vec);
                    let idx = e(self, Ty::Int);
                    if self.rng.chance(70) {
                        format!("(let (({v} {vec})) (vector-ref {v} (modulo {idx} (max 1 (vector-length {v})))))")
                    } else {
                        format!("(vector-ref {vec} {idx})")
                    }
                }
                9 => format!("(apply + {})", e(self, Ty::List)),
                10 => format!("(+ {} {})", e(self, Ty::Int), self.rng.below(5)),
                11 if vars.iter().any(|v| assignable(v)) => {
                    // Assignment to a local in scope.
                    let candidates: Vec<&str> = vars.iter().copied().filter(|v| assignable(v)).collect();
                    let v = self.rng.pick(&candidates).to_string();
                    format!("(begin (set! {v} {}) {v})", e(self, Ty::Int))
                }
                12 => format!("(abs {})", e(self, Ty::Int)),
                // Natives through globals the program redefines.
                // Natives known to return fixnums: arithmetic on what they
                // return trusts that only while the global holds them.
                14 if self.rng.chance(50) => format!("(+ {} (str-len {}))", e(self, Ty::Int), e(self, Ty::Str)),
                14 => format!("(str-len {})", e(self, Ty::Str)),
                16 => format!("(* (vec-len {}) {})", e(self, Ty::Vec), e(self, Ty::Int)),
                15 => {
                    let s = self.name("s");
                    let (text, idx) = (e(self, Ty::Str), e(self, Ty::Int));
                    format!("(let (({s} {text})) (char->integer (str-ref {s} (modulo {idx} (max 1 (string-length {s}))))))")
                }
                13 if self.rng.chance(50) => {
                    // Products past 48 bits (boxed integers) and past 64 (errors).
                    let big = *self.rng.pick(&["12345678", "-98765432", "140737488355327", "3037000500", "65536"]);
                    format!("(* {big} {})", e(self, Ty::Int))
                }
                13 => {
                    // A variable assigned in a loop and read only by the
                    // handler of the error that ends the loop.
                    let (v, i, l, x) = (self.name("s"), self.name("i"), self.loop_name(), self.name("e"));
                    let init = e(self, Ty::Int);
                    let k = self.rng.below(4) + 1;
                    let inner = env.with(&i, Ty::Int);
                    let value = self.expr(Ty::Int, &inner, d);
                    // Ended by an instruction's error or a native's.
                    let fail = *self.rng.pick(&["(car '())", "(abs 'x)", "(str-len 0)"]);
                    format!(
                        "(let (({v} {init})) (guard ({x} (#t {v})) (let {l} (({i} 0)) (if (< {i} {k}) (begin (set! {v} {value}) ({l} (+ {i} 1))) {fail}))))"
                    )
                }
                _ => format!("(- {})", e(self, Ty::Int)),
            },
            // Numbers: integers, floats, ratios and, now and then, complex
            // numbers (which the orderings refuse: an error both ways).
            Ty::Num => match self.rng.below(12) {
                0 => format!("(+ {} {})", e(self, Ty::Num), e(self, Ty::Num)),
                1 => format!("(* {} {})", e(self, Ty::Num), e(self, Ty::Int)),
                2 => format!("(- {} {})", e(self, Ty::Int), e(self, Ty::Num)),
                3 => format!("(exact->inexact {})", e(self, Ty::Num)),
                4 => format!("(/ {} 4.0)", e(self, Ty::Num)),
                5 => {
                    // A ratio, or an integer when it divides.
                    let divisor = if self.rng.chance(80) { self.rng.pick(&["3", "-7", "6", "4"]).to_string() } else { e(self, Ty::Int) };
                    format!("(/ {} {divisor})", e(self, Ty::Num))
                }
                6 => format!("(* {} {})", e(self, Ty::Num), e(self, Ty::Num)),
                7 => format!("(exact {})", self.rng.pick(&["0.5", "-2.25", "1e-3", "0.1"])),
                8 => format!("({} {})", self.rng.pick(&["floor", "round", "truncate", "numerator", "denominator"]), e(self, Ty::Num)),
                9 if self.rng.chance(40) => format!("(make-rectangular {} {})", e(self, Ty::Num), e(self, Ty::Num)),
                9 => format!("({} {})", self.rng.pick(&["real-part", "magnitude", "imag-part"]), e(self, Ty::Num)),
                10 if self.rng.chance(30) => format!("(sqrt {})", e(self, Ty::Num)),
                _ => e(self, Ty::Int),
            },
            Ty::Bool => match self.rng.below(9) {
                0 => format!("(< {} {})", e(self, Ty::Int), e(self, Ty::Int)),
                1 => format!("(<= {} {})", e(self, Ty::Num), e(self, Ty::Int)),
                2 => format!("(= {} {})", e(self, Ty::Num), e(self, Ty::Num)),
                3 => format!("(null? {})", e(self, Ty::List)),
                4 => format!("(pair? {})", e(self, Ty::List)),
                5 => format!("(not {})", e(self, Ty::Bool)),
                6 => format!("(and {} {})", e(self, Ty::Bool), e(self, Ty::Bool)),
                7 => format!("(eq? {} {})", e(self, Ty::Int), e(self, Ty::Int)),
                8 if self.rng.chance(50) => format!("(char=? (str-ref {} 0) #\\x)", e(self, Ty::Str)),
                _ => format!("(> {} {})", e(self, Ty::Int), self.rng.below(10)),
            },
            Ty::List => match self.rng.below(9) {
                0 => format!("(cons {} {})", e(self, Ty::Int), e(self, Ty::List)),
                1 => format!("(cdr {})", e(self, Ty::List)),
                2 => format!("(reverse {})", e(self, Ty::List)),
                3 => {
                    let x = self.name("x");
                    format!("(map (lambda ({x}) {}) {})", self.expr(Ty::Int, &env.with(&x, Ty::Int), d), e(self, Ty::List))
                }
                4 => {
                    let x = self.name("x");
                    format!("(filter (lambda ({x}) {}) {})", self.expr(Ty::Bool, &env.with(&x, Ty::Int), d), e(self, Ty::List))
                }
                5 => format!("(list {} {})", e(self, Ty::Int), e(self, Ty::Int)),
                6 => format!("(append {} {})", e(self, Ty::List), e(self, Ty::List)),
                7 => format!("(iota {})", self.rng.below(6)),
                _ => format!("(vector->list {})", e(self, Ty::Vec)),
            },
            Ty::Vec => match self.rng.below(3) {
                0 => format!("(make-vector {} {})", self.rng.below(5), e(self, Ty::Int)),
                1 => {
                    let v = self.name("v");
                    let x = e(self, Ty::Int);
                    format!("(let (({v} (make-vector 3 0))) (vector-set! {v} 1 {x}) {v})")
                }
                _ => format!("(list->vector {})", e(self, Ty::List)),
            },
            Ty::Str => match self.rng.below(3) {
                0 => format!("(number->string {})", e(self, Ty::Int)),
                1 => format!("(string-append {} {})", e(self, Ty::Str), e(self, Ty::Str)),
                _ => format!("(substring \"abcdef\" 0 {})", self.rng.below(7)),
            },
        }
    }

    /// A call returning `ty`: an earlier function, or this one with a
    /// smaller depth.
    fn call(&mut self, ty: Ty, env: &Env, d: usize) -> Option<String> {
        let helpers: Vec<usize> = (0..self.helper_limit).filter(|&i| self.helpers[i].ret == ty).collect();
        if !helpers.is_empty() && (self.current.is_none() || self.rng.chance(40)) {
            let h = *self.rng.pick(&helpers);
            let params = self.helpers[h].params.clone();
            let args: Vec<String> = params.iter().map(|&t| self.expr(t, env, d)).collect();
            return Some(format!("({} {})", self.helpers[h].name, args.join(" ")));
        }
        let current = self.current?;
        let candidates: Vec<usize> = (0..=current).filter(|&i| self.funs[i].ret == ty).collect();
        if candidates.is_empty() {
            return None;
        }
        let f = *self.rng.pick(&candidates);
        let params = self.funs[f].params.clone();
        let args: Vec<String> = params.iter().map(|&t| self.expr(t, env, d)).collect();
        let name = self.funs[f].name.clone();
        let depth = if Some(f) == self.this { "(- depth 1)".to_string() } else { self.rng.below(3).to_string() };
        Some(format!("({name} {depth} {})", args.join(" ")))
    }

    /// Helper `k`'s parameters and body (of type `ret`), calling only
    /// helpers before it, and using the `captured` variable (of type `ret`)
    /// if any.
    fn helper(&mut self, k: usize, ret: Ty, captured: Option<&str>) -> (String, String) {
        let (current, this, limit) = (self.current.take(), self.this.take(), self.helper_limit);
        self.helper_limit = k;
        let mut env = captured.map_or_else(Env::default, |c| Env::default().with(c, ret));
        let names: Vec<String> = self.helpers[k]
            .params
            .clone()
            .iter()
            .enumerate()
            .map(|(i, &t)| {
                let n = format!("a{i}");
                env = env.with(&n, t);
                n
            })
            .collect();
        let depth = 1 + self.rng.below(2);
        // Mostly small enough to run inline (no loops, closures or
        // handlers), and then now and then calling an earlier helper first,
        // its value used after (the helpers' frames nest), or in tail
        // position.
        let small = self.rng.chance(80);
        let expr = |g: &mut Gen, ty: Ty, env: &Env, depth: usize| {
            let mut e = g.expr(ty, env, depth);
            for _ in 0..40 {
                if !small || !["loop", "lambda", "guard", "call/cc", "dynamic-wind"].iter().any(|w| e.contains(w)) {
                    break;
                }
                e = g.expr(ty, env, depth);
            }
            e
        };
        let body = match self.rng.below(100) {
            n if k > 0 && n < 35 => {
                let j = self.rng.below(k);
                let (r, t) = (format!("r{k}"), self.helpers[j].ret);
                let args: Vec<String> = self.helpers[j].params.clone().iter().map(|&t| expr(self, t, &env, 1)).collect();
                let body = expr(self, ret, &env.with(&r, t), depth);
                format!("(let (({r} (h{j} {}))) {body})", args.join(" "))
            }
            n if k > 0 && n < 50 && self.helpers[..k].iter().any(|h| h.ret == ret) => {
                let js: Vec<usize> = (0..k).filter(|&j| self.helpers[j].ret == ret).collect();
                let j = *self.rng.pick(&js);
                let args: Vec<String> = self.helpers[j].params.clone().iter().map(|&t| expr(self, t, &env, 1)).collect();
                format!("(h{j} {})", args.join(" "))
            }
            _ => expr(self, ret, &env, depth),
        };
        (self.current, self.this, self.helper_limit) = (current, this, limit);
        (names.join(" "), body)
    }

    fn function(&mut self, index: usize) -> String {
        self.current = Some(index);
        self.this = Some(index);
        let fun = &self.funs[index];
        let (name, params, ret) = (fun.name.clone(), fun.params.clone(), fun.ret);
        let mut env = Env::default().with("depth", Ty::Int);
        let names: Vec<String> = params
            .iter()
            .enumerate()
            .map(|(i, &t)| {
                let n = format!("p{i}");
                env = env.with(&n, t);
                n
            })
            .collect();
        // The base case may only call earlier functions.
        self.this = None;
        self.current = index.checked_sub(1);
        let base = self.expr(ret, &env, 2);
        self.current = Some(index);
        self.this = Some(index);
        // Now and then a tail call of a helper, which may run inline in
        // this function's frame.
        let helpers: Vec<usize> = (0..self.helper_limit).filter(|&i| self.helpers[i].ret == ret).collect();
        let body = if !helpers.is_empty() && self.rng.chance(25) {
            let h = *self.rng.pick(&helpers);
            let params = self.helpers[h].params.clone();
            let args: Vec<String> = params.iter().map(|&t| self.expr(t, &env, 2)).collect();
            format!("({} {})", self.helpers[h].name, args.join(" "))
        } else {
            self.expr(ret, &env, 3)
        };
        self.this = None;
        format!("(define ({name} depth {})\n  (if (<= depth 0) {base}\n      {body}))\n", names.join(" "))
    }

    fn program(seed: u64) -> String {
        let mut g = Gen {
            rng: Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1),
            funs: Vec::new(),
            helpers: Vec::new(),
            helper_limit: 0,
            current: None,
            this: None,
            fresh: 0,
        };
        let n = g.rng.below(4) + 2;
        for i in 0..n {
            let params = (0..g.rng.below(3) + 1).map(|_| *g.rng.pick(&TYPES)).collect();
            let ret = *g.rng.pick(&TYPES);
            g.funs.push(Fun { name: format!("f{i}"), params, ret });
        }
        let mut out = String::from(
            "(define results '())\n\
             (define (record x) (set! results (cons x results)))\n\
             (define str-len string-length)\n\
             (define str-ref string-ref)\n\
             (define vec-len vector-length)\n\
             (define hits 0)\n\
             (define counts (vector 0))\n\
             (define (try thunk) (guard (e (#t (list 'err (if (error-object? e) (condition/report-string e) e)))) (thunk)))\n",
        );
        for k in 0..g.rng.below(4) {
            let params = (0..g.rng.below(3)).map(|_| *g.rng.pick(&TYPES)).collect();
            // Now and then a closure counting in a captured variable and
            // collecting garbage: the variable's box moves while it runs
            // (the first time), and what it counted is read by its next call.
            let closure = g.rng.chance(35);
            let ret = if closure { Ty::Int } else { *g.rng.pick(&TYPES) };
            g.helpers.push(Fun { name: format!("h{k}"), params, ret });
            if closure {
                let cap = format!("cap{k}");
                let (params, step) = g.helper(k, ret, Some(&cap));
                let _ = writeln!(
                    out,
                    "(define h{k} (let (({cap} 0)) (lambda ({params}) (collect-garbage) (set! {cap} (+ {cap} {step})) {cap})))"
                );
            } else {
                let (params, body) = g.helper(k, ret, None);
                // Now and then counting its calls first: what follows may
                // leave native code after that count changed.
                let count = *g.rng.pick(&["", "(set! hits (+ hits 1)) ", "(vector-set! counts 0 (+ 1 (vector-ref counts 0))) "]);
                let _ = writeln!(out, "(define (h{k} {params}) {count}{body})");
            }
        }
        g.helper_limit = g.helpers.len();
        for i in 0..n {
            out.push_str(&g.function(i));
        }
        g.current = Some(n - 1);
        let rounds = 2 + g.rng.below(2);
        for round in 0..rounds {
            // Each function enough times to be compiled in every JIT mode.
            let env = Env::default().with("i", Ty::Int);
            let mut calls = String::new();
            for f in 0..n {
                let params = g.funs[f].params.clone();
                let args: Vec<String> = params.iter().map(|&t| g.expr(t, &env, 2)).collect();
                let depth = g.rng.below(4);
                let _ = write!(calls, " (record (try (lambda () ({} {depth} {}))))", g.funs[f].name, args.join(" "));
            }
            if g.rng.chance(30) {
                // In tasks, to be preempted inside compiled code.
                let _ = writeln!(
                    out,
                    "(let ((t (spawn (lambda () (let loop ((i 0)) (when (< i 25) {calls} (loop (+ i 1)))) 'done))))\n  (record (task-join t)))"
                );
            } else {
                let _ = writeln!(out, "(let loop ((i 0)) (when (< i 25) {calls} (loop (+ i 1))))");
            }
            if round + 1 < rounds && g.rng.chance(30) {
                // Redefine a global holding a native: call sites
                // specialised for the native.
                let (var, value) = *g.rng.pick(&[
                    ("str-len", "vector-length"),
                    ("str-len", "(lambda (s) (+ 1 (string-length s)))"),
                    ("str-len", "string->number"),
                    ("str-len", "(lambda (s) 0.5)"),
                    ("vec-len", "(lambda (v) (if (vector? v) 140737488355327 'x))"),
                    ("vec-len", "vector-length"),
                    ("str-ref", "(lambda (s i) #\\x)"),
                    ("str-ref", "vector-ref"),
                    ("str-ref", "string-ref"),
                ]);
                let _ = writeln!(out, "(set! {var} {value})");
            }
            if round + 1 < rounds && !g.helpers.is_empty() && g.rng.chance(40) {
                // Redefine a helper (now and then returning numbers of
                // another kind): call sites running it inline.
                let k = g.rng.below(g.helpers.len());
                let ret = if g.helpers[k].ret == Ty::Int && g.rng.chance(30) { Ty::Num } else { g.helpers[k].ret };
                let (params, body) = g.helper(k, ret, None);
                let _ = writeln!(out, "(set! h{k} (lambda ({params}) {body}))");
            }
            if round + 1 < rounds && g.rng.chance(60) {
                // Redefine a function: call sites specialised for it.
                let f = g.rng.below(n);
                let text = g.function(f);
                let text = text.replacen(&format!("(define ({} ", g.funs[f].name), "(set! FN (lambda (", 1).replace("FN", &g.funs[f].name);
                let _ = writeln!(out, "{})", text.trim_end());
                g.current = Some(n - 1);
            }
        }
        out.push_str("(for-each (lambda (r) (write r) (newline)) (reverse results))\n(write (list hits counts))\n");
        out
    }
}

struct Outcome {
    stdout: String,
    stderr: String,
    status: Option<i32>,
}

/// Run `file` with `env`; `None` on timeout.
fn run(file: &std::path::Path, env: &[(&str, &str)], timeout: Duration) -> Option<Outcome> {
    run_with_args(file, env, timeout, &[])
}

fn run_with_args(file: &std::path::Path, env: &[(&str, &str)], timeout: Duration, args: &[&str]) -> Option<Outcome> {
    let mut child = Command::new(env!("CARGO_BIN_EXE_techne-vm"))
        .args(args)
        .arg(file)
        .env_remove("TECHNE_JIT_STATS")
        .env_remove("TECHNE_IR")
        .env_remove("TECHNE_JIT")
        .env_remove("TECHNE_JIT_SYNC")
        .env_remove("TECHNE_GC_STRESS")
        .env_remove("TECHNE_JIT_INLINE")
        .env("TECHNE_GC_VERIFY", "1")
        .envs(env.iter().copied())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    // Drained while it runs: a program printing more than a pipe holds
    // would wait for a reader, and seem not to end.
    let drain = |mut pipe: Box<dyn std::io::Read + Send>| {
        std::thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = pipe.read_to_end(&mut bytes);
            String::from_utf8_lossy(&bytes).into_owned()
        })
    };
    let (stdout, stderr) = (drain(Box::new(child.stdout.take().unwrap())), drain(Box::new(child.stderr.take().unwrap())));
    let started = Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait().unwrap() {
            break status;
        }
        if started.elapsed() > timeout {
            let _ = child.kill();
            let _ = child.wait();
            return None;
        }
        std::thread::sleep(Duration::from_millis(2));
    };
    let stderr = stderr.join().unwrap();
    assert!(!stderr.contains("TECHNE_GC_VERIFY:"), "{} with {env:?}:\n{stderr}", file.display());
    Some(Outcome { stdout: stdout.join().unwrap(), stderr, status: status.code() })
}

/// What a run printed, as two engines must agree on it: a refusal for
/// memory says where the world was refused, not what it held then, which
/// differs by what each engine holds besides the heap.
fn agreed(text: &str) -> String {
    const OOM: &str = "out of memory: ";
    text.lines()
        .map(|line| match line.find(OOM) {
            // The VM's refusals only (`Vm::refusal`, `Vm::out_of_memory`):
            // what it says of sizes after them is dropped.
            Some(at) if line[at + OOM.len()..].starts_with(|c: char| c.is_ascii_digit() || c == 'p') => &line[..at + OOM.len()],
            _ => line,
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn env_num(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

#[test]
fn jit_matches_interpreter() {
    let seeds = env_num("TECHNE_FUZZ_SEEDS", 40);
    let start = env_num("TECHNE_FUZZ_START", 0);
    let dir = std::env::temp_dir().join(format!("techne-fuzz-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let modes: [&[(&str, &str)]; 5] = [
        &[("TECHNE_JIT", "1")],
        &[("TECHNE_JIT", "20")],
        &[("TECHNE_JIT", "1"), ("TECHNE_GC_STRESS", "1")],
        &[("TECHNE_JIT", "5"), ("TECHNE_GC_STRESS", "1")],
        &[("TECHNE_JIT", "1"), ("TECHNE_JIT_INLINE", "0")],
    ];
    const SLOW: Duration = Duration::from_secs(120);
    let (mut ran, mut errors, mut skipped, mut slow) = (0, 0, 0, 0);
    for seed in start..start + seeds {
        let program = Gen::program(seed);
        let file = dir.join(format!("seed-{seed}.scm"));
        std::fs::write(&file, &program).unwrap();
        let Some(reference) = run(&file, &[("TECHNE_JIT", "0")], Duration::from_secs(10)) else {
            skipped += 1;
            continue;
        };
        assert!(!reference.stderr.contains("panicked"), "seed {seed}: the interpreter panicked: {}\n{}", file.display(), reference.stderr);
        ran += 1;
        errors += reference.stdout.matches("(err ").count().min(1);
        // Force installation while profiling to exercise the counters even
        // for short-lived programs. Keep the ordinary asynchronous runs too.
        let profiled = &[("TECHNE_JIT", "1"), ("TECHNE_JIT_SYNC", "1")][..];
        // Whether the interpreter ends in time under the stress: asked once.
        let mut stressed_ends = None;
        for (mode, args) in modes.into_iter().map(|m| (m, &[][..])).chain([(profiled, &["--profile", "--"][..])]) {
            let Some(got) = run_with_args(&file, mode, SLOW, args) else {
                // Collecting at every allocation, a program keeping much
                // alive takes minutes in the interpreter too (seed
                // 104104076): slow, not hung.
                if mode.contains(&("TECHNE_GC_STRESS", "1"))
                    && !*stressed_ends.get_or_insert_with(|| run(&file, &[("TECHNE_JIT", "0"), ("TECHNE_GC_STRESS", "1")], SLOW).is_some())
                {
                    slow += 1;
                    continue;
                }
                panic!("seed {seed} timed out with {mode:?} (interpreter finished): {}", file.display());
            };
            assert!(
                agreed(&got.stdout) == agreed(&reference.stdout)
                    && agreed(&got.stderr) == agreed(&reference.stderr)
                    && got.status == reference.status,
                "seed {seed} differs with {mode:?}: {}\n--- interpreter (status {:?})\n{}{}\n--- JIT (status {:?})\n{}{}",
                file.display(),
                reference.status,
                reference.stdout,
                reference.stderr,
                got.status,
                got.stdout,
                got.stderr
            );
        }
        std::fs::remove_file(&file).unwrap();
    }
    eprintln!("fuzz: {ran} programs ({errors} with caught errors), {skipped} skipped (interpreter timeout), {slow} stressed runs too slow");
    assert!(ran > seeds / 2, "most generated programs should run");
}

/// Compare the optimizer intervention, not only two execution engines
/// consuming the same potentially wrong optimized bytecode.
#[test]
#[ignore = "long optimizer differential campaign; run explicitly with --ignored"]
fn experimental_ir_matches_unoptimized_interpreter() {
    let seeds = env_num("TECHNE_FUZZ_SEEDS", 40);
    let start = env_num("TECHNE_FUZZ_START", 0);
    let dir = std::env::temp_dir().join(format!("techne-fuzz-ir-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut ran = 0;
    for seed in start..start + seeds {
        let file = dir.join(format!("seed-{seed}.scm"));
        std::fs::write(&file, Gen::program(seed)).unwrap();
        let Some(reference) = run(&file, &[("TECHNE_IR", "0"), ("TECHNE_JIT", "0")], Duration::from_secs(10)) else { continue };
        ran += 1;
        for mode in [&[("TECHNE_JIT", "0")][..], &[("TECHNE_JIT", "1")], &[("TECHNE_JIT", "1"), ("TECHNE_GC_STRESS", "1")]] {
            let got = run(&file, mode, Duration::from_secs(120)).expect("optimized program terminates");
            assert!(
                agreed(&got.stdout) == agreed(&reference.stdout)
                    && got.status == reference.status
                    && agreed(&got.stderr) == agreed(&reference.stderr),
                "seed {seed} differs with {mode:?}: {}\n--- reference\n{}{}\n--- optimized\n{}{}",
                file.display(),
                reference.stdout,
                reference.stderr,
                got.stdout,
                got.stderr
            );
        }
        std::fs::remove_file(file).unwrap();
    }
    assert!(ran > seeds / 2, "most generated programs should run");
}

/// An integer near an edge of fixnums (48 bits), of `i64`, or at random
/// within 64 bits: where the representations and fast paths change.
fn edge_int(rng: &mut Rng) -> i128 {
    let magnitude = if rng.chance(70) {
        let edge = 1i128 << *rng.pick(&[0, 16, 31, 32, 46, 47, 48, 62, 63]);
        edge + rng.below(7) as i128 - 3
    } else {
        (rng.next() >> rng.below(64)) as i128
    };
    let v = if rng.chance(50) { -magnitude } else { magnitude };
    v.clamp(-(1 << 63), 1 << 63)
}

#[test]
fn integer_arithmetic_is_exact() {
    // Interpreter and JIT share the slow paths, so comparing them cannot
    // catch their bugs: check against exact `i128` results instead.
    let seeds = env_num("TECHNE_FUZZ_SEEDS", 40);
    let start = env_num("TECHNE_FUZZ_START", 0);
    let dir = std::env::temp_dir().join(format!("techne-fuzz-int-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let bool = |b: bool| if b { "#t" } else { "#f" };
    for seed in start..start + seeds {
        let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
        let pairs: Vec<(i128, i128)> = (0..100).map(|_| (edge_int(&mut rng), edge_int(&mut rng))).collect();
        // Compiled instructions, their slow paths, and the natives.
        let mut program = String::from(
            "(define (ops a b) (list (+ a b) (- a b) (* a b) (+ a 1) (- a 1) (< a b) (= a b)))
            (define (division a b) (if (= b 0) '() (list (quotient a b) (remainder a b) (modulo a b))))
            (define (natives a b) (list (apply + (list a b)) (apply - (list a b)) (apply * (list a b)) (+ a b 0)))
            (for-each (lambda (p) (write (list (ops (car p) (cdr p)) (division (car p) (cdr p)) (natives (car p) (cdr p)))) (newline))
              '(",
        );
        let mut expected = String::new();
        for &(a, b) in &pairs {
            write!(program, "({a} . {b}) ").unwrap();
            let (s, d, p) = (a + b, a - b, a * b);
            let division = if b == 0 {
                "()".to_string()
            } else {
                let r = a % b;
                let m = if r != 0 && (r < 0) != (b < 0) { r + b } else { r };
                format!("({} {r} {m})", a / b)
            };
            let ops = format!("({s} {d} {p} {} {} {} {})", a + 1, a - 1, bool(a < b), bool(a == b));
            writeln!(expected, "({ops} {division} ({s} {d} {p} {s}))").unwrap();
        }
        program.push_str("))\n");
        let file = dir.join(format!("seed-{seed}.scm"));
        std::fs::write(&file, &program).unwrap();
        for mode in [&[("TECHNE_JIT", "0")][..], &[("TECHNE_JIT", "1")], &[("TECHNE_JIT", "1"), ("TECHNE_GC_STRESS", "1")]] {
            let got = run(&file, mode, Duration::from_secs(60)).unwrap_or_else(|| panic!("seed {seed} timed out with {mode:?}"));
            if got.stdout != expected {
                let line = got.stdout.lines().zip(expected.lines()).position(|(g, e)| g != e);
                panic!(
                    "seed {seed} with {mode:?}: {}\nfirst difference at pair {line:?}\n--- got\n{}{}\n--- expected\n{expected}",
                    file.display(),
                    got.stdout,
                    got.stderr
                );
            }
        }
        std::fs::remove_file(&file).unwrap();
    }
}

#[test]
fn programs_are_mostly_valid() {
    // Guards the generator itself: most programs run to the end.
    let dir = std::env::temp_dir().join(format!("techne-fuzz-valid-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let finished = (0..20)
        .filter(|&seed| {
            let file = dir.join(format!("seed-{seed}.scm"));
            std::fs::write(&file, Gen::program(seed)).unwrap();
            run(&file, &[("TECHNE_JIT", "0")], Duration::from_secs(10)).is_some_and(|o| o.status == Some(0))
        })
        .count();
    assert!(finished >= 15, "only {finished}/20 generated programs ran to the end");
}
