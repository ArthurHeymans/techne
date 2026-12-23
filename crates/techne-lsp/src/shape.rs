//! What a macro's operands mean, as its library declares it:
//!
//! ```scheme
//! (define-syntax-shape define-total
//!   (_ (name (x type) ...) result doc (optional #:measure m) body)
//!   (define name doc)
//!   (bind (x ...) m body))
//! ```
//!
//! The server reads declarations as data and never runs them, so a new
//! defining form needs no change here. `(techne syntax-shape)` documents them.

use std::collections::HashSet;

use techne_vm::reader::{Sexp, Syntax, SyntaxKind, symbol_name};

use crate::analysis::{Span, head, ident, list};

#[derive(Debug, PartialEq, Eq)]
enum Word {
    Symbol(String),
    Keyword(String),
}

impl Word {
    fn of(form: &Syntax) -> Option<Self> {
        match &form.kind {
            SyntaxKind::Atom(Sexp::Sym(s)) => Some(Self::Symbol(symbol_name(*s).to_string())),
            SyntaxKind::Atom(Sexp::Keyword(k)) => Some(Self::Keyword(symbol_name(*k).to_string())),
            _ => None,
        }
    }
}

#[derive(Debug)]
enum Pattern {
    Ignored,
    /// A variable, by the number of its place in the shape.
    Var(usize),
    /// A quoted symbol or a keyword, as written in the use.
    Word(Word),
    List(Operands),
}

/// The items of a list, and the place of a variable for the rest, if any.
#[derive(Default, Debug)]
struct Operands {
    items: Vec<Item>,
    tail: Option<usize>,
}

#[derive(Debug)]
enum Item {
    One(Pattern),
    /// `pattern ...`, numbered in the order the shape has them.
    Many(usize, Pattern),
    /// `(optional pattern ...)`: all of them or none.
    Optional(Vec<Item>),
}

/// Where the pattern has a variable. Alternatives, such as two optional
/// groups, may share a name, so a name can have several places.
#[derive(Debug)]
struct Place {
    name: String,
    /// The repetitions around it, outermost first.
    within: Vec<usize>,
}

#[derive(Debug)]
pub struct Shape {
    operands: Operands,
    places: Vec<Place>,
    repetitions: usize,
    /// `(define name [doc])`
    pub defines: Vec<(String, Option<String>)>,
    /// `(bind (var ...) form ...)`: what binds, and the variables that see it.
    pub binds: Vec<(Vec<String>, Vec<String>)>,
    /// `(ignore var ...)`: neither definitions nor code.
    ignored: HashSet<String>,
}

/// What a variable matched in one place: one form, or all that `x ...` or
/// a tail did.
#[derive(Debug)]
pub struct Run<'a> {
    pub place: usize,
    pub forms: Vec<&'a Syntax>,
    pub many: bool,
}

/// The matches of a use outside any repetition, or of one repeat.
#[derive(Default, Debug)]
pub struct Match<'a> {
    pub runs: Vec<Run<'a>>,
    /// The list that a place is the head of: `(name x ...)` for `name`.
    pub headers: Vec<(usize, Span)>,
    /// Each repeat of the repetitions directly within this one.
    pub repeats: Vec<(usize, Match<'a>)>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Fit {
    Complete,
    /// The use ends early, as it does while being typed. What is there may
    /// yet turn out to be another operand.
    Partial,
    Misfit,
}

impl<'a> Match<'a> {
    /// The runs of a place, through the repetitions between here and it.
    fn runs_of<'m>(&'m self, place: usize, between: &[usize], out: &mut Vec<&'m Run<'a>>) {
        match between {
            [] => out.extend(self.runs.iter().filter(|r| r.place == place)),
            [next, rest @ ..] => {
                self.repeats.iter().filter(|(n, _)| n == next).for_each(|(_, m)| m.runs_of(place, rest, out));
            }
        }
    }
}

/// A place in the matches of a use, for reading them repeat by repeat.
pub struct Use<'m, 'a> {
    shape: &'m Shape,
    root: &'m Match<'a>,
    /// The repeats entered, and which repetition each is of.
    repeats: Vec<(usize, &'m Match<'a>)>,
}

