//! Language server for techne Lisp (stdio).
//!
//! For editors other than Techne's own, which asks the running VM instead
//! (as nREPL clients do). Diagnostics (reader errors, unbound identifiers,
//! missing requires, libraries and included files, docstrings as checkdoc
//! checks them), go-to-definition, hover
//! (signature, docstring, built-in descriptions), completion and document
//! symbols. Files are read by the VM's reader and analysed syntactically
//! (see `analysis`); no user code is run. What the runtime defines comes
//! from the plain language and a generated catalog of the runtime libraries.

mod analysis;
mod shape;

use std::rc::Rc;
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};

use analysis::{Analysis, Def, DefKind, Macros, Span, analyze, checkdoc, head, ident, library_name, list, redefine, string_lit, unbound};
use shape::Shape;
use techne_vm::reader::{Syntax, read_syntax};
use tower_lsp::{Client, LanguageServer, LspService, Server, jsonrpc::Result, lsp_types::*};

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn package_id(sexp: &techne_vm::reader::Syntax) -> Option<(String, String)> {
    let items = list(sexp)?;
    if items.len() != 2 {
        return None;
    }
    Some((ident(&items[0])?.0, ident(&items[1])?.0))
}

/// The content-addressed package store directory, matching `(package-store-dir)`
/// in `(techne lock)`: `$TECHNE_PACKAGE_STORE`, else `$XDG_DATA_HOME/techne/packages/store`,
/// else `$HOME/.local/share/techne/packages/store`.
fn package_store_dir() -> Option<PathBuf> {
    if let Some(env) = std::env::var_os("TECHNE_PACKAGE_STORE") {
        let p = PathBuf::from(env);
        if p.is_absolute() {
            return Some(p);
        }
    }
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME") {
        let p = PathBuf::from(xdg);
        if p.is_absolute() {
            return Some(p.join("techne/packages/store"));
        }
    }
    std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/share/techne/packages/store"))
}

/// Whether a library name segment is a safe, non-hidden path component.
fn valid_lib_part(part: &str) -> bool {
    !part.is_empty() && !part.starts_with('.') && !part.contains('/') && !part.contains('\\') && !part.contains('\0') && part != ".."
}

/// Resolve `<package>/lib/<parts>.sld`, verifying every name component and
/// canonical containment inside `<package>/lib`.
fn contained_package_library_file(package: &Path, parts: &[String]) -> Option<PathBuf> {
    if !parts.iter().all(|p| valid_lib_part(p)) {
        return None;
    }
    let lib_dir = package.join("lib").canonicalize().ok()?;
    let candidate = lib_dir.join(format!("{}.sld", parts.join("/"))).canonicalize().ok()?;
    (candidate.is_file() && candidate.starts_with(&lib_dir)).then_some(candidate)
}

/// Resolve a relative directory path `rel` against `base`, rejecting absolute
/// paths and (when `boundary` is given) any canonical path escaping `boundary`.
fn safe_relative_dir(base: &Path, rel: &str, boundary: Option<&Path>) -> Option<PathBuf> {
    if rel.is_empty() || rel.contains('\0') || rel.contains('\\') {
        return None;
    }
    let rel_path = Path::new(rel);
    if rel_path.is_absolute() || rel_path.components().any(|c| matches!(c, std::path::Component::RootDir | std::path::Component::Prefix(_)))
    {
        return None;
    }
    let canon = base.join(rel_path).canonicalize().ok()?;
    if let Some(bound) = boundary {
        let canon_bound = bound.canonicalize().ok()?;
        if !canon.starts_with(&canon_bound) {
            return None;
        }
    }
    Some(canon)
}

/// Whether `path` resides inside the content-addressed package store.
fn is_inside_store(path: &Path) -> bool {
    let Some(store) = package_store_dir() else { return false };
    let store = store.canonicalize().unwrap_or(store);
    let canon = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    canon.starts_with(&store)
}

/// Read and parse `dir/techne-package.scm` as pure data, returning its top-level
/// `(package ...)` form elements if valid.
fn read_manifest_forms(dir: &Path) -> Option<Vec<Syntax>> {
    let text = std::fs::read_to_string(dir.join("techne-package.scm")).ok()?;
    let forms = read_syntax(&text).ok()?;
    let manifest = list(forms.first()?)?;
    if head(manifest).as_deref() != Some("package") {
        return None;
    }
    Some(manifest.to_vec())
}

