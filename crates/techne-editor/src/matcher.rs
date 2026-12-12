//! Matching the minibuffer's candidates (`lisp/editor/minibuffer.scm`):
//! every key filters them all, up to the lines of a large file, which Lisp
//! comparing strings one by one cannot do within the keystroke budget.
//!
//! A `Matcher` holds the texts of its entries, folded to lower case once,
//! and the entries matching each pattern typed since the input last
//! shrank: a pattern extending the last narrows its matches, and deleting
//! goes back to those of the shorter pattern. A pattern's parts (its
//! words) must each occur in an entry, without case (both folded) unless
//! the part has an upper-case letter. Copies share the texts and filter
//! on their own, one per minibuffer.

use std::{cell::OnceCell, rc::Rc};

use memchr::memmem::Finder;
use regex_automata::{
    Anchored, Input, MatchKind, Span,
    hybrid::{
        LazyStateID,
        dfa::{Cache as DfaCache, DFA as LazyDfa},
    },
    meta::{Builder as MetaBuilder, Cache, Regex},
    nfa::thompson,
    util::{prefilter::Prefilter, start, syntax},
};
use regex_syntax::hir::{
    Hir, HirKind,
    literal::{ExtractKind, Extractor, Seq, rank},
};
use techne_vm::data::Data;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum PartKind {
    Literal,
    Flex,
    LiteralOrRegexp,
    Regexp,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FilterPart {
    pub kind: PartKind,
    pub text: String,
    pub fold: bool,
}

impl FilterPart {
    pub fn literal(text: impl Into<String>, fold: bool) -> Self {
        Self { kind: PartKind::Literal, text: text.into(), fold }
    }

    pub fn from_legacy(raw: &str) -> Self {
        let fold = !raw.chars().any(char::is_uppercase);
        Self { kind: PartKind::Literal, text: raw.to_string(), fold }
    }

    pub fn normalized(&self) -> Self {
        match self.kind {
            PartKind::Literal | PartKind::Flex if self.fold => Self { kind: self.kind, text: self.text.to_lowercase(), fold: true },
            _ => self.clone(),
        }
    }
}

pub(crate) fn parse_filter_parts(items: &[Data], allow_strings: bool) -> Result<Vec<FilterPart>, String> {
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        match item {
            Data::String(s) if allow_strings => {
                if !s.is_empty() {
                    out.push(FilterPart::from_legacy(s));
                }
            }
            Data::List(elems) if elems.len() == 3 => {
                let (Data::String(kind), Data::String(text), Data::Bool(fold)) = (&elems[0], &elems[1], &elems[2]) else {
                    return Err("filter part must be (kind text fold?)".into());
                };
                let kind = match kind.as_str() {
                    "literal" => PartKind::Literal,
                    "flex" => PartKind::Flex,
                    "literal-or-regexp" => PartKind::LiteralOrRegexp,
                    "regexp" => PartKind::Regexp,
                    other => return Err(format!("unknown filter part kind: {other}")),
                };
                if !text.is_empty() {
                    out.push(FilterPart { kind, text: text.clone(), fold: *fold });
                }
            }
            _ => return Err("filter part must be (kind text fold?)".into()),
        }
    }
    Ok(out)
}

pub(crate) fn compile_regexp(pattern: &str, fold: bool) -> Option<Regex> {
    if fold { Regex::new(&format!("(?i){pattern}")).ok() } else { Regex::new(pattern).ok() }
}

pub(crate) fn regexp_is_match(re: &Regex, haystack: &[u8]) -> bool {
    re.is_match(haystack)
}

#[inline]
fn regexp_is_match_with(re: &Regex, cache: &mut Cache, haystack: &[u8]) -> bool {
    re.search_half_with(cache, &Input::new(haystack).earliest(true)).is_some()
}

/// True when a valid regexp can fail to match its own literal text (i.e. uses
/// syntax beyond `.`, which matches every non-newline character including `.`).
fn needs_literal_fallback(pattern: &str) -> bool {
    pattern.bytes().any(|b| matches!(b, b'*' | b'+' | b'?' | b'(' | b')' | b'[' | b']' | b'{' | b'}' | b'^' | b'$' | b'\\' | b'|'))
}

pub(crate) fn flex_match(haystack: &str, needle: &str) -> bool {
    let mut chars = needle.chars();
    let Some(mut want) = chars.next() else { return true };
    for c in haystack.chars() {
        if c == want {
            match chars.next() {
                Some(next) => want = next,
                None => return true,
            }
        }
    }
    false
}

/// Whether `next` is guaranteed to match a subset of what `prev` matched.
/// Regexp parts only refine when unchanged, since editing a regexp (e.g.
/// adding `|alt` or `?`) can broaden its matches. Switching from folded to
/// case-sensitive is only provably monotonic for ASCII (Unicode context-
/// sensitive folding like Greek final sigma `ΟΣ` vs `ΟΣΑ` is not).
fn refines(prev: &[FilterPart], next: &[FilterPart]) -> bool {
    prev.iter().all(|p| {
        next.iter().any(|q| match (p.kind, q.kind) {
            (PartKind::Literal, PartKind::Literal) => {
                (p.fold == q.fold && q.text.contains(&p.text))
                    || (p.fold && !q.fold && p.text.is_ascii() && q.text.is_ascii() && q.text.to_ascii_lowercase().contains(&p.text))
            }
            (PartKind::Flex, PartKind::Flex) => {
                (p.fold == q.fold && q.text.starts_with(&p.text))
                    || (p.fold && !q.fold && p.text.is_ascii() && q.text.is_ascii() && q.text.to_ascii_lowercase().starts_with(&p.text))
            }
            (PartKind::LiteralOrRegexp, PartKind::LiteralOrRegexp) | (PartKind::Regexp, PartKind::Regexp) => p == q,
            _ => false,
        })
    })
}

/// A part of a pattern to find. On x86_64 with AVX2, memchr's search for
/// a pair of the needle's bytes is called directly: memmem's dispatch to it
/// costs some 30 instructions a call, many when a part is searched for from
/// each of 50,000 entries. Elsewhere, and on short haystacks, memmem.
struct Needle {
    memmem: Finder<'static>,
    #[cfg(target_arch = "x86_64")]
    avx2: Option<memchr::arch::x86_64::avx2::packedpair::Finder>,
}