impl<'m, 'a> Use<'m, 'a> {
    pub fn new(shape: &'m Shape, root: &'m Match<'a>) -> Self {
        Self { shape, root, repeats: vec![] }
    }

    pub fn here(&self) -> &'m Match<'a> {
        self.repeats.last().map_or(self.root, |(_, m)| m)
    }

    /// Call `f` in each repeat directly within this match.
    pub fn each_repeat(&mut self, mut f: impl FnMut(&mut Self)) {
        for (n, repeat) in &self.here().repeats {
            self.repeats.push((*n, repeat));
            f(self);
            self.repeats.pop();
        }
    }

    /// What `name` matched, nearest first, as a form here sees it. Of the
    /// repetitions around both, only the repeats that the form is in count.
    pub fn seen(&self, name: &str) -> Vec<&'m Run<'a>> {
        let mut found: Vec<(usize, Vec<&Run>)> = Vec::new();
        for (i, place) in self.shape.places.iter().enumerate().filter(|(_, p)| p.name == name) {
            let shared = place.within.iter().zip(&self.repeats).take_while(|(a, (b, _))| *a == b).count();
            let level = shared.checked_sub(1).map_or(self.root, |last| self.repeats[last].1);
            let mut runs = Vec::new();
            level.runs_of(i, &place.within[shared..], &mut runs);
            found.push((shared, runs));
        }
        found.sort_by_key(|(shared, _)| std::cmp::Reverse(*shared));
        found.into_iter().flat_map(|(_, runs)| runs).collect()
    }
}

type Fault = (String, Span);

fn is_ellipsis(p: &Syntax) -> bool {
    ident(p).is_some_and(|(n, _)| n == "...")
}

impl Shape {
    /// The macro's name and shape that `items`, a `define-syntax-shape`, declares.
    pub fn declared(items: &[Syntax], span: Span) -> Result<(String, Shape), Fault> {
        let [_, name, pattern, clauses @ ..] = items else {
            return Err(("Expected (define-syntax-shape name (_ operand ...) clause ...)".into(), span));
        };
        let (name, _) = ident(name).ok_or_else(|| ("Expected the name of a macro".to_string(), name.span))?;
        let mut shape = Shape {
            operands: Operands::default(),
            places: vec![],
            repetitions: 0,
            defines: vec![],
            binds: vec![],
            ignored: HashSet::new(),
        };
        let SyntaxKind::List(items, tail) = &pattern.kind else { return Err(("Expected (_ operand ...)".into(), pattern.span)) };
        shape.operands = shape.operands(items.get(1..).unwrap_or(&[]), tail.as_deref(), &[])?;
        for clause in clauses {
            shape.clause(clause)?;
        }
        Ok((name, shape))
    }

    fn items(&mut self, patterns: &[Syntax], within: &[usize]) -> Result<Vec<Item>, Fault> {
        let mut out = Vec::new();
        let mut rest = patterns;
        while let [p, after @ ..] = rest {
            let repeated = after.first().is_some_and(is_ellipsis);
            rest = if repeated { &after[1..] } else { after };
            let optional = list(p).filter(|group| head(group).as_deref() == Some("optional"));
            out.push(match optional {
                _ if is_ellipsis(p) => return Err(("Expected a pattern before ...".into(), p.span)),
                Some(_) if repeated => return Err(("An optional group cannot repeat".into(), p.span)),
                Some(group) => Item::Optional(self.items(&group[1..], within)?),
                None if repeated => {
                    let n = self.repetitions;
                    self.repetitions += 1;
                    // `x ...` is one run, not a repeat for each form.
                    let inner = if p.sym().is_some() { within.to_vec() } else { [within, &[n]].concat() };
                    Item::Many(n, self.pattern(p, &inner)?)
                }
                None => Item::One(self.pattern(p, within)?),
            });
        }
        Ok(out)
    }

    fn operands(&mut self, items: &[Syntax], tail: Option<&Syntax>, within: &[usize]) -> Result<Operands, Fault> {
        let items = self.items(items, within)?;
        let tail = match tail.map(|t| ident(t).ok_or(t.span)) {
            None => None,
            Some(Ok((name, _))) => Some(self.place(name, within)),
            Some(Err(span)) => return Err(("Expected a name after the dot".into(), span)),
        };
        Ok(Operands { items, tail })
    }