/// Locate the consuming workspace/project root that owns `techne.lock` and
/// root `(override ...)` declarations, kept distinct from `pkg_root` (the
/// nearest manifest above the file being analysed).
fn find_project_root(dir: &Path, pkg_root: &Path, workspace_roots: &[PathBuf]) -> Option<PathBuf> {
    let canon_dir = dir.canonicalize().unwrap_or_else(|_| dir.to_path_buf());
    let canon_pkg = pkg_root.canonicalize().unwrap_or_else(|_| pkg_root.to_path_buf());
    let enclosing_ws = workspace_roots.iter().find(|ws| canon_dir.starts_with(ws));

    if let Some(ws) = enclosing_ws {
        for ancestor in canon_dir.ancestors() {
            if !ancestor.starts_with(ws) {
                break;
            }
            if ancestor.join("techne.lock").is_file() {
                return Some(ancestor.to_path_buf());
            }
        }
        if ws.join("techne.lock").is_file() {
            return Some(ws.clone());
        }
    }
    // Files opened inside `store/<tree-sha256>/` resolve against the open workspace
    // project's `techne.lock`; other files prefer their own ancestor lockfile first.
    if is_inside_store(&canon_dir)
        && let Some(ws) = workspace_roots.iter().find(|ws| ws.join("techne.lock").is_file())
    {
        return Some(ws.clone());
    }
    if let Some(ancestor) = canon_dir.ancestors().find(|d| d.join("techne.lock").is_file()) {
        return Some(ancestor.to_path_buf());
    }
    if let Some(ws) = workspace_roots.iter().find(|ws| ws.join("techne.lock").is_file()) {
        return Some(ws.clone());
    }
    // Without a lockfile, a package inside the content-addressed store is still
    // a dependency and never acts as a root project for overrides.
    if is_inside_store(&canon_pkg) {
        return None;
    }
    Some(canon_pkg)
}

/// Find the materialized directory of `(owner pkg)` from `lock_root/techne.lock`,
/// reading the lockfile as pure data without evaluating anything.
fn locked_package_dir(lock_root: &Path, workspace_roots: &[PathBuf], owner: &str, pkg: &str) -> Option<PathBuf> {
    let text = std::fs::read_to_string(lock_root.join("techne.lock")).ok()?;
    let forms = read_syntax(&text).ok()?;
    let lock = list(forms.first()?)?;
    if head(lock).as_deref() != Some("lock") {
        return None;
    }
    let canon_lock_root = lock_root.canonicalize().unwrap_or_else(|_| lock_root.to_path_buf());
    let boundary = workspace_roots.iter().find(|ws| canon_lock_root.starts_with(ws)).map(PathBuf::as_path).unwrap_or(&canon_lock_root);
    for clause in lock.iter().skip(1).filter_map(list) {
        if head(clause).as_deref() != Some("package") {
            continue;
        }
        if !clause.get(1).and_then(package_id).is_some_and(|(o, p)| o == owner && p == pkg) {
            continue;
        }
        let mut source_path: Option<String> = None;
        let mut is_git_source = false;
        let mut tree_hash: Option<String> = None;
        for field in clause.iter().skip(3).filter_map(list) {
            match head(field).as_deref() {
                Some("source") => {
                    if let Some(src) = field.get(1).and_then(list) {
                        match head(src).as_deref() {
                            Some("path") => source_path = src.get(1).and_then(string_lit),
                            Some("github" | "git" | "local") => is_git_source = true,
                            _ => {}
                        }
                    }
                }
                Some("tree-sha256") => {
                    tree_hash = field.get(1).and_then(string_lit);
                }
                _ => {}
            }
        }
        if let Some(rel) = source_path {
            return safe_relative_dir(lock_root, &rel, Some(boundary));
        }
        if is_git_source {
            let hash = tree_hash?;
            if hash.len() == 64 && hash.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
                return package_store_dir().map(|store| store.join(hash));
            }
        }
    }
    None
}

/// Find an entry for `(owner pkg)` inside a `(depends ...)` or `(override ...)` clause.
fn manifest_clause_source<'a>(manifest: &'a [Syntax], clause_name: &str, owner: &str, pkg: &str) -> Option<&'a [Syntax]> {
    manifest
        .iter()
        .skip(2)
        .filter_map(list)
        .filter(|clause| head(clause).as_deref() == Some(clause_name))
        .flat_map(|clause| clause.iter().skip(1))
        .filter_map(|entry| {
            let entry = list(entry)?;
            let (eo, ep) = package_id(entry.first()?)?;
            (eo == owner && ep == pkg).then(|| list(entry.get(1)?)).flatten()
        })
        .next()
}

/// Where a file in `dir` finds library `parts` if a package provides it,
/// as the runtime does once the file's package is used (`(techne
/// package)` / `(techne lock)`): the package the file is in, by the nearest
/// manifest above, `techne-package.scm`, for the libraries of its own name,
/// under its `lib`; or a direct dependency resolved via root `(override ...)`,
/// `techne.lock` + content-addressed store, or relative `(path ...)`. Some:
/// the library is such a package's, found there or, None inside, missing.
/// None: no package the file may import from provides it.
fn package_library(parts: &[String], dir: &Path, workspace_roots: &[PathBuf]) -> Option<Option<PathBuf>> {
    if parts.len() < 2 {
        return None;
    }
    let pkg_root = dir.ancestors().find(|d| d.join("techne-package.scm").is_file())?;
    let manifest = read_manifest_forms(pkg_root)?;
    let (owner, pkg) = (parts[0].as_str(), parts[1].as_str());
    if package_id(manifest.get(1)?).is_some_and(|(o, p)| o == owner && p == pkg) {
        return Some(contained_package_library_file(pkg_root, parts));
    }
    let dep_source = manifest_clause_source(&manifest, "depends", owner, pkg)?;
    let project_root = find_project_root(dir, pkg_root, workspace_roots);
    if let Some(proj) = project_root.as_deref() {
        // Only the consuming project root's `(override ...)` is honored.
        if let Some(proj_manifest) = read_manifest_forms(proj)
            && let Some(ov) = manifest_clause_source(&proj_manifest, "override", owner, pkg)
            && head(ov).as_deref() == Some("path")
            && let Some(rel) = ov.get(1).and_then(string_lit)
            && let Some(ov_dir) = safe_relative_dir(proj, &rel, None)
        {
            return Some(contained_package_library_file(&ov_dir, parts));
        }
        // Locked dependency from the consuming project's `techne.lock` + store.
        if let Some(locked_dir) = locked_package_dir(proj, workspace_roots, owner, pkg) {
            return Some(contained_package_library_file(&locked_dir, parts));
        }
    }
    // Unlocked fallback for local `(path ...)` dependencies (never for immutable store packages).
    if !is_inside_store(pkg_root)
        && head(dep_source).as_deref() == Some("path")
        && let Some(rel) = dep_source.get(1).and_then(string_lit)
        && let Some(dep_dir) = safe_relative_dir(pkg_root, &rel, None)
    {
        return Some(contained_package_library_file(&dep_dir, parts));
    }
    Some(None)
}