impl Needle {
    fn new(needle: &[u8]) -> Needle {
        Needle {
            memmem: Finder::new(needle).into_owned(),
            #[cfg(target_arch = "x86_64")]
            avx2: memchr::arch::x86_64::avx2::packedpair::Finder::new(needle),
        }
    }

    fn needle(&self) -> &[u8] {
        self.memmem.needle()
    }

    fn find(&self, haystack: &[u8]) -> Option<usize> {
        #[cfg(target_arch = "x86_64")]
        if let Some(avx2) = &self.avx2
            && haystack.len() >= avx2.min_haystack_len()
        {
            return avx2.find(haystack, self.needle());
        }
        self.memmem.find(haystack)
    }
}

/// A folded text, with spans of its own unless it has the original's.
type Folded = (String, Option<Vec<(u32, u32)>>);

/// What copies of a matcher share.
struct Entries {
    /// The entries' texts, at `spans` of `text`.
    text: String,
    spans: Vec<(u32, u32)>,
    /// The same, folded to lower case: at the same spans when the text is
    /// ASCII (folding keeps its length), else each entry beyond ASCII
    /// folded on its own, as Lisp's `string-downcase` folds it, after the
    /// others.
    folded: OnceCell<Folded>,
    /// For documents' lines: each entry's start and line number in its
    /// document, and which document it is.
    lines: Vec<(usize, usize, usize)>,
}

pub struct Matcher {
    entries: Rc<Entries>,
    /// Part lists, each refining the one before, with their matches; the
    /// first is the empty list, which every entry matches.
    stack: Vec<(Vec<FilterPart>, Vec<u32>)>,
}

impl Matcher {
    pub fn new(texts: Vec<String>) -> Matcher {
        let text = texts.concat();
        let spans = texts
            .iter()
            .scan(0, |at, t| {
                *at += t.len();
                Some(((*at - t.len()) as u32, *at as u32))
            })
            .collect();
        Matcher::of(Entries { text, spans, folded: OnceCell::new(), lines: Vec::new() })
    }

    /// The non-empty lines of `rope`, each with its start and number,
    /// without its line break.
    pub fn of_lines(rope: &techne_text::ropey::Rope) -> Matcher {
        Matcher::of_lines_of([rope])
    }

    /// The non-empty lines of each of `ropes`, in order, each with its start
    /// and number in its rope, and which rope it is.
    pub fn of_lines_of<'a>(ropes: impl IntoIterator<Item = &'a techne_text::ropey::Rope>) -> Matcher {
        // Sized up front: grown as it fills, a large buffer's text and
        // spans would be copied over and over. Empty lines are no entries:
        // the excess goes once they are known to be many.
        let ropes: Vec<_> = ropes.into_iter().collect();
        let n = ropes.iter().map(|r| r.len_lines()).sum();
        let mut text = String::with_capacity(ropes.iter().map(|r| r.len_bytes()).sum());
        let (mut spans, mut lines) = (Vec::with_capacity(n), Vec::with_capacity(n));
        for (doc, rope) in ropes.into_iter().enumerate() {
            // Documents' ropes break lines only at line feeds (techne-text
            // builds ropey without its Unicode and CR line breaks).
            let base = text.len();
            text.extend(rope.chunks());
            let mut start = base;
            for (i, end) in memchr::memchr_iter(b'\n', &text.as_bytes()[base..]).map(|e| base + e).chain([text.len()]).enumerate() {
                // CR is a single byte. Avoid validating two UTF-8 boundaries per line.
                let to = if end > start && text.as_bytes()[end - 1] == b'\r' { end - 1 } else { end };
                if to > start {
                    spans.push((start as u32, to as u32));
                    lines.push((start - base, i + 1, doc));
                }
                start = end + 1;
            }
        }
        if spans.len() < spans.capacity() / 2 {
            spans.shrink_to_fit();
            lines.shrink_to_fit();
        }
        Matcher::of(Entries { text, spans, folded: OnceCell::new(), lines })
    }

    fn of(entries: Entries) -> Matcher {
        // The text is folded now, with the entries, rather than on the
        // first key filtering, which has the keystroke budget to itself:
        // 5.6 M of the 41 M that completing the input took over the lines
        // of a 100k-line file with one character beyond ASCII.
        let _ = entries.folded();
        Matcher::sharing(Rc::new(entries))
    }

    fn sharing(entries: Rc<Entries>) -> Matcher {
        let all = (0..entries.spans.len() as u32).collect();
        Matcher { entries, stack: vec![(Vec::new(), all)] }
    }

    /// A matcher of the same entries, filtering on its own.
    pub fn copy(&self) -> Matcher {
        Matcher::sharing(self.entries.clone())
    }

    pub fn len(&self) -> usize {
        self.entries.spans.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.spans.is_empty()
    }

    pub fn text(&self, entry: usize) -> Option<&str> {
        self.entries.spans.get(entry).map(|&(from, to)| &self.entries.text[from as usize..to as usize])
    }

    /// The first entry whose text is `text`.
    pub fn find(&self, text: &str) -> Option<usize> {
        self.entries.spans.iter().position(|&(from, to)| &self.entries.text[from as usize..to as usize] == text)
    }

    /// A line entry's start and line number in its document, and which
    /// document it is.
    pub fn line(&self, entry: usize) -> Option<(usize, usize, usize)> {
        self.entries.lines.get(entry).copied()
    }

    /// Match `pattern` (legacy space-separated smart-case literals); return
    /// how many entries match.
    pub fn filter(&mut self, pattern: &str) -> usize {
        let parts: Vec<FilterPart> = pattern.split(' ').filter(|p| !p.is_empty()).map(FilterPart::from_legacy).collect();
        self.filter_parts(&parts)
    }

    /// Match parsed Orderless `parts`; return how many entries match.
    pub fn filter_parts(&mut self, parts: &[FilterPart]) -> usize {
        let mut normalized: Vec<FilterPart> = parts.iter().filter(|p| !p.text.is_empty()).map(FilterPart::normalized).collect();
        // Run literal parts first (longest first, as likely the rarest), then
        // flex and regexp parts on the already-narrowed entries; deduplicate.
        normalized
            .sort_by(|a, b| a.kind.cmp(&b.kind).then(b.text.len().cmp(&a.text.len())).then(a.fold.cmp(&b.fold)).then(a.text.cmp(&b.text)));
        normalized.dedup();

        while !refines(&self.stack.last().expect("the empty pattern").0, &normalized) {
            self.stack.pop();
        }
        let (last, within) = self.stack.last().expect("the empty pattern");
        if *last != normalized {
            let e = &self.entries;
            let mut found: Option<Vec<u32>> = None;
            for part in &normalized {
                if found.as_ref().is_some_and(Vec::is_empty) {
                    break;
                }
                let entries = found.as_deref().unwrap_or(within);
                match part.kind {
                    PartKind::Literal => {
                        let f = &Needle::new(part.text.as_bytes());
                        let (text, spans) = if part.fold { e.folded() } else { (e.text.as_str(), e.spans.as_slice()) };
                        found = match entries.len() * 16 >= spans.len() {
                            // Entries folding lengthened are after the text.
                            true => Some(entries_with(text, spans, f, entries, e.text.len())),
                            false => Some(
                                entries
                                    .iter()
                                    .copied()
                                    .filter(|&i| {
                                        let (from, to) = spans[i as usize];
                                        f.find(&text.as_bytes()[from as usize..to as usize]).is_some()
                                    })
                                    .collect(),
                            ),
                        };
                    }
                    PartKind::Flex => {
                        let (text, spans) = if part.fold { e.folded() } else { (e.text.as_str(), e.spans.as_slice()) };
                        found = Some(
                            entries
                                .iter()
                                .copied()
                                .filter(|&i| {
                                    let (from, to) = spans[i as usize];
                                    flex_match(&text[from as usize..to as usize], &part.text)
                                })
                                .collect(),
                        );
                    }
                    PartKind::LiteralOrRegexp | PartKind::Regexp => {
                        let literal_matches = || {
                            let literal = if part.fold { part.text.to_lowercase() } else { part.text.clone() };
                            let f = Needle::new(literal.as_bytes());
                            let (ltext, lspans) = if part.fold { e.folded() } else { (e.text.as_str(), e.spans.as_slice()) };
                            literal_entries(ltext, lspans, &f, entries, e.text.len())
                        };
                        found = Some(match entries_matching(&part.text, part.fold, &e.text, &e.spans, entries) {
                            // Its own text, which it may not match (`a+b`),
                            // matches too.
                            Some(matched) if part.kind == PartKind::LiteralOrRegexp && needs_literal_fallback(&part.text) => {
                                union(&literal_matches(), &matched)
                            }
                            Some(matched) => matched,
                            // No regexp: its text.
                            None => literal_matches(),
                        });
                    }
                }
            }
            let found = found.unwrap_or_else(|| within.clone());
            self.stack.push((normalized, found));
        }
        self.matches().len()
    }

    /// The entries matching the last pattern, in order.
    pub fn matches(&self) -> &[u32] {
        &self.stack.last().expect("the empty pattern").1
    }
}