    fn place(&mut self, name: String, within: &[usize]) -> usize {
        self.places.push(Place { name, within: within.to_vec() });
        self.places.len() - 1
    }

    fn pattern(&mut self, p: &Syntax, within: &[usize]) -> Result<Pattern, Fault> {
        match &p.kind {
            SyntaxKind::Atom(Sexp::Sym(s)) if &*symbol_name(*s) == "_" => Ok(Pattern::Ignored),
            SyntaxKind::Atom(Sexp::Sym(s)) => Ok(Pattern::Var(self.place(symbol_name(*s).to_string(), within))),
            SyntaxKind::Atom(Sexp::Keyword(k)) => Ok(Pattern::Word(Word::Keyword(symbol_name(*k).to_string()))),
            SyntaxKind::List(items, None) if head(items).as_deref() == Some("quote") => match items.get(1).and_then(Word::of) {
                Some(word @ Word::Symbol(_)) => Ok(Pattern::Word(word)),
                _ => Err(("Expected a quoted symbol".into(), p.span)),
            },
            SyntaxKind::List(items, tail) => Ok(Pattern::List(self.operands(items, tail.as_deref(), within)?)),
            _ => Err(("Expected a name, a keyword, a quoted symbol or a list".into(), p.span)),
        }
    }

    fn clause(&mut self, clause: &Syntax) -> Result<(), Fault> {
        let items = list(clause).unwrap_or(&[]);
        let var = |s: &Syntax| match ident(s) {
            Some((n, _)) if self.places.iter().any(|p| p.name == n) => Ok(n),
            _ => Err(("Expected a variable of the pattern".to_string(), s.span)),
        };
        // `x ...` may be written as in the pattern. It means the same as `x`.
        let vars = |xs: &[Syntax]| xs.iter().filter(|x| !is_ellipsis(x)).map(var).collect::<Result<Vec<_>, _>>();
        match (head(items).as_deref(), items.get(1..).unwrap_or(&[])) {
            (Some("define"), [name]) => self.defines.push((var(name)?, None)),
            (Some("define"), [name, doc]) => self.defines.push((var(name)?, Some(var(doc)?))),
            (Some("bind"), [binders, forms @ ..]) if list(binders).is_some() => {
                self.binds.push((vars(list(binders).unwrap_or(&[]))?, vars(forms)?));
            }
            (Some("ignore"), ignored) => {
                let ignored = vars(ignored)?;
                self.ignored.extend(ignored);
            }
            _ => return Err(("Expected (define name [doc]), (bind (name ...) form ...) or (ignore name ...)".into(), clause.span)),
        }
        Ok(())
    }

    /// Whether `var` is code: it neither defines, binds nor is ignored.
    pub fn is_code(&self, var: &str) -> bool {
        !self.ignored.contains(var)
            && !self.defines.iter().any(|(name, _)| name == var)
            && !self.binds.iter().any(|(binders, _)| binders.iter().any(|b| b == var))
    }

    pub fn name_of(&self, run: &Run) -> &str {
        &self.places[run.place].name
    }

    /// Match the operands of a use, `items` being the whole form.
    pub fn matched<'a>(&self, items: &'a [Syntax]) -> (Match<'a>, Fit) {
        let mut m = Match::default();
        let fit = match whole(&self.operands, items.get(1..).unwrap_or(&[]), None, &mut m) {
            Some(true) => Fit::Complete,
            Some(false) => Fit::Partial,
            None => Fit::Misfit,
        };
        (m, fit)
    }
}

/// Match all of a list, `dotted` being what follows its dot. None: it does
/// not fit. Some(false): it ends early.
fn whole<'a>(operands: &Operands, forms: &'a [Syntax], dotted: Option<&'a Syntax>, m: &mut Match<'a>) -> Option<bool> {
    let (rest, complete) = sequence(&operands.items, forms, m)?;
    match operands.tail {
        Some(place) => m.runs.push(Run { place, forms: rest.iter().chain(dotted).collect(), many: true }),
        None if !rest.is_empty() || dotted.is_some() => return None,
        None => {}
    }
    Some(complete)
}

/// How many forms `items` need at least.
fn needed(items: &[Item]) -> usize {
    items.iter().filter(|i| matches!(i, Item::One(_))).count()
}