/// Byte offset to an LSP position (UTF-16 columns).
/// Byte `offset` of `text`, or the start of the character it falls in.
fn boundary(text: &str, offset: usize) -> usize {
    (0..=offset.min(text.len())).rev().find(|&i| text.is_char_boundary(i)).unwrap_or(0)
}

/// The position of byte `offset` of `text`, or of the character it falls in.
fn position(text: &str, offset: u32) -> Position {
    let offset = boundary(text, offset as usize);
    let before = &text[..offset];
    let line = before.matches('\n').count() as u32;
    let line_start = before.rfind('\n').map_or(0, |i| i + 1);
    let character = text[line_start..offset].encode_utf16().count() as u32;
    Position { line, character }
}

fn offset(text: &str, pos: Position) -> u32 {
    let mut line_start = 0;
    for _ in 0..pos.line {
        match text[line_start..].find('\n') {
            Some(i) => line_start += i + 1,
            None => return text.len() as u32,
        }
    }
    let line = &text[line_start..text[line_start..].find('\n').map_or(text.len(), |i| line_start + i)];
    let mut units = 0;
    for (i, c) in line.char_indices() {
        if units >= pos.character {
            return (line_start + i) as u32;
        }
        units += c.len_utf16() as u32;
    }
    (line_start + line.len()) as u32
}

fn range(text: &str, span: Span) -> Range {
    Range { start: position(text, span.0), end: position(text, span.1) }
}

/// A definition from another (required) file.
#[derive(Clone)]
struct External {
    uri: Url,
    text: Rc<str>,
    def: Def,
}

/// How many files in a row may define names by macros that the next exports.
const DEEPEST: usize = 100;

/// The files read to analyse one: many are required more than once.
#[derive(Default)]
struct Reading {
    /// Those being read, which may require each other.
    within: Vec<Url>,
    done: HashMap<Url, Rc<(Analysis, Vec<External>)>>,
}

struct Backend {
    client: Client,
    docs: Mutex<HashMap<Url, String>>,
    workspace_roots: Mutex<Vec<PathBuf>>,
    builtins: HashMap<String, String>,
    /// The runtime's macros (from `builtins`).
    builtin_macros: Macros,
    /// Every name the runtime defines, internal ones included: not unbound.
    runtime_names: HashSet<String>,
}

impl Backend {
    fn text(&self, uri: &Url) -> Option<String> {
        lock(&self.docs).get(uri).cloned()
    }

    fn workspace_roots(&self) -> Vec<PathBuf> {
        lock(&self.workspace_roots).clone()
    }

    /// The analysis of a file, with the definitions of the files it
    /// requires (their macros taken into account) and the requires that
    /// were not found.
    fn analysis(&self, uri: &Url, text: &str) -> (Analysis, Vec<External>, Vec<(String, Span)>) {
        self.analysis_in_place(uri, text, &mut Reading::default())
    }

    fn analysis_in_place(&self, uri: &Url, text: &str, reading: &mut Reading) -> (Analysis, Vec<External>, Vec<(String, Span)>) {
        reading.within.push(uri.clone());
        let (a, mut externals, missing) = self.analysis_within(uri, text, reading);
        // A part of another file uses what that file defines and imports.
        let part = a.error.is_none() && a.imports.is_empty() && a.requires.is_empty() && a.libraries.is_empty();
        let Some((outer, outer_text)) = part.then(|| self.includer(uri)).flatten() else { return (a, externals, missing) };
        // Which may be a part itself.
        if reading.within.contains(&outer) {
            return (a, externals, missing);
        }
        let (whole, more, _) = self.analysis_in_place(&outer, &outer_text, reading);
        externals.extend(externals_of(&whole, &outer, &outer_text));
        // This file as the outer one names it, perhaps through a link.
        let own = canonical(uri);
        let files: HashSet<Url> = more.iter().map(|e| e.uri.clone()).collect();
        let same: HashSet<Url> = files.into_iter().filter(|file| file == uri || canonical(file) == own).collect();
        externals.extend(more.into_iter().filter(|e| !same.contains(&e.uri)));
        let mut macros = self.macros();
        redefine(&mut macros, externals.iter().map(|e| &e.def));
        (analyze(text, &macros), externals, missing)
    }