/// Those of `entries`, in order, at `spans` of `text`, in order, that
/// `pattern`, a regexp folding case with `fold`, matches in, each entry
/// searched on its own; `None` if `pattern` is no regexp.
///
/// An entry is searched from its start as from a text's: a lazy DFA is then
/// in one start state there, whatever the entry, and is stepped over the
/// entry's bytes, without a search's setup for each, to its first match
/// or to where none can follow. Most entries a pattern matches end that
/// early. Where the DFA cannot say (`\b` beyond ASCII, where it stops), the
/// regexp's own search does. Among many entries, a prefilter for literals
/// each match has (`required_prefilter`) leaves only the entries one
/// occurs in, in one pass over the text (`entries_with_any`); when matches
/// start with them, and it has no assertions, the DFA starts at the
/// entry's first, where the first match can start, in the same state.
fn entries_matching(pattern: &str, fold: bool, text: &str, spans: &[(u32, u32)], entries: &[u32]) -> Option<Vec<u32>> {
    entries_matching_with_capacity(pattern, fold, text, spans, entries, None)
}

fn entries_matching_with_capacity(
    pattern: &str,
    fold: bool,
    text: &str,
    spans: &[(u32, u32)],
    entries: &[u32],
    cache_capacity: Option<usize>,
) -> Option<Vec<u32>> {
    let hir = (if fold { syntax::parse(&format!("(?i){pattern}")) } else { syntax::parse(pattern) }).ok()?;
    let text = text.as_bytes();
    let mut dfa_config = LazyDfa::config().unicode_word_boundary(true);
    if let Some(cap) = cache_capacity {
        dfa_config = dfa_config.cache_capacity(cap);
    }
    let dfa = thompson::Compiler::new()
        .configure(
            thompson::Config::new()
                .which_captures(thompson::WhichCaptures::None)
                .nfa_size_limit(regex_automata::meta::Config::new().get_nfa_size_limit()),
        )
        .build_from_hir(&hir)
        .ok()
        .and_then(|nfa| LazyDfa::builder().configure(dfa_config).build_from_nfa(nfa).ok());
    let mut dfa_cache = dfa.as_ref().map(LazyDfa::create_cache);
    let start_cfg = start::Config::new().anchored(Anchored::No);
    let mut start = dfa.as_ref().zip(dfa_cache.as_mut()).and_then(|(dfa, cache)| dfa.start_state(cache, &start_cfg).ok());
    // The regexp's own search, made once an entry needs it.
    let mut slow: Option<Option<(Regex, Cache)>> = None;
    if start.is_none() {
        let re = MetaBuilder::new().build_from_hir(&hir).ok()?;
        let cache = re.create_cache();
        slow = Some(Some((re, cache)));
    }
    let mut slow_match = |entry: u32| {
        let hay = &text[spans[entry as usize].0 as usize..spans[entry as usize].1 as usize];
        slow.get_or_insert_with(|| {
            MetaBuilder::new().build_from_hir(&hir).ok().map(|re| {
                let cache = re.create_cache();
                (re, cache)
            })
        })
        .as_mut()
        .is_some_and(|(re, cache)| regexp_is_match_with(re, cache, hay))
    };
    let narrowed: Option<(Vec<(u32, usize)>, bool)> = match required_prefilter(&hir) {
        Some((prefilters, prefix)) if entries.len() * 16 >= spans.len() => {
            let skip = prefix && hir.properties().look_set().is_empty();
            Some((entries_with_any(&prefilters, text, spans, entries), skip))
        }
        _ => None,
    };
    let mut found = Vec::with_capacity(narrowed.as_ref().map_or(entries.len(), |(v, _)| v.len()));
    let mut clears = dfa_cache.as_ref().map_or(0, DfaCache::clear_count);
    let mut check_entry = |entry: u32, at: usize| {
        let matched = match (&dfa, dfa_cache.as_mut(), start) {
            (Some(dfa), Some(cache), Some(sid)) => {
                let to = spans[entry as usize].1 as usize;
                let res = dfa_match(dfa, cache, sid, &text[at..to]);
                // A cache clear invalidates every LazyStateID, including `start`.
                let now = cache.clear_count();
                if now != clears {
                    start = dfa.start_state(cache, &start_cfg).ok();
                    clears = cache.clear_count();
                }
                res.unwrap_or_else(|| slow_match(entry))
            }
            _ => slow_match(entry),
        };
        if matched {
            found.push(entry);
        }
    };
    match narrowed {
        Some((narrowed, skip)) => {
            for (entry, at) in narrowed {
                let from = if skip { at } else { spans[entry as usize].0 as usize };
                check_entry(entry, from);
            }
        }
        None => {
            for &entry in entries {
                check_entry(entry, spans[entry as usize].0 as usize);
            }
        }
    }
    Some(found)
}