/// The word that starts `item`, if one must.
fn first_word(item: &Item) -> Option<&Word> {
    match item {
        Item::One(Pattern::Word(w)) => Some(w),
        Item::Optional(group) => first_word(group.first()?),
        _ => None,
    }
}

fn is_word(form: &Syntax, word: &Word) -> bool {
    Word::of(form).as_ref() == Some(word)
}

/// Match `items` with the start of `input`. Return the rest of it, and
/// whether it had something for every item that needs it.
fn sequence<'a>(items: &[Item], mut input: &'a [Syntax], m: &mut Match<'a>) -> Option<(&'a [Syntax], bool)> {
    let mut complete = true;
    let mut i = 0;
    while let Some(item) = items.get(i) {
        // Neighbouring options that start with a keyword come in any order.
        let options: Vec<&[Item]> = items[i..].iter().map_while(keyword_option).collect();
        i += options.len().max(1);
        let later = &items[i..];
        // A word that comes later in the pattern is not an operand here.
        let is_later = |form: &Syntax| later.iter().filter_map(first_word).any(|w| is_word(form, w));
        match item {
            _ if !options.is_empty() => {
                let mut left = options;
                while !input.is_empty()
                    && let Some((n, (rest, whole))) = left.iter().enumerate().find_map(|(n, group)| Some((n, attempt(group, input, m)?)))
                {
                    input = rest;
                    complete &= whole;
                    left.remove(n);
                }
            }
            Item::One(p) => {
                let Some((first, rest)) = input.split_first() else { return Some((input, false)) };
                complete &= single(p, first, m)?;
                input = rest;
            }
            Item::Many(n, p) => {
                // Leave a form for each item that needs one.
                let most = input.len().saturating_sub(needed(later));
                let limit = input[..most].iter().position(is_later).unwrap_or(most);
                if let Pattern::Var(place) = p {
                    m.runs.push(Run { place: *place, forms: input[..limit].iter().collect(), many: true });
                    input = &input[limit..];
                    continue;
                }
                let mut taken = 0;
                for form in &input[..limit] {
                    let mut repeat = Match::default();
                    let Some(whole) = single(p, form, &mut repeat) else { break };
                    complete &= whole;
                    m.repeats.push((*n, repeat));
                    taken += 1;
                }
                input = &input[taken..];
            }
            Item::Optional(group) => {
                // Only a word tells such a group from a later operand. If
                // both would not fit, the later one is there.
                let absent = input.len() < needed(group) + needed(later) || input.first().is_some_and(is_later);
                if input.is_empty() || first_word(item).is_none() && absent {
                    continue;
                }
                if let Some((rest, whole)) = attempt(group, input, m) {
                    input = rest;
                    complete &= whole;
                }
            }
        }
    }
    Some((input, complete))
}

/// The operands of an option that a keyword starts.
fn keyword_option(item: &Item) -> Option<&[Item]> {
    match item {
        Item::Optional(group) if matches!(first_word(item), Some(Word::Keyword(_))) => Some(group),
        _ => None,
    }
}

/// Match a group as `sequence` does, or leave `m` as it was.
fn attempt<'a>(group: &[Item], input: &'a [Syntax], m: &mut Match<'a>) -> Option<(&'a [Syntax], bool)> {
    let mark = (m.runs.len(), m.headers.len(), m.repeats.len());
    let found = sequence(group, input, m);
    if found.is_none() {
        m.runs.truncate(mark.0);
        m.headers.truncate(mark.1);
        m.repeats.truncate(mark.2);
    }
    found
}

/// Match one form. None: it does not fit. Some(false): it ends early.
fn single<'a>(p: &Pattern, form: &'a Syntax, m: &mut Match<'a>) -> Option<bool> {
    match p {
        Pattern::Ignored => Some(true),
        Pattern::Var(place) => {
            m.runs.push(Run { place: *place, forms: vec![form], many: false });
            Some(true)
        }
        Pattern::Word(w) => is_word(form, w).then_some(true),
        Pattern::List(operands) => {
            let SyntaxKind::List(inner, dotted) = &form.kind else { return None };
            if let Some(Item::One(Pattern::Var(place))) = operands.items.first() {
                m.headers.push((*place, form.span));
            }
            whole(operands, inner, dotted.as_deref(), m)
        }
    }
}