    /// The file that includes this one, from its directory or the one above.
    fn includer(&self, uri: &Url) -> Option<(Url, String)> {
        let path = uri.to_file_path().ok()?;
        let own = path.canonicalize().ok()?;
        let name = format!("{}\"", path.file_name()?.to_str()?);
        let includes_it = |outer: &Path, text: &str| {
            let a = analyze(text, &Macros::new());
            a.includes.iter().any(|(file, _)| outer.parent().is_some_and(|dir| dir.join(file).canonicalize().is_ok_and(|p| p == own)))
        };
        for dir in path.ancestors().skip(1).take(2) {
            let mut files: Vec<PathBuf> = std::fs::read_dir(dir).ok()?.filter_map(|e| Some(e.ok()?.path())).collect();
            files.sort();
            for file in files.into_iter().filter(|f| f.extension().is_some_and(|e| e == "scm" || e == "sld")) {
                let Ok(outer) = Url::from_file_path(&file) else { continue };
                let Some(text) = self.text(&outer).or_else(|| std::fs::read_to_string(&file).ok()) else { continue };
                // Most files do not even mention it.
                if text.contains("(include") && text.contains(&name) && includes_it(&file, &text) {
                    return Some((outer, text));
                }
            }
        }
        None
    }

    fn analysis_within(&self, uri: &Url, text: &str, reading: &mut Reading) -> (Analysis, Vec<External>, Vec<(String, Span)>) {
        let mut macros = self.macros();
        let a = analyze(text, &macros);
        let (mut externals, missing) = self.externals(uri, &a, reading);
        // What a file includes comes before what it imports.
        let changed = redefine(&mut macros, externals.iter().map(|e| &e.def));
        let full = if changed { analyze(text, &macros) } else { a };
        // Included files use the macros this one imports and its own.
        redefine(&mut macros, full.top_level());
        if macros.values().any(Option::is_some) {
            let base = directory(uri);
            let includes = full.includes.iter().filter_map(|(name, _)| included(&base, name, &macros));
            externals.extend(includes.flat_map(|(_, defs)| defs));
        }
        (full, externals, missing)
    }

    /// The macros that every file can use.
    fn macros(&self) -> Macros {
        self.builtin_macros.clone()
    }

    /// Whether every file knows what `head` means, or it is not a macro.
    fn is_builtin(&self, head: &str) -> bool {
        techne_vm::compiler::is_special_form(head) || self.runtime_names.contains(head) || self.builtins.contains_key(head)
    }

    /// The definitions in a file that others use and in those it includes.
    /// Names that an imported macro defines need its imports as well. Read
    /// them only then: this runs on each edit of a file that requires it.
    fn definitions(&self, uri: &Url, text: &str, reading: &mut Reading) -> Rc<(Analysis, Vec<External>)> {
        if let Some(known) = reading.done.get(uri) {
            return known.clone();
        }
        let found = Rc::new(self.read_definitions(uri, text, reading));
        // What a file in progress has so far depends on who asks.
        if !reading.within.contains(uri) {
            reading.done.insert(uri.clone(), found.clone());
        }
        found
    }

    fn read_definitions(&self, uri: &Url, text: &str, reading: &mut Reading) -> (Analysis, Vec<External>) {
        let own = |a: &Analysis| externals_of(a, uri, text);
        let macros = self.macros();
        let a = analyze(text, &macros);
        let mut defs = own(&a);
        let mut parts = Vec::new();
        for (b, more) in a.includes.iter().filter_map(|(name, _)| included(&directory(uri), name, &macros)) {
            parts.push(b);
            defs.extend(more);
        }
        // Names it promises but does not seem to define. Many only pass on
        // what they require. A file that lists none promises all it defines.
        let defined: HashSet<&str> = defs.iter().map(|e| e.def.name.as_str()).collect();
        let exports = a.libraries.iter().flat_map(|(_, e)| e.iter().map(|(inside, _)| inside));
        let missing: HashSet<&str> = a.provides.iter().chain(exports).map(String::as_str).filter(|n| !defined.contains(n)).collect();
        let lists = !a.provides.is_empty() || !a.libraries.is_empty();
        // A macro with a shape may define names in another included file.
        let shaped: HashSet<&str> = defs.iter().filter(|e| e.def.shape.is_some()).map(|e| e.def.name.as_str()).collect();
        let known = |h: &str| self.is_builtin(h) || defined.contains(h) && !shaped.contains(h);
        let complete = lists && missing.is_empty() || !std::iter::once(&a).chain(&parts).any(|f| f.may_define(&missing, known));
        if complete || reading.within.contains(uri) || reading.within.len() > DEEPEST {
            return (a, defs);
        }
        reading.within.push(uri.clone());
        let (a, externals, _) = self.analysis_within(uri, text, reading);
        reading.within.pop();
        let mut defs = own(&a);
        let files: Vec<PathBuf> = a.includes.iter().filter_map(|(name, _)| directory(uri).join(name).canonicalize().ok()).collect();
        defs.extend(externals.into_iter().filter(|e| e.uri.to_file_path().is_ok_and(|p| files.contains(&p))));
        (a, defs)
    }