/// A prefilter for literals one of which every match of `hir` has, if
/// there are such literals, none empty: the rarest (`literals_rank`) of
/// those its matches start with (and `true`), those they end with, and,
/// when it is a sequence, those the rest of it after some of its items
/// starts with (`]` in `a.].`, rarer than `a`). An entry a match is in holds
/// an occurrence of one starting in it, which one of the prefilters finds.
fn required_prefilter(hir: &Hir) -> Option<(Vec<Prefilter>, bool)> {
    let literals = |kind: ExtractKind, hir: &Hir| {
        let prefix = matches!(kind, ExtractKind::Prefix);
        let mut extractor = Extractor::new();
        // Few enough for a vector search (Teddy), shortened if need be: a
        // long literal folded for case is two of each letter, and past 64
        // a search steps the text a byte at a time, slower than the DFA.
        extractor.kind(kind).limit_total(64);
        let mut seq = extractor.extract(hir);
        // Shortening literals, or dropping one another is a prefix of,
        // leaves an occurrence of one wherever there was one.
        if prefix {
            seq.optimize_for_prefix_by_preference();
        } else {
            seq.optimize_for_suffix_by_preference();
        }
        seq
    };
    let mut seqs = vec![(literals(ExtractKind::Prefix, hir), true), (literals(ExtractKind::Suffix, hir), false)];
    if let HirKind::Concat(items) = hir.kind() {
        // The rests of a long pattern typed in are not all tried.
        seqs.extend((1..items.len().min(16)).map(|i| (literals(ExtractKind::Prefix, &Hir::concat(items[i..].to_vec())), false)));
    }
    // The first of the rarest: those matches start with, if as rare.
    let (_, seq, prefix) =
        seqs.into_iter().filter_map(|(seq, prefix)| Some((literals_rank(&seq)?, seq, prefix))).min_by_key(|(rank, ..)| *rank)?;
    let prefilter = Prefilter::new(MatchKind::All, seq.literals()?)?;
    if prefilter.is_fast() {
        return Some((vec![prefilter], prefix));
    }
    // A vector search finds literals of a character each too often to be
    // fast (`é`, `É`, `a`, `A`, `.` of `[éa.].` folded, `v` of `a0|v`):
    // their first bytes, where each occurrence starts, searches for up to
    // three bytes each find faster; the longer ones (`a0`) are searched for
    // on their own, not by their first bytes, far commoner than they are.
    let one_char = |l: &[u8]| std::str::from_utf8(l).is_ok_and(|s| s.chars().count() == 1);
    let (chars, longer): (Vec<&[u8]>, Vec<&[u8]>) = seq.literals()?.iter().map(|l| l.as_bytes()).partition(|l| one_char(l));
    let mut bytes: Vec<[u8; 1]> = chars.iter().map(|l| [l[0]]).collect();
    bytes.sort_unstable();
    bytes.dedup();
    if bytes.is_empty() || bytes.len() > 9 {
        return Some((vec![prefilter], prefix));
    }
    let mut prefilters = bytes.chunks(3).map(|three| Prefilter::new(MatchKind::All, three)).collect::<Option<Vec<_>>>()?;
    if !longer.is_empty() {
        prefilters.push(Prefilter::new(MatchKind::All, &longer)?);
    }
    Some((prefilters, prefix))
}

/// How common in text an occurrence of one of the literals of `seq` is
/// guessed to be (`rank`, by the rarest byte of each), if they are finite
/// and none is empty: that of the commonest.
fn literals_rank(seq: &Seq) -> Option<u8> {
    let literals = seq.literals()?;
    literals.iter().map(|l| l.as_bytes().iter().map(|&b| rank(b)).min()).collect::<Option<Vec<u8>>>()?.into_iter().max()
}

/// Whether the lazy `dfa`, from `start`, its start state at the start of a
/// text, finds a match in `hay`; `None` where it cannot say: at a byte it
/// stops at, or if its cache gives up. A state not yet computed, or one
/// that ends the search, is tagged: others step with a lookup a byte.
#[inline]
fn dfa_match(dfa: &LazyDfa, cache: &mut DfaCache, start: LazyStateID, hay: &[u8]) -> Option<bool> {
    let mut sid = start;
    if sid.is_tagged() {
        return if sid.is_dead() { Some(false) } else { None };
    }
    for (at, &b) in hay.iter().enumerate() {
        let prev = sid;
        sid = dfa.next_state_untagged(cache, prev, b);
        if sid.is_tagged() {
            if sid.is_unknown() {
                sid = dfa.next_state(cache, prev, hay[at]).ok()?;
                if !sid.is_tagged() {
                    continue;
                }
            }
            if sid.is_match() {
                return Some(true);
            }
            if sid.is_dead() {
                return Some(false);
            }
            // A quit byte, or what else would need the checked path.
            return None;
        }
    }
    Some(dfa.next_eoi_state(cache, sid).ok()?.is_match())
}

/// Those of `entries`, in order, at `spans` of `text`, in order, that an
/// occurrence one of `prefilters` finds starts in, each with where its
/// first does: each searches the text from an entry only when the
/// occurrence it found last starts before it, and not past the last entry.
fn entries_with_any(prefilters: &[Prefilter], text: &[u8], spans: &[(u32, u32)], entries: &[u32]) -> Vec<(u32, usize)> {
    let Some(&last) = entries.last() else { return Vec::new() };
    let end = spans[last as usize].1 as usize;
    // The first occurrence at or after `from` of one, as searched from
    // the entry it searched from last.
    let first = |prefilter: &Prefilter, next: &mut Option<usize>, from: usize| match *next {
        Some(i) if i >= from => i,
        _ => *next.insert(prefilter.find(text, Span::from(from..end)).map_or(NONE, |s| s.start)),
    };
    match prefilters {
        // The usual case, without a loop over the prefilters for each entry.
        [one] => {
            let mut next = None;
            entries_where(spans, entries, |from| first(one, &mut next, from))
        }
        _ => {
            let mut next = vec![None; prefilters.len()];
            entries_where(spans, entries, |from| {
                prefilters.iter().zip(next.iter_mut()).map(|(p, next)| first(p, next, from)).min().unwrap_or(NONE)
            })
        }
    }
}

/// No occurrence left.
const NONE: usize = usize::MAX;

/// Those of `entries`, in order, at `spans`, in order, in which the first
/// occurrence at or after their start, `first` says, starts, with where it
/// does; none after `first` says `NONE`.
#[inline]
fn entries_where(spans: &[(u32, u32)], entries: &[u32], mut first: impl FnMut(usize) -> usize) -> Vec<(u32, usize)> {
    let mut found = Vec::with_capacity(entries.len());
    for &entry in entries {
        let (from, to) = (spans[entry as usize].0 as usize, spans[entry as usize].1 as usize);
        let at = first(from);
        if at == NONE {
            break;
        }
        if at < to {
            found.push((entry, at));
        }
    }
    found
}

/// The entries in `a` or in `b`, each in order, which is ascending:
/// merged, not looked for among all the entries.
fn union(a: &[u32], b: &[u32]) -> Vec<u32> {
    debug_assert!(a.is_sorted() && b.is_sorted());
    let mut out = Vec::with_capacity(a.len() + b.len());
    let (mut i, mut j) = (0, 0);
    while i < a.len() && j < b.len() {
        match a[i].cmp(&b[j]) {
            std::cmp::Ordering::Less => {
                out.push(a[i]);
                i += 1;
            }
            std::cmp::Ordering::Greater => {
                out.push(b[j]);
                j += 1;
            }
            std::cmp::Ordering::Equal => {
                out.push(a[i]);
                i += 1;
                j += 1;
            }
        }
    }
    out.extend_from_slice(&a[i..]);
    out.extend_from_slice(&b[j..]);
    out
}

/// Those of `entries`, in order, at `spans` of `text`, that `finder`'s
/// needle occurs in: through the text at once among many entries
/// (`entries_with`, `split` as there), else in each.
fn literal_entries(text: &str, spans: &[(u32, u32)], finder: &Needle, entries: &[u32], split: usize) -> Vec<u32> {
    if entries.len() * 16 >= spans.len() {
        return entries_with(text, spans, finder, entries, split);
    }
    entries
        .iter()
        .copied()
        .filter(|&i| {
            let (from, to) = spans[i as usize];
            finder.find(&text.as_bytes()[from as usize..to as usize]).is_some()
        })
        .collect()
}

/// Those of `entries`, in order, at `spans` of `text`, that `finder`'s
/// needle occurs in. The spans before `split` are in order, and so are
/// those after it (a folded text's entries that folding lengthened). In
/// each part the text is searched, up to the part's end, from an entry
/// only when the occurrence found last is before it: no byte is searched
/// twice, and none once no part has an occurrence left.
fn entries_with(text: &str, spans: &[(u32, u32)], finder: &Needle, entries: &[u32], split: usize) -> Vec<u32> {
    if split >= text.len() {
        return entries_in_place(text.as_bytes(), spans, finder, entries);
    }
    const NONE: usize = usize::MAX;
    let (text, n) = (text.as_bytes(), finder.needle().len());
    let ends = [split.min(text.len()), text.len()];
    // In each part, the first occurrence at or after the entry searched
    // from last, NONE for none.
    let mut next: [Option<usize>; 2] = [None, if split < text.len() { None } else { Some(NONE) }];
    // Taken when many entries are left, and most usually match: growing
    // by doubling would copy the list over and over (an allocator cannot
    // always grow it in place). The excess goes once the count is known.
    let mut found = Vec::with_capacity(entries.len());
    for &entry in entries {
        let (from, to) = (spans[entry as usize].0 as usize, spans[entry as usize].1 as usize);
        let part = usize::from(from >= split);
        // The first occurrence at or after `from`.
        if next[part].is_none_or(|i| i < from) {
            next[part] = Some(finder.find(&text[from..ends[part]]).map_or(NONE, |i| from + i));
        }
        match next[part] {
            Some(i) if i != NONE && i + n <= to => found.push(entry),
            _ if next == [Some(NONE); 2] => break,
            _ => {}
        }
    }
    found.shrink_to_fit();
    found
}