    /// Exported top-level definitions of the files `a` requires.
    fn externals(&self, uri: &Url, a: &Analysis, reading: &mut Reading) -> (Vec<External>, Vec<(String, Span)>) {
        let base = directory(uri);
        let mut out = Vec::new();
        let mut missing = Vec::new();
        for (spec, span) in &a.requires {
            let path = base.join(spec);
            let Ok(text) = std::fs::read_to_string(&path) else {
                missing.push((format!("cannot find module {spec}"), *span));
                continue;
            };
            let Ok(file_uri) = Url::from_file_path(path.canonicalize().unwrap_or(path)) else { continue };
            let found = self.definitions(&file_uri, &text, reading);
            let (other, defs) = &*found;
            let provided = |e: &&External| e.uri == file_uri && (other.provides.is_empty() || other.provides.contains(&e.def.name));
            out.extend(defs.iter().filter(provided).cloned());
        }
        for (name, span) in &a.includes {
            match included(&base, name, &self.macros()) {
                Some((_, defs)) => out.extend(defs),
                None => missing.push((format!("cannot find included file {name}"), *span)),
            }
        }
        let here = Here { uri, text: &self.text(uri).unwrap_or_default(), a };
        for set in &a.imports {
            match self.import_set(&base, &here, set, reading) {
                Ok(defs) => out.extend(defs),
                Err(name) => missing.push((name, set.span)),
            }
        }
        (out, missing)
    }

    /// The definitions an R7RS import set brings in, as the VM finds them:
    /// a library defined in this file, or `a/b.sld` beside it, on
    /// `TECHNE_LIBRARY_PATH` or among Techne's own. The built-in libraries
    /// (`(scheme ...)`, `(srfi 69)`, `(techne)`) bring builtins, known
    /// anyway. Err: a library not found.
    fn import_set(
        &self,
        base: &std::path::Path,
        here: &Here,
        set: &Syntax,
        reading: &mut Reading,
    ) -> std::result::Result<Vec<External>, String> {
        let items = list(set).unwrap_or(&[]);
        let names = |from: usize| -> Vec<String> { items[from.min(items.len())..].iter().filter_map(ident).map(|(n, _)| n).collect() };
        let mut inner = || items.get(1).map_or(Ok(vec![]), |s| self.import_set(base, here, s, reading));
        let renamed = |defs: Vec<External>, f: &dyn Fn(&str) -> Option<String>| -> Vec<External> {
            defs.into_iter()
                .filter_map(|mut e| {
                    e.def.name = f(&e.def.name)?;
                    Some(e)
                })
                .collect()
        };
        Ok(match head(items).as_deref() {
            Some("only") => {
                let keep = names(2);
                renamed(inner()?, &|n| keep.iter().any(|k| k == n).then(|| n.to_string()))
            }
            Some("except") => {
                let drop = names(2);
                renamed(inner()?, &|n| (!drop.iter().any(|k| k == n)).then(|| n.to_string()))
            }
            Some("prefix") => {
                let prefix = names(2).pop().unwrap_or_default();
                renamed(inner()?, &|n| Some(format!("{prefix}{n}")))
            }
            Some("rename") => {
                let pairs: Vec<(String, String)> = items[2.min(items.len())..]
                    .iter()
                    .filter_map(|p| match list(p).map(|l| l.iter().filter_map(ident).map(|(n, _)| n).collect::<Vec<_>>()) {
                        Some(v) if v.len() == 2 => Some((v[0].clone(), v[1].clone())),
                        _ => None,
                    })
                    .collect();
                renamed(inner()?, &|n| Some(pairs.iter().find(|(f, _)| f == n).map_or(n.to_string(), |(_, t)| t.clone())))
            }
            _ => {
                let parts = library_name(set);
                let written = format!("({})", parts.join(" "));
                if matches!(parts.first().map(String::as_str), Some("scheme")) || techne_vm::library::is_builtin(&parts) {
                    return Ok(vec![]);
                }
                // A library this file defines: its definitions are here.
                if let Some((_, exports)) = here.a.libraries.iter().find(|(n, _)| *n == parts) {
                    return Ok(exported(exports, &externals_of(here.a, here.uri, here.text)));
                }
                // A package's, where the package has it and nowhere else;
                // any other where the library path finds it.
                let ws_roots = self.workspace_roots();
                let file = package_library(&parts, base, &ws_roots)
                    .unwrap_or_else(|| techne_vm::library::library_file(&parts, base))
                    .ok_or_else(|| format!("cannot find library {written}"))?;
                let text = std::fs::read_to_string(&file).map_err(|_| format!("cannot read library {written}"))?;
                let uri = Url::from_file_path(file.canonicalize().unwrap_or(file)).map_err(|_| written.clone())?;
                let found = self.definitions(&uri, &text, reading);
                let (other, defs) = &*found;
                other.libraries.iter().find(|(n, _)| *n == parts).map(|(_, exports)| exported(exports, defs)).unwrap_or_default()
            }
        })
    }

    async fn publish(&self, uri: Url, text: String) {
        let diagnostics = self.diagnostics(&uri, &text);
        self.client.publish_diagnostics(uri, diagnostics, None).await;
    }