/// `entries_with` where every span is in order, as in a text folded in
/// place: one cursor, the loop run for each of 100k lines with a few
/// instructions to spare (the two parts' bookkeeping took 20 more an
/// entry, 4 M of the keys workload search-yank-line).
fn entries_in_place(text: &[u8], spans: &[(u32, u32)], finder: &Needle, entries: &[u32]) -> Vec<u32> {
    let n = finder.needle().len();
    let mut next: Option<usize> = None;
    let mut found = Vec::with_capacity(entries.len());
    for &entry in entries {
        let (from, to) = (spans[entry as usize].0 as usize, spans[entry as usize].1 as usize);
        // The first occurrence at or after `from`.
        if next.is_none_or(|i| i < from) {
            next = finder.find(&text[from..]).map(|i| from + i);
        }
        match next {
            None => break,
            Some(i) if i + n <= to => found.push(entry),
            Some(_) => {}
        }
    }
    found.shrink_to_fit();
    found
}

impl Entries {
    fn folded(&self) -> (&str, &[(u32, u32)]) {
        let (folded, spans) = self.folded.get_or_init(|| {
            if self.text.is_ascii() {
                return (self.text.to_ascii_lowercase(), None);
            }
            // Most entries are ASCII even where one is not: they keep their
            // spans in the text folded as ASCII, and the others, which
            // folding may lengthen, are folded after it, in order. They are
            // found from the bytes beyond ASCII, skipped a block at a time,
            // not by asking each entry: some 75 instructions an entry, 7.5 M
            // for a 100k-line file with one character beyond ASCII.
            let mut folded = self.text.to_ascii_lowercase();
            let mut spans = self.spans.clone();
            let bytes = self.text.as_bytes();
            let mut at = 0;
            while let Some(p) = beyond_ascii(bytes, at) {
                // The entry holding it, if a line break is not where it is.
                let k = self.spans.partition_point(|&(_, to)| to as usize <= p);
                let Some(&(from, to)) = self.spans.get(k).filter(|&&(from, _)| from as usize <= p) else {
                    at = p + 1;
                    continue;
                };
                let start = folded.len();
                folded.push_str(&techne_text::motion::lowered(&self.text[from as usize..to as usize]).0);
                spans[k] = (start as u32, folded.len() as u32);
                at = to as usize;
            }
            (folded, Some(spans))
        });
        (folded, spans.as_deref().unwrap_or(&self.spans))
    }
}

/// The first byte of `bytes` from `at` that is not ASCII.
fn beyond_ascii(bytes: &[u8], at: usize) -> Option<usize> {
    let rest = bytes.get(at..)?;
    let skipped = rest.chunks(64).take_while(|c| c.is_ascii()).count() * 64;
    rest[skipped.min(rest.len())..].iter().position(|b| !b.is_ascii()).map(|i| at + skipped + i)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn matching(m: &mut Matcher, pattern: &str) -> Vec<u32> {
        m.filter(pattern);
        m.matches().to_vec()
    }

    #[test]
    fn parts_match_in_any_order_without_case_unless_upper_case() {
        let mut m = Matcher::new(["Alpha beta", "beta gamma", "alphabet"].map(String::from).to_vec());
        assert_eq!(matching(&mut m, "alpha"), [0, 2]);
        assert_eq!(matching(&mut m, "alpha bet"), [0, 2]);
        assert_eq!(matching(&mut m, "bet Alpha"), [0]);
        // Deleting goes back; a new pattern starts from all.
        assert_eq!(matching(&mut m, "al"), [0, 2]);
        assert_eq!(matching(&mut m, "gamma"), [1]);
        assert_eq!(matching(&mut m, ""), [0, 1, 2]);
        // A copy filters on its own.
        let mut copy = m.copy();
        assert_eq!((matching(&mut copy, "gamma"), m.matches()), (vec![1], &[0, 1, 2][..]));
    }

    /// Folding that changes an entry's length, empty entries at the end,
    /// and a needle across two entries, which matches neither.
    #[test]
    fn entries_fold_apart_and_end_empty() {
        let texts = ["ab", "İx", "cd", "x", "İX", "", ""].map(String::from).to_vec();
        let m = Matcher::new(texts.clone());
        assert_eq!(matching(&mut m.copy(), "bc"), Vec::<u32>::new(), "across entries");
        assert_eq!(matching(&mut m.copy(), "dx"), Vec::<u32>::new(), "across entries, one folded");
        assert_eq!(matching(&mut m.copy(), "x"), [1, 3, 4]);
        assert_eq!(matching(&mut m.copy(), "i\u{307}x"), [1, 4], "İ folds to two characters");
        assert_eq!(matching(&mut m.copy(), "X"), [4]);
        // Many entries, so that the text is searched at once, the folded
        // ones among them, ending empty.
        let many: Vec<String> = (0..64).flat_map(|_| texts.iter().cloned()).collect();
        let x: Vec<u32> = (0..many.len() as u32).filter(|&i| many[i as usize].to_lowercase().contains('x')).collect();
        assert_eq!(matching(&mut Matcher::new(many.clone()), "x"), x);
        assert_eq!(matching(&mut Matcher::new(many), "zz"), Vec::<u32>::new());
    }

    #[test]
    fn lines_skip_empty_ones() {
        let mut m = Matcher::of_lines(&techne_text::ropey::Rope::from_str("one\n\ntwo\r\nthree"));
        assert_eq!((m.len(), m.text(1), m.line(1)), (3, Some("two"), Some((5, 3, 0))));
        // Several documents' lines, each where it is in its own.
        let ropes = ["a\nb", "\nc"].map(techne_text::ropey::Rope::from_str);
        let several = Matcher::of_lines_of(&ropes);
        assert_eq!((several.len(), several.text(2), several.line(2)), (3, Some("c"), Some((1, 2, 1))));
        assert_eq!(matching(&mut m, "t"), [1, 2]);
        // Folded to lower case beyond ASCII too, as words fold (a final
        // sigma), parts as well (a title-case letter, not upper case).
        let mut m = Matcher::new(vec!["ÉÉN".into(), "ΟΣ".into(), "ǅA".into()]);
        assert_eq!(matching(&mut m, "één"), [0]);
        assert_eq!(matching(&mut m, "ος"), [1]);
        assert_eq!(matching(&mut m, "ǅ"), [2]);
        assert_eq!(matching(&mut m, "ǅA"), [2]);
    }

    /// Typed a key at a time, patterns of common words, repeated and in
    /// either case, match as each entry searched on its own would: through
    /// the text at once among many entries, each among few, and each where
    /// non-ASCII entries fold out of place, among the others, and whole
    /// patterns at once (as completing the input gives them).
    #[test]
    fn several_common_parts_match_as_each_entry_would() {
        let words = ["alpha", "Beta", "gamma", "let", "fn", "mut", "é"];
        let mut seed = 1u64;
        let mut below = |n: u64| {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (seed >> 33) % n
        };
        let mut entries: Vec<String> =
            (0..2000).map(|_| (0..below(8)).map(|_| words[below(6) as usize]).collect::<Vec<_>>().join(" ")).collect();
        let patterns = ["gamma let alpha gamma", "beta Beta mut fn", "let fn mut alpha beta gamma", "Beta é"];
        for ascii in [true, false] {
            if !ascii {
                for i in (3..entries.len()).step_by(97) {
                    entries[i].push_str(if i % 2 == 0 { " é" } else { " Gamma É" });
                }
            }
            let expected = |typed: &str| -> Vec<u32> {
                (0..entries.len() as u32)
                    .filter(|&i| {
                        typed.split(' ').filter(|p| !p.is_empty()).all(|p| match p.chars().any(char::is_uppercase) {
                            true => entries[i as usize].contains(p),
                            false => entries[i as usize].to_lowercase().contains(p),
                        })
                    })
                    .collect()
            };
            let mut m = Matcher::new(entries.clone());
            for pattern in patterns {
                for typed in pattern.char_indices().map(|(i, c)| &pattern[..i + c.len_utf8()]) {
                    assert_eq!(matching(&mut m, typed), expected(typed), "{typed:?}");
                }
                assert_eq!(matching(&mut m.copy(), pattern), expected(pattern), "{pattern:?} at once");
            }
            for pattern in ["gamma é", "é", "gamma", "é gamma alpha"] {
                assert_eq!(matching(&mut Matcher::new(entries.clone()), pattern), expected(pattern), "{pattern:?} first");
            }
        }
    }

    #[test]
    fn a_literal_between_dots_matches_as_its_regexp_would() {
        let entries = ["a", "ab", "xab", "Ab", "b a", "ça", "çab", "a\nb", "abc"].map(String::from).to_vec();
        for (pattern, fold) in [("a.", true), (".a", true), ("..b", true), ("a..", true), ("A.", false), (".b.", true), ("ab.", true)] {
            let mut m = Matcher::new(entries.clone());
            m.filter_parts(&[FilterPart { kind: PartKind::LiteralOrRegexp, text: pattern.into(), fold }]);
            let re = compile_regexp(pattern, fold).unwrap();
            let mut cache = re.create_cache();
            let expected: Vec<u32> =
                (0..entries.len() as u32).filter(|&i| regexp_is_match_with(&re, &mut cache, entries[i as usize].as_bytes())).collect();
            assert_eq!(m.matches(), expected.as_slice(), "{pattern:?}");
        }
    }

    /// Regexps match as each entry searched on its own would, among many
    /// entries (one prefilter pass) and few: entries joined without a
    /// separator, and lines; matches across entries, which count for none
    /// (`abcd|bc`); assertions, and `\b` beyond ASCII, which the DFA leaves
    /// to the regexp's own search; a part's own text, for `LiteralOrRegexp`.
    #[test]
    fn regexps_match_as_each_entry_would() {
        let words = ["alpha", "Beta", "gamma", "a\u{7}a", "a\\a", "xy", "XY", "é", "Été", "let", "a+b", "[x]"];
        let mut seed = 7u64;
        let mut below = |n: u64| {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (seed >> 33) % n
        };
        let entries: Vec<String> =
            (0..3000).map(|_| (0..below(5)).map(|_| words[below(words.len() as u64) as usize]).collect::<Vec<_>>().join(" ")).collect();
        let patterns = [
            "a\\a",
            "|",
            "()",
            "a*",
            "xy\\w",
            "xy",
            "^let",
            "let$",
            "\\bxy\\b",
            "be+ta",
            "[gm]a",
            "é|É",
            "^",
            "$",
            "a.a",
            "pha be",
            "y a",
            "a.*z",
            "a.*a",
            "l.*t",
            "[^a]+t",
            "\\w+ \\w+",
            "\\s",
            "aa",
            "ta",
            "letalpha",
            "(?s).{12}",
            "a]",
            "a.]",
            "a.].",
            ".",
            "..",
            "aBeta|ph",
            "aalpha|lph",
            "\\bé",
            "\\bÉté\\b",
            "\\Bta",
            "a+b",
            "[x]",
            "(?m)^a$",
            "\\d",
            "zzz",
            "[éa.].",
            "[éa.x]",
            "a0|v",
            "xy|[éa.]",
            "[éa]",
        ];
        let lines = entries.iter().filter(|e| !e.is_empty()).cloned().collect::<Vec<_>>();
        for texts in [entries.clone(), lines] {
            let joined = Matcher::of_lines(&techne_text::ropey::Rope::from_str(&texts.join("\n")));
            for (pattern, fold) in patterns.iter().flat_map(|&p| [(p, true), (p, false)]) {
                let re = compile_regexp(pattern, fold).unwrap();
                let mut cache = re.create_cache();
                let literal = if fold { pattern.to_lowercase() } else { pattern.to_string() };
                for kind in [PartKind::Regexp, PartKind::LiteralOrRegexp] {
                    let expected = |texts: &[String], cache: &mut Cache| -> Vec<u32> {
                        (0..texts.len() as u32)
                            .filter(|&i| {
                                let entry = &texts[i as usize];
                                let folded = if fold { entry.to_lowercase() } else { entry.clone() };
                                regexp_is_match_with(&re, cache, entry.as_bytes())
                                    || (kind == PartKind::LiteralOrRegexp && needs_literal_fallback(pattern) && folded.contains(&literal))
                            })
                            .collect()
                    };
                    let part = [FilterPart { kind, text: pattern.to_string(), fold }];
                    let mut m = Matcher::new(texts.clone());
                    m.filter_parts(&part);
                    assert_eq!(m.matches(), expected(&texts, &mut cache).as_slice(), "{kind:?} {pattern:?} fold {fold}");
                    if !texts.iter().any(String::is_empty) {
                        let mut m = joined.copy();
                        m.filter_parts(&part);
                        assert_eq!(m.matches(), expected(&texts, &mut cache).as_slice(), "lines: {kind:?} {pattern:?} fold {fold}");
                    }
                    // Few entries, narrowed by literal parts first: each
                    // searched without the prefilter.
                    let narrowing = ["let", "gamma"];
                    let mut m = Matcher::new(texts.clone());
                    m.filter_parts(&[FilterPart::literal("let", true), FilterPart::literal("gamma", true), part[0].clone()]);
                    let few: Vec<u32> = expected(&texts, &mut cache)
                        .into_iter()
                        .filter(|&i| narrowing.iter().all(|w| texts[i as usize].to_lowercase().contains(w)))
                        .collect();
                    let narrowed = texts.iter().filter(|t| narrowing.iter().all(|w| t.to_lowercase().contains(w))).count();
                    assert!(narrowed > 0 && narrowed * 16 < texts.len(), "{narrowed}");
                    assert_eq!(m.matches(), few.as_slice(), "few: {kind:?} {pattern:?} fold {fold}");
                }
            }
        }
        // A match running past an entry is in none of them.
        let mut m = Matcher::new(["a", "bc", "d"].map(String::from).to_vec());
        m.filter_parts(&[FilterPart { kind: PartKind::Regexp, text: "abcd|bc".into(), fold: false }]);
        assert_eq!(m.matches(), &[1]);
        let mut m = Matcher::of_lines(&techne_text::ropey::Rope::from_str("abc\nd"));
        m.filter_parts(&[FilterPart { kind: PartKind::Regexp, text: "abc\\nd|bc".into(), fold: false }]);
        assert_eq!(m.matches(), &[0]);
    }

    #[test]
    fn orderless_parts_and_regexp_broadening() {
        let mut m = Matcher::new(
            ["alpha-one", "beta-two", "describe-named-command", "hello world", "foo.bar", "fooxbar"].map(String::from).to_vec(),
        );
        // Narrow to literal "alpha", then broaden with regexp "alpha|beta".
        m.filter_parts(&[FilterPart::literal("alpha", true)]);
        assert_eq!(m.matches(), &[0]);
        m.filter_parts(&[FilterPart { kind: PartKind::Regexp, text: "alpha|beta".into(), fold: true }]);
        assert_eq!(m.matches(), &[0, 1]);

        // Flex subsequence matching.
        m.filter_parts(&[FilterPart { kind: PartKind::Flex, text: "dscrb".into(), fold: true }]);
        assert_eq!(m.matches(), &[2]);

        // Literal with embedded space (escaped space in Orderless).
        m.filter_parts(&[FilterPart::literal("hello world", true)]);
        assert_eq!(m.matches(), &[3]);

        // Literal dot vs regexp dot.
        m.filter_parts(&[FilterPart::literal("foo.bar", true)]);
        assert_eq!(m.matches(), &[4]);
        m.filter_parts(&[FilterPart { kind: PartKind::Regexp, text: "foo.bar".into(), fold: true }]);
        assert_eq!(m.matches(), &[4, 5]);

        // LiteralOrRegexp matches both literal punctuation and regexp.
        let mut m2 = Matcher::new(["foo+bar", "foooobar", "baz"].map(String::from).to_vec());
        m2.filter_parts(&[FilterPart { kind: PartKind::LiteralOrRegexp, text: "foo+bar".into(), fold: true }]);
        assert_eq!(m2.matches(), &[0, 1]);

        // Unicode context-sensitive case folding (Greek final sigma):
        // filtering with folded `ος` then case-sensitive `ΟΣ` must not
        // falsely reuse the empty cached result.
        let mut greek = Matcher::new(vec!["ΟΣΑ".into()]);
        greek.filter_parts(&[FilterPart::literal("ος", true)]);
        assert_eq!(greek.matches(), &[] as &[u32]);
        greek.filter_parts(&[FilterPart::literal("ΟΣ", false)]);
        assert_eq!(greek.matches(), &[0]);

        let mut greek_flex = Matcher::new(vec!["ΟΣΑ".into()]);
        greek_flex.filter_parts(&[FilterPart { kind: PartKind::Flex, text: "ος".into(), fold: true }]);
        assert_eq!(greek_flex.matches(), &[] as &[u32]);
        greek_flex.filter_parts(&[FilterPart { kind: PartKind::Flex, text: "ΟΣ".into(), fold: false }]);
        assert_eq!(greek_flex.matches(), &[0]);
    }

    #[test]
    fn lazy_dfa_survives_cache_clears_across_entries() {
        // Pattern with many DFA states so a small cache clears mid-loop,
        // invalidating `start` unless recomputed.
        let pattern = "[ab]{6}a[ab]{6}";
        let mut text = String::new();
        let mut spans = Vec::new();
        for i in 0u32..512 {
            let from = text.len() as u32;
            for bit in 0..14 {
                text.push(if (i >> (bit % 9)) & 1 == 0 { 'a' } else { 'b' });
            }
            if i % 7 == 0 {
                text.push_str("zzzz");
            }
            spans.push((from, text.len() as u32));
        }
        let entries: Vec<u32> = (0..spans.len() as u32).collect();
        let re = compile_regexp(pattern, false).unwrap();
        let mut cache = re.create_cache();
        let expected: Vec<u32> = entries
            .iter()
            .copied()
            .filter(|&i| {
                regexp_is_match_with(&re, &mut cache, &text.as_bytes()[spans[i as usize].0 as usize..spans[i as usize].1 as usize])
            })
            .collect();
        assert!(!expected.is_empty() && expected.len() < entries.len());
        let got = entries_matching_with_capacity(pattern, false, &text, &spans, &entries, Some(4096)).unwrap();
        assert_eq!(got, expected);
    }
}