    fn diagnostics(&self, uri: &Url, text: &str) -> Vec<Diagnostic> {
        let text = text.to_string();
        let (a, externals, missing) = self.analysis(uri, &text);
        let mut diagnostics = Vec::new();
        if let Some((msg, pos)) = &a.error {
            // The character the error is at, whole.
            let start = boundary(&text, *pos as usize);
            let end = text[start..].chars().next().map_or(start, |c| start + c.len_utf8());
            diagnostics.push(Diagnostic {
                range: Range { start: position(&text, start as u32), end: position(&text, end as u32) },
                severity: Some(DiagnosticSeverity::ERROR),
                message: msg.clone(),
                source: Some("techne".into()),
                ..Diagnostic::default()
            });
        } else {
            for (spec, span) in missing.into_iter().chain(a.faults.iter().cloned()) {
                diagnostics.push(Diagnostic {
                    range: range(&text, span),
                    severity: Some(DiagnosticSeverity::ERROR),
                    message: spec,
                    source: Some("techne".into()),
                    ..Diagnostic::default()
                });
            }
            let known: HashSet<String> = self
                .runtime_names
                .iter()
                .chain(self.builtins.keys())
                .cloned()
                .chain(externals.iter().map(|e| e.def.name.clone()))
                .collect();
            for (message, span) in checkdoc(&text, &a) {
                diagnostics.push(Diagnostic {
                    range: range(&text, span),
                    severity: Some(DiagnosticSeverity::WARNING),
                    message,
                    source: Some("checkdoc".into()),
                    ..Diagnostic::default()
                });
            }
            for r in unbound(&a, &known) {
                diagnostics.push(Diagnostic {
                    range: range(&text, r.span),
                    severity: Some(DiagnosticSeverity::WARNING),
                    message: format!("unbound identifier: {}", r.name),
                    source: Some("techne".into()),
                    ..Diagnostic::default()
                });
            }
        }
        diagnostics
    }
}

/// The file being analysed, for libraries it defines itself.
struct Here<'a> {
    uri: &'a Url,
    text: &'a str,
    a: &'a Analysis,
}

/// The shape that the text of a `define-syntax-shape` form declares.
fn declared_shape(text: &str) -> std::result::Result<Arc<Shape>, String> {
    let forms = read_syntax(text).map_err(|e| e.message)?;
    let form = forms.first().ok_or("expected a form")?;
    Shape::declared(list(form).unwrap_or(&[]), form.span).map(|(_, shape)| Arc::new(shape)).map_err(|(message, _)| message)
}

fn canonical(uri: &Url) -> Option<PathBuf> {
    uri.to_file_path().ok()?.canonicalize().ok()
}

fn directory(uri: &Url) -> PathBuf {
    uri.to_file_path().ok().and_then(|p| p.parent().map(PathBuf::from)).unwrap_or_default()
}

/// An included file (relative to `dir`), and the top-level definitions in it
/// and in those it includes.
fn included(dir: &std::path::Path, name: &str, macros: &Macros) -> Option<(Analysis, Vec<External>)> {
    included_within(dir, name, macros, 8)
}

fn included_within(dir: &std::path::Path, name: &str, macros: &Macros, levels: usize) -> Option<(Analysis, Vec<External>)> {
    let path = dir.join(name);
    let text = std::fs::read_to_string(&path).ok()?;
    let uri = Url::from_file_path(path.canonicalize().unwrap_or(path)).ok()?;
    let a = analyze(&text, macros);
    let mut defs = externals_of(&a, &uri, &text);
    if levels > 0 {
        let inner = a.includes.iter().filter_map(|(name, _)| included_within(&directory(&uri), name, macros, levels - 1));
        defs.extend(inner.flat_map(|(_, defs)| defs));
    }
    Some((a, defs))
}

/// The top-level definitions of the file `uri`, for others.
fn externals_of(a: &Analysis, uri: &Url, text: &str) -> Vec<External> {
    let text: Rc<str> = text.into();
    a.top_level().map(|d| External { uri: uri.clone(), text: text.clone(), def: d.clone() }).collect()
}

/// The definitions a library's exports `(inside, outside)` name, by the
/// names importers see.
fn exported(exports: &[(String, String)], defs: &[External]) -> Vec<External> {
    exports
        .iter()
        .filter_map(|(inside, outside)| {
            let e = defs.iter().find(|e| e.def.name == *inside)?;
            Some(External { uri: e.uri.clone(), text: e.text.clone(), def: Def { name: outside.clone(), ..e.def.clone() } })
        })
        .collect()
}

fn hover_text(def: &Def) -> String {
    let header = def.signature.clone().unwrap_or_else(|| def.name.clone());
    let kind = match def.kind {
        DefKind::Function => "procedure",
        DefKind::Variable => "variable",
        DefKind::Macro => "syntax",
        DefKind::Record => "record type",
        DefKind::Generic => "generic function",
        DefKind::Local => "local",
    };
    let mut s = format!("```scheme\n{header}\n```\n{kind}");
    if let Some(doc) = &def.doc {
        s.push_str("\n\n");
        s.push_str(doc);
    }
    s
}

fn completion_kind(kind: DefKind) -> CompletionItemKind {
    match kind {
        DefKind::Function | DefKind::Generic => CompletionItemKind::FUNCTION,
        DefKind::Macro => CompletionItemKind::KEYWORD,
        DefKind::Record => CompletionItemKind::STRUCT,
        DefKind::Variable | DefKind::Local => CompletionItemKind::VARIABLE,
    }
}

#[tower_lsp::async_trait]
impl LanguageServer for Backend {
    async fn initialize(&self, params: InitializeParams) -> Result<InitializeResult> {
        let mut roots = Vec::new();
        let mut push_root = |p: PathBuf| {
            let p = p.canonicalize().unwrap_or(p);
            if !roots.contains(&p) {
                roots.push(p);
            }
        };
        if let Some(folders) = params.workspace_folders {
            for folder in folders {
                if let Ok(path) = folder.uri.to_file_path() {
                    push_root(path);
                }
            }
        }
        #[allow(deprecated)]
        if let Some(uri) = params.root_uri
            && let Ok(path) = uri.to_file_path()
        {
            push_root(path);
        }
        #[allow(deprecated)]
        if let Some(path) = params.root_path {
            push_root(PathBuf::from(path));
        }
        *lock(&self.workspace_roots) = roots;
        Ok(InitializeResult {
            capabilities: ServerCapabilities {
                text_document_sync: Some(TextDocumentSyncCapability::Kind(TextDocumentSyncKind::FULL)),
                hover_provider: Some(HoverProviderCapability::Simple(true)),
                definition_provider: Some(OneOf::Left(true)),
                completion_provider: Some(CompletionOptions::default()),
                document_symbol_provider: Some(OneOf::Left(true)),
                ..ServerCapabilities::default()
            },
            server_info: Some(ServerInfo { name: "techne-lsp".into(), version: None }),
        })
    }

    async fn shutdown(&self) -> Result<()> {
        Ok(())
    }

    async fn did_open(&self, p: DidOpenTextDocumentParams) {
        let uri = p.text_document.uri;
        lock(&self.docs).insert(uri.clone(), p.text_document.text.clone());
        self.publish(uri, p.text_document.text).await;
    }

    async fn did_change(&self, p: DidChangeTextDocumentParams) {
        if let Some(change) = p.content_changes.into_iter().last() {
            let uri = p.text_document.uri;
            lock(&self.docs).insert(uri.clone(), change.text.clone());
            self.publish(uri, change.text).await;
        }
    }

    async fn did_close(&self, p: DidCloseTextDocumentParams) {
        lock(&self.docs).remove(&p.text_document.uri);
        // A closed file has no diagnostics; say so, or the client's
        // squiggles for it stay.
        self.client.publish_diagnostics(p.text_document.uri, Vec::new(), None).await;
    }

    async fn hover(&self, p: HoverParams) -> Result<Option<Hover>> {
        let uri = p.text_document_position_params.text_document.uri;
        let Some(text) = self.text(&uri) else { return Ok(None) };
        let (a, externals, _) = self.analysis(&uri, &text);
        let pos = offset(&text, p.text_document_position_params.position);
        let Some((name, def)) = a.at(pos) else { return Ok(None) };
        let value = match def {
            Some(d) => hover_text(d),
            None => match externals.into_iter().find(|e| e.def.name == name) {
                Some(e) => hover_text(&e.def),
                None => match self.builtins.get(name) {
                    Some(desc) => format!("```text\n{desc}\n```"),
                    None => return Ok(None),
                },
            },
        };
        Ok(Some(Hover { contents: HoverContents::Markup(MarkupContent { kind: MarkupKind::Markdown, value }), range: None }))
    }

    async fn goto_definition(&self, p: GotoDefinitionParams) -> Result<Option<GotoDefinitionResponse>> {
        let uri = p.text_document_position_params.text_document.uri;
        let Some(text) = self.text(&uri) else { return Ok(None) };
        let (a, externals, _) = self.analysis(&uri, &text);
        let pos = offset(&text, p.text_document_position_params.position);
        let Some((name, def)) = a.at(pos) else { return Ok(None) };
        Ok(match def {
            Some(d) => Some(GotoDefinitionResponse::Scalar(Location { uri, range: range(&text, d.span) })),
            None => externals
                .into_iter()
                .find(|e| e.def.name == name)
                .map(|e| GotoDefinitionResponse::Scalar(Location { uri: e.uri, range: range(&e.text, e.def.span) })),
        })
    }

    async fn completion(&self, p: CompletionParams) -> Result<Option<CompletionResponse>> {
        let uri = p.text_document_position.text_document.uri;
        let Some(text) = self.text(&uri) else { return Ok(None) };
        let (a, externals, _) = self.analysis(&uri, &text);
        let pos = offset(&text, p.text_document_position.position);
        let mut items: Vec<CompletionItem> = a
            .visible_at(pos)
            .map(|d| CompletionItem {
                label: d.name.clone(),
                kind: Some(completion_kind(d.kind)),
                detail: d.signature.clone(),
                ..CompletionItem::default()
            })
            .collect();
        items.extend(externals.into_iter().map(|e| CompletionItem {
            label: e.def.name.clone(),
            kind: Some(completion_kind(e.def.kind)),
            detail: e.def.signature.clone(),
            ..CompletionItem::default()
        }));
        items.extend(self.builtins.iter().map(|(name, desc)| CompletionItem {
            label: name.clone(),
            kind: Some(CompletionItemKind::FUNCTION),
            detail: desc.lines().next().map(str::to_string),
            ..CompletionItem::default()
        }));
        let mut seen = HashSet::new();
        items.retain(|i| seen.insert(i.label.clone()));
        Ok(Some(CompletionResponse::Array(items)))
    }

    async fn document_symbol(&self, p: DocumentSymbolParams) -> Result<Option<DocumentSymbolResponse>> {
        let uri = p.text_document.uri;
        let Some(text) = self.text(&uri) else { return Ok(None) };
        // Its imports matter only if it uses a macro that may define names.
        let mut a = analyze(&text, &self.macros());
        if a.may_define(&HashSet::new(), |h| self.is_builtin(h)) {
            a = self.analysis(&uri, &text).0;
        }
        #[allow(deprecated)]
        let symbols = a
            .top_level()
            .map(|d| SymbolInformation {
                name: d.name.clone(),
                kind: match d.kind {
                    DefKind::Function | DefKind::Generic => SymbolKind::FUNCTION,
                    DefKind::Macro => SymbolKind::KEY,
                    DefKind::Record => SymbolKind::STRUCT,
                    _ => SymbolKind::VARIABLE,
                },
                tags: None,
                deprecated: None,
                location: Location { uri: uri.clone(), range: range(&text, d.span) },
                container_name: None,
            })
            .collect();
        Ok(Some(DocumentSymbolResponse::Flat(symbols)))
    }
}

/// Names the hosts add to the plain language. Generated and checked by
/// `techne-editor/tests/runtime_catalog.rs`, not by running host code in
/// the language server.
#[derive(serde::Deserialize)]
struct Catalog {
    bindings: HashMap<String, Binding>,
    root_names: HashSet<String>,
}

#[derive(serde::Deserialize)]
struct Binding {
    description: String,
    is_macro: bool,
    /// Its `define-syntax-shape` form, if its file has one.
    #[serde(default, deserialize_with = "shape_from_text")]
    shape: Option<Arc<Shape>>,
}

fn shape_from_text<'de, D: serde::Deserializer<'de>>(text: D) -> std::result::Result<Option<Arc<Shape>>, D::Error> {
    let text = <String as serde::Deserialize>::deserialize(text)?;
    declared_shape(&text).map(Some).map_err(serde::de::Error::custom)
}

fn read_catalog(path: &Path) -> std::result::Result<Catalog, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("cannot read runtime catalog {}: {e}", path.display()))?;
    let mut catalog: Catalog = serde_json::from_str(&text).map_err(|e| format!("invalid runtime catalog {}: {e}", path.display()))?;
    let lisp = path
        .parent()
        .unwrap_or(Path::new("."))
        .canonicalize()
        .map_err(|e| format!("cannot locate runtime catalog {}: {e}", path.display()))?;
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap();
    for binding in catalog.bindings.values_mut() {
        binding.description =
            binding.description.replace("@lisp@", &lisp.display().to_string()).replace("@source@", &source.display().to_string());
    }
    Ok(catalog)
}

/// Descriptions of everything the root and user modules define, from a VM.
fn builtin_descriptions(vm: &mut techne_vm::vm::Vm) -> HashMap<String, String> {
    let user = techne_vm::vm::USER_MODULE;
    vm.global_names(user)
        .into_iter()
        .map(|name| {
            let desc = vm.describe_binding(user, &name);
            (name.to_string(), desc)
        })
        .collect()
}

/// Serve the language server protocol on stdin/stdout until the client
/// exits: `techne lsp`.
pub fn main() -> std::process::ExitCode {
    let catalog = match read_catalog(&techne_vm::library::lisp_dir().join("runtime-catalog.json")) {
        Ok(catalog) => catalog,
        Err(e) => {
            eprintln!("techne-lsp: {e}");
            return std::process::ExitCode::FAILURE;
        }
    };
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().expect("a tokio runtime");
    runtime.block_on(serve(catalog));
    std::process::ExitCode::SUCCESS
}

async fn serve(catalog: Catalog) {
    let mut vm = techne_vm::vm::Vm::new();
    let mut builtins = builtin_descriptions(&mut vm);
    let mut runtime_names: HashSet<String> = vm.root_names().iter().map(|n| n.to_string()).collect();
    drop(vm);
    // The hosts' macros: the analysis does not report names inside uses of
    // one without a shape. The plain language's are understood by the
    // analysis, or checked as calls.
    let mut builtin_macros = Macros::new();
    for (name, binding) in catalog.bindings {
        if binding.is_macro {
            builtin_macros.insert(name.clone(), binding.shape);
        }
        builtins.insert(name, binding.description);
    }
    runtime_names.extend(catalog.root_names);
    let (service, socket) = LspService::new(|client| Backend {
        client,
        docs: Mutex::new(HashMap::new()),
        workspace_roots: Mutex::new(Vec::new()),
        builtins: builtins.clone(),
        builtin_macros: builtin_macros.clone(),
        runtime_names: runtime_names.clone(),
    });
    Server::new(tokio::io::stdin(), tokio::io::stdout(), socket).serve(service).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    /// An offset within a character is its start, never a slice through it.
    #[test]
    fn positions_within_characters() {
        let text = "(\né)";
        assert_eq!(position(text, 3), Position { line: 1, character: 0 });
        assert_eq!(position(text, 4), Position { line: 1, character: 1 });
        assert_eq!(position(text, 99), Position { line: 1, character: 2 });
    }
}
