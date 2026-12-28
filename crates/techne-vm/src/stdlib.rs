//! Natives beyond the core: records, conditions, control, ports, strings,
//! hash-table views and system access.

use crate::{
    builtins::{Bulk, error_object_parts, list_values, range_args, repr, str_arg, type_error},
    heap::{self, Kind, field, header, is_kind, len_of, set_field, str_bytes},
    reader::{self, symbol_name},
    value::Value,
    vm::{
        Capability, Error, SpecialObj, Vm,
        meter::{LONG, Meter},
    },
};

type R = Result<Value, Error>;

static COMMAND_LINE: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();

/// Have `(command-line)` return ARGS rather than the process's arguments
/// after its name: a command run as `techne SUBCOMMAND ARGS...` gives its
/// own. Only the first call counts.
pub fn set_command_line(args: Vec<String>) {
    let _ = COMMAND_LINE.set(args);
}

fn arg(vm: &Vm, args: usize, i: usize) -> Value {
    vm.regs[args + i]
}

fn args_vec(vm: &Vm, args: usize, n: usize) -> Vec<Value> {
    vm.regs[args..args + n].to_vec()
}

fn string(vm: &Vm, v: Value, who: &str) -> Result<String, Error> {
    str_arg(vm, v, who).map(str::to_owned)
}

/// Validate one canonical package name component (`[a-z0-9][a-z0-9_-]*`).
fn valid_package_component(s: &str) -> bool {
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    (first.is_ascii_lowercase() || first.is_ascii_digit())
        && bytes.all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
}

/// Parse and validate a 2-part `(owner pkg)` package prefix of symbols or strings.
fn package_prefix(vm: &Vm, v: Value, who: &str) -> Result<(String, String), Error> {
    let part = |v: Value| {
        if v.is_symbol() { Ok(crate::reader::symbol_name(v.as_symbol()).to_string()) } else { string(vm, v, who) }
    };
    let items = crate::builtins::list_values(v).ok_or_else(|| Error::new(format!("{who}: expected a 2-part (owner pkg) name")))?;
    if items.len() != 2 {
        return Err(Error::new(format!("{who}: expected a 2-part (owner pkg) name")));
    }
    let (owner, pkg) = (part(items[0])?, part(items[1])?);
    if !valid_package_component(&owner) || !valid_package_component(&pkg) {
        return Err(Error::new(format!("{who}: invalid (owner pkg) component: ({owner} {pkg})")));
    }
    if matches!(owner.as_str(), "scheme" | "srfi") {
        return Err(Error::new(format!("{who}: reserved package owner: {owner}")));
    }
    Ok((owner, pkg))
}

/// `repr` with an optional byte bound. Bounded runtime inspection cannot
/// use `write` followed by substring: that first walks and copies the
/// whole graph. No Scheme printer is called, and no cycle-label prepass
/// runs; cycles, like large values, end at the bound.
fn repr_string(vm: &mut Vm, args: usize, n: usize) -> R {
    let text = if n == 1 {
        vm.printed(|vm| vm.regs[args], true, crate::builtins::Sharing::Cycles)?
    } else {
        let limit = match arg(vm, args, 1) {
            v if v.is_int() && (3..=4096).contains(&v.as_int()) => v.as_int() as usize,
            _ => return Err(Error::new("repr: limit must be an exact integer from 3 to 4096 bytes")),
        };
        vm.admit_items(limit, 8, 256)?;
        let mut text = String::new();
        if !crate::builtins::print_within(&mut text, arg(vm, args, 0), true, crate::builtins::Sharing::None, limit) {
            text.truncate(text.floor_char_boundary(limit - 3));
            text.push_str("...");
        }
        text
    };
    Ok(vm.make_string_raw(&text))
}

// ----- documentation -----

/// `(binding-description name [module])`: what NAME denotes in MODULE (the
/// current one by default), an alist of `kind`, `signature`, `params`
/// (strings, as written), `doc` and `location` (file line column), all but
/// the first when known; #f if it is unbound.
fn binding_module(vm: &mut Vm, args: usize, _: usize) -> R {
    let name = arg(vm, args, 0);
    if !name.is_symbol() {
        return Err(type_error("binding-module", "symbol", name));
    }
    let here = module_arg(vm, arg(vm, args, 1), "binding-module")?;
    Ok(match vm.binding_module_raw(here, name.as_symbol()) {
        Some(m) => {
            let name = vm.module_name(m);
            vm.make_string_raw(&name)
        }
        None => Value::FALSE,
    })
}

fn defined_names(vm: &mut Vm, args: usize, _: usize) -> R {
    let here = module_arg(vm, arg(vm, args, 0), "defined-names")?;
    let raw = vm.defined_names_raw(here);
    let mut mod_strs = rustc_hash::FxHashMap::default();
    let mut kind_syms = rustc_hash::FxHashMap::default();
    let mut rows: Vec<(u32, u32, Value)> = Vec::with_capacity(raw.len());
    for (s, m, kind) in raw {
        mod_strs.entry(m).or_insert_with(|| {
            let name = vm.module_name(m);
            let v = vm.make_string_raw(&name);
            vm.root(v)
        });
        let ksym = *kind_syms.entry(kind).or_insert_with(|| Value::symbol(reader::intern(kind)));
        rows.push((s, m, ksym));
    }
    let mut b = Bulk::list(vm, rows.len() * 4)?;
    let mut list = Value::NIL;
    for &(s, m, ksym) in rows.iter().rev() {
        let tail = b.pair(vm, ksym, Value::NIL);
        let tail = b.pair(vm, mod_strs[&m].get(), tail);
        let entry = b.pair(vm, Value::symbol(s), tail);
        list = b.pair(vm, entry, list);
    }
    Ok(list)
}

fn binding_description(vm: &mut Vm, args: usize, n: usize) -> R {
    use reader::Sexp;
    let name = arg(vm, args, 0);
    if !name.is_symbol() {
        return Err(type_error("binding-description", "symbol", name));
    }
    let module = if n > 1 { module_arg(vm, arg(vm, args, 1), "binding-description")? } else { vm.current_module() };
    let d = vm.describe_name_raw(module, name.as_symbol());
    if d.kind == "unbound" {
        return Ok(Value::FALSE);
    }
    let entry = |key: &str, value: Sexp| Sexp::List(vec![Sexp::Sym(reader::intern(key))], Some(Box::new(value)), reader::NO_POS);
    let mut fields = vec![entry("kind", Sexp::Sym(reader::intern(d.kind)))];
    if let Some(sig) = d.signature() {
        fields.push(entry("signature", Sexp::Str(sig.into())));
    }
    if let (Some(params), false) = (&d.params, d.kind == "special form") {
        fields.push(entry("params", Sexp::list_of(params.iter().map(|p| Sexp::Str(p.clone())).collect())));
    }
    if let Some(doc) = &d.doc {
        fields.push(entry("doc", Sexp::Str(doc.clone())));
    }
    if let Some(file) = &d.file {
        let location = Sexp::list_of(vec![Sexp::Str(file.clone()), Sexp::Int(d.line as i64), Sexp::Int(d.column as i64)]);
        fields.push(entry("location", location));
    }
    Ok(vm.constant(&Sexp::list_of(fields)))
}

/// `(docstring-problems doc subject params)`: what DOC breaks of the
/// docstring convention (`crate::doc`), as sentences. SUBJECT is
/// `procedure`, `command` or `other`; PARAMS the parameters as written.
fn docstring_problems(vm: &mut Vm, args: usize, _: usize) -> R {
    let doc = string(vm, arg(vm, args, 0), "docstring-problems")?;
    let subject = arg(vm, args, 1);
    let subject = match &*if subject.is_symbol() { symbol_name(subject.as_symbol()) } else { "other".into() } {
        "procedure" => crate::doc::Subject::Procedure,
        "command" => crate::doc::Subject::Command,
        _ => crate::doc::Subject::Other,
    };
    let params = list_values(arg(vm, args, 2)).ok_or_else(|| type_error("docstring-problems", "list", arg(vm, args, 2)))?;
    let params = params.into_iter().map(|p| string(vm, p, "docstring-problems")).collect::<Result<Vec<_>, _>>()?;
    let problems: Vec<reader::Sexp> =
        crate::doc::problems(&doc, subject, &crate::doc::param_names(&params)).into_iter().map(|p| reader::Sexp::Str(p.into())).collect();
    Ok(vm.constant(&reader::Sexp::list_of(problems)))
}

// ----- records -----

/// `(%make-rtd name fields [applicable-field])`. Calling a record whose type
/// has an applicable field calls the procedure stored in that field.
fn make_rtd(vm: &mut Vm, args: usize, n: usize) -> R {
    let name = arg(vm, args, 0);
    if !name.is_symbol() {
        return Err(type_error("%make-rtd", "symbol", name));
    }
    let fields = list_values(arg(vm, args, 1)).ok_or_else(|| type_error("%make-rtd", "proper list", arg(vm, args, 1)))?;
    if let Some(&field) = fields.iter().find(|f| !f.is_symbol()) {
        return Err(type_error("%make-rtd", "field symbol", field));
    }
    if n > 2 {
        let index = arg(vm, args, 2);
        if index != Value::FALSE && (!index.is_int() || index.as_int() < 0 || index.as_int() as usize >= fields.len()) {
            return Err(Error::new("%make-rtd: applicable field is not a field index or #f"));
        }
    }
    // Own the schema: mutating the caller's list must not change the type.
    let names = reader::Sexp::list_of(fields.iter().map(|f| reader::Sexp::Sym(f.as_symbol())).collect());
    let names = vm.constant(&names);
    vm.scratch.push(names);
    let id = vm.fresh_id();
    let p = vm.alloc(5);
    unsafe {
        *p = header(Kind::Rtd, 4, 0);
        set_field(p, 0, arg(vm, args, 0));
        set_field(p, 1, vm.scratch.pop().expect("rooted field names"));
        set_field(p, 2, Value::int_unchecked(id));
        set_field(p, 3, if n > 2 { arg(vm, args, 2) } else { Value::FALSE });
    }
    Ok(Value::ptr(p))
}

fn record(vm: &mut Vm, args: usize, n: usize) -> R {
    let rtd = arg(vm, args, 0);
    if !is_kind(rtd, Kind::Rtd) {
        return Err(type_error("%record", "record type", rtd));
    }
    let count = list_values(unsafe { field(rtd.as_ptr(), 1) }).expect("validated field names").len();
    if n - 1 != count {
        return Err(Error::new(format!("%record: expected {count} fields, got {}", n - 1)));
    }
    let fields = vm.regs[args + 1..args + n].to_vec();
    Ok(vm.make_record(rtd, &fields))
}

fn record_check(v: Value, rtd: Value) -> bool {
    is_kind(rtd, Kind::Rtd) && is_kind(v, Kind::Record) && unsafe { field(v.as_ptr(), 0) } == rtd
}

fn record_type_error(v: Value, rtd: Value) -> Error {
    if !is_kind(rtd, Kind::Rtd) {
        return type_error("record accessor", "record type", rtd);
    }
    let name = symbol_name(unsafe { field(rtd.as_ptr(), 0) }.as_symbol());
    type_error("record accessor", &name, v)
}

fn record_index(v: Value, rtd: Value, i: Value) -> Result<usize, Error> {
    if !record_check(v, rtd) {
        return Err(record_type_error(v, rtd));
    }
    let count = unsafe { len_of(v.as_ptr()) }.saturating_sub(1);
    if !i.is_int() || i.as_int() < 0 || i.as_int() as usize >= count {
        return Err(Error::new("record accessor: field index out of range"));
    }
    Ok(1 + i.as_int() as usize)
}

fn record_p(vm: &mut Vm, args: usize, _: usize) -> R {
    Ok(Value::bool(record_check(arg(vm, args, 0), arg(vm, args, 1))))
}

fn record_ref(vm: &mut Vm, args: usize, _: usize) -> R {
    let (v, rtd, i) = (arg(vm, args, 0), arg(vm, args, 1), arg(vm, args, 2));
    let index = record_index(v, rtd, i)?;
    Ok(unsafe { field(v.as_ptr(), index) })
}

fn record_set(vm: &mut Vm, args: usize, _: usize) -> R {
    let (v, rtd, i, x) = (arg(vm, args, 0), arg(vm, args, 1), arg(vm, args, 2), arg(vm, args, 3));
    let index = record_index(v, rtd, i)?;
    unsafe { set_field(v.as_ptr(), index, x) };
    vm.write_barrier(v.as_ptr(), x);
    Ok(Value::VOID)
}

// ----- conditions and control -----

fn raise(vm: &mut Vm, args: usize, _: usize) -> R {
    let v = arg(vm, args, 0);
    Err(vm.raise_error_raw(v))
}

fn error_object_message(vm: &mut Vm, args: usize, _: usize) -> R {
    let v = arg(vm, args, 0);
    error_object_parts(vm, v).map(|(m, _)| m).ok_or_else(|| type_error("error-object-message", "error object", v))
}

fn error_object_irritants(vm: &mut Vm, args: usize, _: usize) -> R {
    let v = arg(vm, args, 0);
    error_object_parts(vm, v).map(|(_, i)| i).ok_or_else(|| type_error("error-object-irritants", "error object", v))
}

fn values(vm: &mut Vm, args: usize, n: usize) -> R {
    if n == 1 {
        return Ok(arg(vm, args, 0));
    }
    let vals = args_vec(vm, args, n);
    let rtd = vm.special(SpecialObj::ValuesRtd);
    Ok(vm.make_record(rtd, &vals))
}

fn apply(vm: &mut Vm, args: usize, n: usize) -> R {
    let f = arg(vm, args, 0);
    let mut vals = vm.regs[args + 1..args + n - 1].to_vec();
    let last = arg(vm, args, n - 1);
    vals.extend(list_values(last).ok_or_else(|| type_error("apply", "list", last))?);
    Err(vm.native_tail_call(f, &vals))
}

/// `(eval datum [module])`: in the named module, or the current one.
/// The forms (`Vm::read_forms`) `v` is.
fn forms_arg(vm: &Vm, v: Value, who: &str) -> Result<std::rc::Rc<crate::vm::Forms>, Error> {
    vm.foreign_raw(v).and_then(|(f, _)| f.clone().downcast::<crate::vm::Forms>().ok()).ok_or_else(|| type_error(who, "forms", v))
}

/// `(%compile-expression expression module)`: EXPRESSION, a datum,
/// compiled in MODULE (the current one if #f) as a procedure of no
/// arguments (`eval`).
fn compile_expression(vm: &mut Vm, args: usize, n: usize) -> R {
    vm.clear_dead_registers(args + n);
    let meter = Meter::new(vm);
    let datum = value_to_sexp_metered(arg(vm, args, 0), &meter).map_err(|e| meter.error(vm).unwrap_or(e))?;
    let module = match arg(vm, args, 1) {
        m if m == Value::FALSE => vm.current_module(),
        m => module_arg(vm, m, "eval")?,
    };
    vm.compile_expression(module, &datum)
}

/// A module named by a string (`root`, `user` or a file path; see `Vm::find_module`).
fn module_arg(vm: &mut Vm, v: Value, who: &str) -> Result<u32, Error> {
    let name = string(vm, v, who)?;
    vm.find_module_raw(&name)
}

/// The module of what is evaluated: of the forms of a file, of the procedure
/// `eval` compiled (the very one, whatever its name means by now), or named.
fn evaluated_module(vm: &mut Vm, v: Value, who: &str) -> Result<u32, Error> {
    if vm.foreign_raw(v).is_some() {
        return Ok(Vm::forms_module(&*forms_arg(vm, v, who)?));
    }
    if is_kind(v, Kind::Closure) {
        return vm.evaluated_in(v).ok_or_else(|| Error::new(format!("{who}: not what eval compiled")));
    }
    module_arg(vm, v, who)
}

/// `value_to_sexp` for `eval`, metered: data shared many times converts
/// to far more syntax than it holds.
fn value_to_sexp_metered(v: Value, meter: &Meter) -> Result<reader::Sexp, Error> {
    datum(v, 0, &mut rustc_hash::FxHashSet::default(), Some(meter))
}

fn datum(v: Value, depth: usize, active: &mut rustc_hash::FxHashSet<Value>, meter: Option<&Meter>) -> Result<reader::Sexp, Error> {
    use reader::Sexp;
    if let Some(m) = meter {
        m.step().map_err(Error::new)?;
        if (is_kind(v, Kind::String) || is_kind(v, Kind::Bytevector)) && unsafe { str_bytes(v.as_ptr()) }.len() >= LONG {
            m.look().map_err(Error::new)?;
        }
    }
    if depth >= 256 {
        return Err(Error::new("eval: datum is too deeply nested"));
    }
    if v.is_int() {
        return Ok(Sexp::Int(v.as_int()));
    }
    if v.is_float() {
        return Ok(Sexp::Float(v.as_float()));
    }
    if is_kind(v, Kind::BigInt) {
        return Ok(match crate::num::heap_int(v) {
            crate::num::N::I(i) => Sexp::Int(i),
            crate::num::N::B(b) => Sexp::BigInt(std::rc::Rc::new(b)),
            crate::num::N::R(_) | crate::num::N::F(_) | crate::num::N::C(_) => unreachable!(),
        });
    }
    if is_kind(v, Kind::Ratio) || is_kind(v, Kind::Complex) {
        return Ok(reader::number(crate::num::num(v, "eval")?));
    }
    if v.is_char() {
        return Ok(Sexp::Char(v.as_char()));
    }
    if v.is_symbol() {
        return Ok(Sexp::Sym(v.as_symbol()));
    }
    if v == Value::TRUE || v == Value::FALSE {
        return Ok(Sexp::Bool(v.is_truthy()));
    }
    if v == Value::NIL {
        return Ok(Sexp::list_of(vec![]));
    }
    if is_kind(v, Kind::String) {
        return Ok(Sexp::Str(String::from_utf8_lossy(unsafe { str_bytes(v.as_ptr()) }).as_ref().into()));
    }
    if is_kind(v, Kind::Bytevector) {
        return Ok(Sexp::Bytes(unsafe { str_bytes(v.as_ptr()) }.into()));
    }
    if is_kind(v, Kind::Pair) {
        let mut items = Vec::new();
        let mut l = v;
        let mut spine = Vec::new();
        let result = (|| {
            while is_kind(l, Kind::Pair) {
                if !active.insert(l) {
                    return Err(Error::new("eval: circular datum"));
                }
                spine.push(l);
                items.push(datum(unsafe { field(l.as_ptr(), 0) }, depth + 1, active, meter)?);
                l = unsafe { field(l.as_ptr(), 1) };
            }
            let tail = if l == Value::NIL { None } else { Some(Box::new(datum(l, depth + 1, active, meter)?)) };
            Ok(Sexp::List(items, tail, reader::NO_POS))
        })();
        for pair in spine {
            active.remove(&pair);
        }
        return result;
    }
    if is_kind(v, Kind::Vector) {
        if !active.insert(v) {
            return Err(Error::new("eval: circular datum"));
        }
        let items: Result<Vec<_>, Error> =
            (0..unsafe { len_of(v.as_ptr()) }).map(|i| datum(unsafe { field(v.as_ptr(), i) }, depth + 1, active, meter)).collect();
        active.remove(&v);
        return items.map(Sexp::Vector);
    }
    if is_kind(v, Kind::Dict) || is_kind(v, Kind::Set) {
        if !active.insert(v) {
            return Err(Error::new("eval: circular datum"));
        }
        let items: Result<Vec<_>, Error> = crate::dict::entries(v).into_iter().map(|x| datum(x, depth + 1, active, meter)).collect();
        active.remove(&v);
        return items.map(if is_kind(v, Kind::Dict) { Sexp::Dict } else { Sexp::Set });
    }
    Err(type_error("eval", "datum", v))
}

// ----- types and dispatch -----

const BUILTIN_TYPES: &[&str] = &[
    "t",
    "number",
    "integer",
    "ratio",
    "float",
    "complex",
    "string",
    "symbol",
    "keyword",
    "char",
    "list",
    "pair",
    "null",
    "vector",
    "bytevector",
    "procedure",
    "boolean",
    "hash-table",
    "dict",
    "set",
    "record",
    "void",
    "eof",
    "foreign",
];

/// Dispatch key of a value: the record type id for records, otherwise a type symbol.
fn type_key(vm: &Vm, v: Value) -> Value {
    let name = if v.is_int() || is_kind(v, Kind::BigInt) {
        "integer"
    } else if is_kind(v, Kind::Ratio) {
        "ratio"
    } else if is_kind(v, Kind::Complex) {
        "complex"
    } else if v.is_float() {
        "float"
    } else if v.is_symbol() {
        "symbol"
    } else if v.is_keyword() {
        "keyword"
    } else if v.is_char() {
        "char"
    } else if v == Value::NIL {
        "null"
    } else if v == Value::TRUE || v == Value::FALSE {
        "boolean"
    } else if v == Value::EOF {
        "eof"
    } else if v.is_cursor() {
        "string-cursor"
    } else if v.is_native() || is_kind(v, Kind::Closure) {
        "procedure"
    } else if is_kind(v, Kind::Record) {
        return unsafe { field(field(v.as_ptr(), 0).as_ptr(), 2) };
    } else if is_kind(v, Kind::Pair) {
        "pair"
    } else if is_kind(v, Kind::String) {
        "string"
    } else if is_kind(v, Kind::Vector) {
        "vector"
    } else if is_kind(v, Kind::Bytevector) {
        "bytevector"
    } else if is_kind(v, Kind::Table) {
        "hash-table"
    } else if is_kind(v, Kind::Dict) {
        "dict"
    } else if is_kind(v, Kind::Set) {
        "set"
    } else if let Some((_, type_name)) = vm.foreign_raw(v) {
        return Value::symbol(vm.foreign_type_names.get(type_name).copied().unwrap_or_else(|| reader::intern("foreign")));
    } else {
        "void"
    };
    Value::symbol(reader::intern(name))
}

/// The next more general dispatch key, or `#f` after `t`.
fn type_parent(vm: &Vm, key: Value) -> Value {
    if key.is_int() {
        return Value::symbol(reader::intern("record"));
    }
    if !key.is_symbol() {
        return Value::FALSE;
    }
    let name = symbol_name(key.as_symbol());
    let parent = match &*name {
        "t" => return Value::FALSE,
        "integer" | "ratio" | "float" | "complex" => "number",
        "pair" | "null" => "list",
        _ if vm.foreign_type_names.values().any(|s| *s == key.as_symbol()) => "foreign",
        _ => "t",
    };
    Value::symbol(reader::intern(parent))
}

/// A builtin or foreign type name, or false when Scheme must evaluate it.
fn builtin_type(vm: &mut Vm, args: usize, _: usize) -> R {
    let name = arg(vm, args, 0);
    if !name.is_symbol() {
        return Err(type_error("%type-designator", "symbol", name));
    }
    let sym = name.as_symbol();
    Ok(if BUILTIN_TYPES.contains(&&*symbol_name(sym)) || vm.foreign_type_names.values().any(|s| *s == sym) { name } else { Value::FALSE })
}

fn record_type_key(vm: &mut Vm, args: usize, _: usize) -> R {
    let rtd = arg(vm, args, 0);
    if is_kind(rtd, Kind::Rtd) {
        Ok(unsafe { field(rtd.as_ptr(), 2) })
    } else {
        Err(Error::new(format!("unknown type {}", repr(arg(vm, args, 1)))))
    }
}

/// Readable type name: a type symbol, or the record type's name.
fn type_of(vm: &mut Vm, args: usize, _: usize) -> R {
    let v = arg(vm, args, 0);
    if is_kind(v, Kind::Record) {
        return Ok(unsafe { field(field(v.as_ptr(), 0).as_ptr(), 0) });
    }
    Ok(type_key(vm, v))
}

// ----- keyword and optional arguments -----

/// `(%parse-args rest nopt keywords name has-rest)`: a vector with the optional
/// positional values, then the keyword values (`#<unset>` when absent), then
/// (with `has-rest`) a list of the remaining positional arguments.
fn parse_args(vm: &mut Vm, args: usize, _: usize) -> R {
    let rest = list_values(arg(vm, args, 0)).ok_or_else(|| Error::new("internal: bad argument list"))?;
    let nopt = arg(vm, args, 1).as_int() as usize;
    let keywords = list_values(arg(vm, args, 2)).unwrap_or_default();
    let name = repr(arg(vm, args, 3));
    let has_rest = arg(vm, args, 4).is_truthy();
    let mut out = vec![Value::UNSET; nopt + keywords.len()];
    let mut extra = Vec::new();
    let mut positional = 0;
    let mut surplus = Vec::new();
    let mut i = 0;
    while i < rest.len() {
        let x = rest[i];
        if x.is_keyword() {
            // Naming the ones it takes saves a guess, or a look at its help.
            let k = keywords.iter().position(|k| *k == x).ok_or_else(|| {
                let takes =
                    if keywords.is_empty() { "none".to_string() } else { keywords.iter().map(|k| repr(*k)).collect::<Vec<_>>().join(" ") };
                Error::new(format!("{name}: unknown keyword argument {}; it takes {takes}", repr(x)))
            })?;
            let v = rest.get(i + 1).ok_or_else(|| Error::new(format!("{name}: missing value for keyword {}", repr(x))))?;
            out[nopt + k] = *v;
            i += 2;
            continue;
        }
        if positional < nopt {
            out[positional] = x;
            positional += 1;
        } else if has_rest {
            extra.push(x);
        } else {
            surplus.push(x);
        }
        i += 1;
    }
    if !surplus.is_empty() {
        // The usual cause: a keyword argument written before a positional
        // one, which then took the keyword for its value.
        // One budget for them all: a value's shared parts can print far
        // more text than it holds.
        let mut values = String::new();
        for v in &surplus {
            if !values.is_empty() {
                values.push(' ');
            }
            if values.len() >= 200 || !crate::builtins::print_within(&mut values, *v, true, crate::builtins::Sharing::None, 200) {
                values.push('…');
                break;
            }
        }
        return Err(Error::new(format!(
            "{name}: too many arguments, {} more than it takes: {values}; keyword arguments go after the positional ones",
            surplus.len()
        )));
    }
    // Root the collected values: building the rest list may move them.
    let mark = vm.scratch.len();
    vm.scratch.extend_from_slice(&out);
    if has_rest {
        let list = vm.make_list_raw(&extra);
        vm.scratch.push(list);
    }
    let items = vm.scratch[mark..].to_vec();
    let v = vm.make_vector_raw(&items);
    vm.scratch.truncate(mark);
    Ok(v)
}

/// The `kind` of an error object (`file`, `read`, `violation`), if it has
/// one.
pub(crate) fn error_kind(vm: &Vm, v: Value) -> Option<&'static str> {
    error_object_parts(vm, v)?;
    let kind = unsafe { field(v.as_ptr(), 3) };
    kind.is_symbol().then(|| match &*symbol_name(kind.as_symbol()) {
        "file" => "file",
        "read" => "read",
        "violation" => "violation",
        _ => "other",
    })
}

// ----- ports -----

pub(crate) use crate::ports::write_out;

/// An output port handing what is written to it to `f`.
pub fn make_output_port(vm: &mut Vm, f: impl FnMut(&str) + 'static) -> Result<crate::api::Value, Error> {
    vm.host_try(|vm| {
        let v = crate::ports::make_output_port(vm, f)?;
        Ok(vm.export(v))
    })
}

// ----- strings -----

fn str_fn(vm: &mut Vm, args: usize, who: &str, f: impl Fn(&str) -> String) -> R {
    crate::builtins::admit_changed(vm, args, who)?;
    let s = string(vm, arg(vm, args, 0), who)?;
    let out = f(&s);
    Ok(vm.make_string_raw(&out))
}

fn string_split(vm: &mut Vm, args: usize, n: usize) -> R {
    // The text twice and the strings of the parts, and for each part a
    // `String`, a string's header and a pair.
    let parts = {
        let s = str_arg(vm, arg(vm, args, 0), "string-split")?;
        let sep = (n > 1).then(|| arg(vm, args, 1));
        let count = match sep {
            Some(c) if c.is_char() => s.matches(c.as_char()).count() + 1,
            Some(sep) => {
                let sep = str_arg(vm, sep, "string-split")?;
                if sep.is_empty() { s.chars().count() + 2 } else { s.matches(sep).count() + 1 }
            }
            None => s.split_whitespace().count(),
        };
        (s.len(), count)
    };
    vm.admit_items(parts.1, 72, 3 * parts.0)?;
    let s = string(vm, arg(vm, args, 0), "string-split")?;
    let parts: Vec<String> = if n > 1 {
        let sep = arg(vm, args, 1);
        let sep = if sep.is_char() { sep.as_char().to_string() } else { string(vm, sep, "string-split")? };
        s.split(sep.as_str()).map(str::to_owned).collect()
    } else {
        s.split_whitespace().map(str::to_owned).collect()
    };
    vm.convert_raw(parts)
}

fn string_join(vm: &mut Vm, args: usize, n: usize) -> R {
    // Before copying them: the parts may be one string many times. The
    // copies, the text joined and the string.
    let (count, text) = {
        let parts = arg(vm, args, 0);
        let items: Vec<Value> = if is_kind(parts, Kind::Vector) {
            (0..unsafe { len_of(parts.as_ptr()) }).map(|i| unsafe { field(parts.as_ptr(), i) }).collect()
        } else {
            list_values(parts).unwrap_or_default()
        };
        // Strings and symbols, as the conversion takes.
        let len = |v: Value| match v {
            v if is_kind(v, Kind::String) => unsafe { str_bytes(v.as_ptr()) }.len(),
            v if v.is_symbol() => crate::reader::symbol_name(v.as_symbol()).len(),
            _ => 0,
        };
        let text = items.iter().map(|&v| len(v)).sum::<usize>();
        (items.len(), text)
    };
    let sep = if n > 1 { str_arg(vm, arg(vm, args, 1), "string-join")?.len() } else { 1 };
    vm.admit_items(text.saturating_add(sep.saturating_mul(count)), 3, 32 * count)?;
    let parts: Vec<String> = vm.get_raw(arg(vm, args, 0))?;
    let sep = if n > 1 { string(vm, arg(vm, args, 1), "string-join")? } else { " ".into() };
    Ok(vm.make_string_raw(&parts.join(&sep)))
}

fn string_contains(vm: &mut Vm, args: usize, n: usize) -> R {
    let v = arg(vm, args, 0);
    str_arg(vm, v, "string-contains")?;
    str_arg(vm, arg(vm, args, 1), "string-contains")?;
    let len = vm.heap_access(|heap| heap.string_length(heap.register(args))).expect("checked string");
    let (start, end) = range_args(vm, args, n, 2, len, "string-contains")?;
    // A bounded search avoids Scheme allocating/scanning a suffix at every
    // delimiter in multi-megabyte input. Parsing policy remains in Scheme.
    let found = vm.heap_access(|heap| {
        let val = heap.register(args);
        let s = heap.as_str(val).expect("checked string");
        let sub = heap.as_str(heap.register(args + 1)).expect("checked string");
        let from = heap.string_offset(val, start).expect("checked character range");
        let to = heap.string_offset(val, end).expect("checked character range");
        let slice = &s[from..to];
        slice.find(sub).map(|i| if heap::is_ascii_string(v) { i } else { slice[..i].chars().count() })
    });
    Ok(found.map_or(Value::FALSE, |relative| Value::int_unchecked((start + relative) as i64)))
}

fn string_index(vm: &mut Vm, args: usize, _: usize) -> R {
    let s = str_arg(vm, arg(vm, args, 0), "string-index")?;
    let c = arg(vm, args, 1);
    if !c.is_char() {
        return Err(type_error("string-index", "char", c));
    }
    Ok(s.chars().position(|x| x == c.as_char()).map_or(Value::FALSE, |i| Value::int_unchecked(i as i64)))
}

fn string_replace(vm: &mut Vm, args: usize, _: usize) -> R {
    // What a replacement makes can be far larger than what it is given.
    let (len, out) = {
        let s = str_arg(vm, arg(vm, args, 0), "string-replace")?;
        let (from, to) = (str_arg(vm, arg(vm, args, 1), "string-replace")?, str_arg(vm, arg(vm, args, 2), "string-replace")?);
        let count = if from.is_empty() { s.chars().count() + 1 } else { s.matches(from).count() };
        (s.len(), (s.len() - count * from.len()).saturating_add(count.saturating_mul(to.len())))
    };
    vm.admit_items(out, 2, len + 64)?;
    let s = string(vm, arg(vm, args, 0), "string-replace")?;
    let from = string(vm, arg(vm, args, 1), "string-replace")?;
    let to = string(vm, arg(vm, args, 2), "string-replace")?;
    Ok(vm.make_string_raw(&s.replace(&from, &to)))
}

fn string_from_chars(vm: &mut Vm, args: usize, n: usize) -> R {
    let s = (0..n)
        .map(|i| {
            let c = arg(vm, args, i);
            if c.is_char() { Ok(c.as_char()) } else { Err(type_error("string", "char", c)) }
        })
        .collect::<Result<String, _>>()?;
    Ok(vm.make_string_raw(&s))
}

fn string_cmp(vm: &mut Vm, args: usize, n: usize, who: &str, ci: bool, ok: fn(std::cmp::Ordering) -> bool) -> R {
    if ci {
        // Two folded strings at a time, of up to three times their bytes.
        let longest = (0..n).map(|i| str_arg(vm, arg(vm, args, i), who).map(str::len)).try_fold(0, |m, l| l.map(|l| m.max(l)))?;
        vm.admit_items(longest, 6, 0)?;
    }
    let get = |i| -> Result<std::borrow::Cow<str>, Error> {
        let s = str_arg(vm, arg(vm, args, i), who)?;
        Ok(if ci { crate::builtins::fold_string(s).into() } else { s.into() })
    };
    for i in 1..n {
        if !ok(get(i - 1)?.cmp(&get(i)?)) {
            return Ok(Value::FALSE);
        }
    }
    Ok(Value::TRUE)
}

// ----- vectors and hash tables -----

fn vector_copy(vm: &mut Vm, args: usize, n: usize) -> R {
    let v = arg(vm, args, 0);
    if !is_kind(v, Kind::Vector) {
        return Err(type_error("vector-copy", "vector", v));
    }
    let len = unsafe { len_of(v.as_ptr()) };
    let start: usize = if n > 1 { vm.get_raw(arg(vm, args, 1))? } else { 0 };
    let end: usize = if n > 2 { vm.get_raw(arg(vm, args, 2))? } else { len };
    if start > end || end > len {
        return Err(Error::new(format!("vector-copy: bad range {start}..{end}")));
    }
    let p = Bulk::new(vm, 1 + end - start)?.take(vm, 1 + end - start);
    let v = arg(vm, args, 0).as_ptr();
    unsafe {
        let mut all_int = (*v & crate::heap::VECTOR_FIXNUM) != 0;
        for i in start..end {
            let x = field(v, i);
            all_int &= x.is_int();
            set_field(p, i - start, x);
        }
        *p = header(Kind::Vector, end - start, if all_int { crate::heap::VECTOR_FIXNUM } else { 0 });
    }
    Ok(Value::ptr(p))
}

fn table_entries(vm: &Vm, t: Value) -> Result<Vec<(Value, Value)>, Error> {
    let _ = vm;
    if !is_kind(t, Kind::Table) {
        return Err(type_error("hash table operation", "hash table", t));
    }
    let slots = unsafe { field(t.as_ptr(), 1).as_ptr() };
    Ok((0..unsafe { len_of(slots) } / 2)
        .filter_map(|i| {
            let k = unsafe { field(slots, 2 * i) };
            (k != Value::EMPTY && k != Value::UNDEFINED).then(|| (k, unsafe { field(slots, 2 * i + 1) }))
        })
        .collect())
}

/// Admit what listing the entries of the table at argument 0 takes, with
/// `per` bytes for each besides gathering them.
fn admit_entries(vm: &mut Vm, args: usize, per: usize) -> Result<(), Error> {
    let t = arg(vm, args, 0);
    if !is_kind(t, Kind::Table) {
        return Err(type_error("hash table operation", "hash table", t));
    }
    let slots = unsafe { len_of(field(t.as_ptr(), 1).as_ptr()) } / 2;
    vm.admit_items(slots, 16 + per, 0)
}

fn hash_keys(vm: &mut Vm, args: usize, _: usize) -> R {
    admit_entries(vm, args, 32)?;
    let keys: Vec<Value> = table_entries(vm, arg(vm, args, 0))?.into_iter().map(|(k, _)| k).collect();
    Ok(vm.make_list_raw(&keys))
}

fn hash_values(vm: &mut Vm, args: usize, _: usize) -> R {
    admit_entries(vm, args, 32)?;
    let vals: Vec<Value> = table_entries(vm, arg(vm, args, 0))?.into_iter().map(|(_, v)| v).collect();
    Ok(vm.make_list_raw(&vals))
}

fn hash_to_alist(vm: &mut Vm, args: usize, _: usize) -> R {
    admit_entries(vm, args, 64)?;
    let entries = table_entries(vm, arg(vm, args, 0))?;
    let mut b = Bulk::new(vm, 6 * entries.len())?;
    let t = arg(vm, args, 0);
    let entries = table_entries(vm, t)?; // re-read after allocating
    let mut acc = Value::NIL;
    for (k, v) in entries.into_iter().rev() {
        let entry = b.pair(vm, k, v);
        acc = b.pair(vm, entry, acc);
    }
    Ok(acc)
}

// ----- system -----

/// When `current-jiffy` counts from: the first use.
pub(crate) fn jiffy_epoch() -> std::time::Instant {
    thread_local!(static EPOCH: std::time::Instant = std::time::Instant::now());
    EPOCH.with(|e| *e)
}

/// The microseconds since the Unix epoch, to the clock's resolution, for
/// the native `who`.
fn now_micros(vm: &Vm, who: &str) -> Result<u64, Error> {
    vm.need(Capability::Clock, who)?;
    let us = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_micros() as u64);
    Ok(vm.coarsen(us))
}

fn file_to_string(vm: &mut Vm, args: usize, _: usize) -> R {
    let path = string(vm, arg(vm, args, 0), "file->string")?;
    vm.check_os_files("file->string")?;
    let text = vm.read_file_admitted(&path, 2)?;
    Ok(vm.make_string_raw(&text))
}

pub fn install(vm: &mut Vm) {
    crate::natives! { vm;
        "(%make-rtd name fields [applicable])" => make_rtd;
        "(%parse-args rest optional keywords name rest?)" => parse_args;
        "(%describe name)" => |vm: &mut Vm, a, _| {
            let v = arg(vm, a, 0);
            let s = if v.is_symbol() {
                vm.describe_binding_raw(vm.current_module(), v.as_symbol())
            } else {
                let name = vm.procedure_name_raw(v).unwrap_or_else(|| "value".into());
                vm.describe_value_raw(&name, v)
            };
            Ok(vm.make_string_raw(&s)) };
        /// Return the docstring of PROCEDURE, or #f if it has none.
        "(documentation procedure)" => |vm: &mut Vm, a, _| {
            let v = arg(vm, a, 0);
            Ok(match vm.documentation_raw(v) { Some(d) => vm.make_string_raw(&d), None => Value::FALSE }) };
        /// Return what NAME denotes in MODULE, the current one by default.
        /// The result is an alist of `kind`, and when known `signature`, `params`
        /// (strings, as written), `doc` and `location` (file line column); #f if
        /// NAME is unbound.
        "(binding-description name [module])" => binding_description;
        /// Return (name module kind) for every name a loaded module defines
        /// or MODULE sees, by name: MODULE where it sees the name, else the
        /// first module loaded that defines it, and the `kind`
        /// `binding-description` gives it there. Names starting with % are
        /// left out.
        "(defined-names module)" => defined_names;
        /// Return the module NAME denotes something in, seen from MODULE:
        /// MODULE if it sees NAME, else the first module loaded that defines
        /// it; #f if none does.
        "(binding-module name module)" => binding_module;
        /// Return what DOC breaks of the docstring convention, as sentences.
        /// SUBJECT is `procedure`, `command` or `other`; PARAMS are the
        /// parameters as written, which a procedure's docstring must name.
        "(docstring-problems doc subject params)" => docstring_problems;
        /// Return the commands DOC refers to as `\\[command]`, as symbols.
        "(docstring-key-references doc)" => |vm: &mut Vm, a, _| {
            let doc = string(vm, arg(vm, a, 0), "docstring-key-references")?;
            let names: Vec<Value> = crate::doc::key_references(&doc).into_iter().map(|n| Value::symbol(reader::intern(n))).collect();
            Ok(vm.make_list_raw(&names)) };
        /// Return the names MODULE provides, or #f if it has no `provide`.
        /// MODULE is named by a string: "root", "user" or a file's path.
        "(module-exports module)" => |vm: &mut Vm, a, _| {
            let m = module_arg(vm, arg(vm, a, 0), "module-exports")?;
            Ok(match vm.module_exports(m) {
                Some(names) => { let syms: Vec<Value> = names.iter().map(|n| Value::symbol(reader::intern(n))).collect(); vm.make_list_raw(&syms) }
                None => Value::FALSE,
            }) };
        /// Return the names of the modules loaded: "root", "user" and paths.
        "(loaded-modules)" => |vm: &mut Vm, _, _| {
            let names = vm.loaded_module_names();
            let rooted: Vec<_> = names.iter().map(|n| { let v = vm.make_string_raw(n); vm.root(v) }).collect();
            let values: Vec<Value> = rooted.iter().map(|r| r.get()).collect();
            Ok(vm.make_list_raw(&values)) };
        /// Return the names MODULE defines itself, sorted.
        /// MODULE is named by a string: "root", "user" or a file's path.
        "(module-definitions module)" => |vm: &mut Vm, a, _| {
            let m = module_arg(vm, arg(vm, a, 0), "module-definitions")?;
            let mut names = vm.module_definitions(m);
            names.sort();
            let syms: Vec<Value> = names.iter().map(|n| Value::symbol(reader::intern(n))).collect();
            Ok(vm.make_list_raw(&syms)) };
        "(%type-key obj)" => |vm: &mut Vm, a, _| Ok(type_key(vm, arg(vm, a, 0)));
        "(%type-parent type)" => |vm: &mut Vm, a, _| Ok(type_parent(vm, arg(vm, a, 0)));
        "(%builtin-type name)" => builtin_type;
        "(%record-type-key descriptor name)" => record_type_key;
        /// Return the type of OBJ: a record's type, else a symbol naming it.
        "(type-of obj)" => type_of;
        "(%unset? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(arg(vm, a, 0) == Value::UNSET));
        "(%missing-keyword name keyword)" => |vm: &mut Vm, a, _| Err(Error::new(format!("{}: missing required keyword argument {}", repr(arg(vm, a, 0)), repr(arg(vm, a, 1)))));
        "(%match-error obj)" => |vm: &mut Vm, a, _| { let v = arg(vm, a, 0); let obj = vm.make_error_object_raw("match: no clause matches", &[v]); Err(vm.raise_error_raw(obj)) };
        /// Return #t if OBJ is a keyword, such as #:key.
        "(keyword? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(arg(vm, a, 0).is_keyword()));
        /// Return the name of KEYWORD, without #:.
        "(keyword->string keyword)" => |vm: &mut Vm, a, _| { let k = arg(vm, a, 0); if !k.is_keyword() { return Err(type_error("keyword->string", "keyword", k)) } let s = symbol_name(k.as_keyword()); Ok(vm.make_string_raw(&s)) };
        /// Return the keyword named STRING.
        "(string->keyword string)" => |vm: &mut Vm, a, _| { let s = string(vm, arg(vm, a, 0), "string->keyword")?; if reader::lookup(&s).is_none() { vm.admit(s.len() + reader::SYMBOL_BYTES + reader::intern_growth())?; } Ok(Value::keyword(reader::intern(&s))) };
        "(%record type . fields)" => record;
        "(%record? obj type)" => record_p;
        "(%record-ref record type k)" => record_ref;
        "(%record-set! record type k value)" => record_set;
        /// Return #t if OBJ is a record.
        "(record? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(is_kind(arg(vm, a, 0), Kind::Record)));
        // A record's fields as a list of (name . value), for inspectors.
        /// Return the fields of RECORD as a list of (name . value).
        "(record-fields record)" => |vm: &mut Vm, a, _| {
            let r = arg(vm, a, 0);
            if !is_kind(r, Kind::Record) {
                return Err(type_error("record-fields", "record", r));
            }
            let mut names = list_values(unsafe { field(field(r.as_ptr(), 0).as_ptr(), 1) }).unwrap_or_default();
            // As many as the record has fields, whatever its type says.
            names.truncate(unsafe { len_of(r.as_ptr()) }.saturating_sub(1));
            let mark = vm.scratch.len();
            // Field names are symbols; the record is read again after each
            // allocation, which may move it.
            for (i, name) in names.into_iter().enumerate() {
                let value = unsafe { field(arg(vm, a, 0).as_ptr(), 1 + i) };
                let pair = vm.alloc_pair_raw(name, value);
                vm.scratch.push(pair);
            }
            let items: Vec<Value> = vm.scratch[mark..].to_vec();
            let list = vm.make_list_raw(&items);
            vm.scratch.truncate(mark);
            Ok(list) };

        /// Raise OBJ to the current handler; it is an error if the handler returns.

        "(raise obj)" => raise;
        /// Return #t if OBJ is an error object, as `error` raises.
        "(error-object? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(error_object_parts(vm, arg(vm, a, 0)).is_some()));
        /// Return #t if OBJ is an error from opening or deleting a file.
        "(file-error? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(error_kind(vm, arg(vm, a, 0)) == Some("file")));
        /// Return #t if OBJ is an error from reading malformed data.
        "(read-error? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(error_kind(vm, arg(vm, a, 0)) == Some("read")));
        /// Return #t if OBJ is an error the language raised for a mistake.
        /// Such a violation is an argument of the wrong type, a bad index,
        /// a wrong number of arguments, an unbound variable, a call of what
        /// is not a procedure or a recursion past the stack; what the
        /// program raises with `error` or `raise` is not.
        "(violation? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(error_kind(vm, arg(vm, a, 0)) == Some("violation")));
        /// Return the message of ERROR, an error object.
        "(error-object-message error)" => error_object_message;
        /// Return the irritants of ERROR, an error object.
        "(error-object-irritants error)" => error_object_irritants;
        /// Return CONDITION as a message for people: its message and irritants.
        "(condition/report-string condition)" => |vm: &mut Vm, a, _| {
            let s = crate::builtins::condition_message(vm, arg(vm, a, 0)); Ok(vm.make_string_raw(&s)) };
        /// Return the innermost-first backtrace frames of the exception currently being handled, or the empty list elsewhere.
        "(current-backtrace)" => |vm: &mut Vm, _, _| {
            let frames: Vec<String> = vm.raise_backtrace().to_vec();
            vm.convert_raw(frames)
        };
        /// Return the number of available parallel hardware threads (at least 1).
        "(available-parallelism)" => |_, _, _| {
            let n = std::thread::available_parallelism().map_or(1, |n| n.get());
            Ok(Value::int_unchecked(n as i64))
        };
        "(%push-handler handler)" => |vm: &mut Vm, a, _| { let h = vm.root(arg(vm, a, 0)); vm.push_proc_handler(h, None); Ok(Value::VOID) };
        "(%push-guard handler)" => |vm: &mut Vm, a, _| { let h = vm.root(arg(vm, a, 0)); vm.push_proc_handler(h, Some(a)); Ok(Value::VOID) };
        "(%push-wind before after)" => |vm: &mut Vm, a, _| {
            let thunks = vm.make_vector_raw(&[arg(vm, a, 0), arg(vm, a, 1)]);
            vm.push_wind(thunks, a);
            Ok(Value::VOID) };
        "(%begin-cleanup)" => |vm: &mut Vm, _, _| { vm.begin_cleanup(); Ok(Value::VOID) };
        "(%keep-frame! proc)" => |vm: &mut Vm, a, _| { let f = arg(vm, a, 0); vm.keep_frame(f); Ok(Value::VOID) };
        // Whether the module of the `eval` this is a tail call of is now MODULE.
        "(%switch-module! module before)" => |vm: &mut Vm, a, _| {
            let m = evaluated_module(vm, arg(vm, a, 0), "%switch-module!")?;
            let before = arg(vm, a, 1);
            Ok(Value::bool(vm.switch_module(m, before))) };
        // Raise CONDITION where continuation K, of its handler, cannot be entered.
        "(%raise-from k condition)" => |vm: &mut Vm, a, _| { let (k, c) = (arg(vm, a, 0), arg(vm, a, 1)); Err(vm.raise_from(k, c)) };
        // Whether the raise a guard's handler runs for is unwound (`%at-raise`).
        "(%raise-over?)" => |vm: &mut Vm, _, _| Ok(Value::bool(vm.raise_is_over()));
        "(%raise-origin condition)" => |vm: &mut Vm, a, _| { let c = arg(vm, a, 0); Ok(vm.raise_origin(c)) };
        // Whether calling continuation K would enter it (`%raise-again`).
        "(%enterable? k)" => |vm: &mut Vm, a, _| { let k = arg(vm, a, 0); Ok(Value::bool(vm.enterable(k).is_ok())) };
        // Entering a continuation, after the before thunk of one of its winds.
        "(%wind-entered)" => |vm: &mut Vm, _, _| Err(vm.wind_entered());
        "(%resume-unwind)" => |vm: &mut Vm, _, _| Err(vm.resume_unwind());
        "(%pop-handler)" => |vm: &mut Vm, _, _| { vm.pop_handler(); Ok(Value::VOID) };
        // Handler procedures called as frames (prelude: `%handle-raise`,
        // `raise-continuable`; `Vm::call_handler`).
        "(%set-raise-handler! proc)" => |vm: &mut Vm, a, _| { let f = arg(vm, a, 0); vm.set_raise_handler(f).map(|()| Value::VOID) };
        "(%continuable-handler)" => |vm: &mut Vm, _, _| {
            Ok(vm.continuable_handler().map_or(Value::FALSE, |i| Value::int_unchecked(i as i64))) };
        "(%handler-at index)" => |vm: &mut Vm, a, _| {
            let i = arg(vm, a, 0);
            usize::try_from(i.as_int()).ok().filter(|_| i.is_int()).and_then(|i| vm.handler_at(i)).ok_or_else(|| Error::new("no handler there")) };
        "(%push-mask index)" => |vm: &mut Vm, a, _| {
            let i = arg(vm, a, 0);
            let i = usize::try_from(i.as_int()).ok().filter(|_| i.is_int()).ok_or_else(|| type_error("%push-mask", "handler index", i))?;
            vm.push_mask(i).map(|()| Value::VOID) };
        "(%handler-returned condition index)" => |vm: &mut Vm, a, _| {
            let (c, i) = (arg(vm, a, 0), arg(vm, a, 1));
            let i = usize::try_from(i.as_int()).ok().filter(|_| i.is_int()).ok_or_else(|| type_error("%handler-returned", "handler index", i))?;
            Err(vm.handler_returned(c, i)) };
        "(%fresh-key)" => |vm: &mut Vm, _, _| Ok(Value::int_unchecked(vm.fresh_id()));
        "(%task-local-ref key default)" => |vm: &mut Vm, a, _| {
            let key = arg(vm, a, 0).as_int();
            Ok(vm.locals.get(&key).map_or(arg(vm, a, 1), |r| r.get())) };
        "(%task-local-set! key value)" => |vm: &mut Vm, a, _| {
            let key = arg(vm, a, 0).as_int(); let v = vm.root(arg(vm, a, 1)); vm.locals.insert(key, v); Ok(Value::VOID) };
        /// Return OBJS as multiple values, to `call-with-values`.
        "(values . objs)" => values;
        "(%values? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(record_check(arg(vm, a, 0), vm.special(SpecialObj::ValuesRtd))));
        "(%values->list obj)" => |vm: &mut Vm, a, _| {
            let v = arg(vm, a, 0);
            if !record_check(v, vm.special(SpecialObj::ValuesRtd)) {
                return Err(type_error("%values->list", "multiple values", v));
            }
            let items: Vec<Value> = (0..unsafe { len_of(v.as_ptr()) }.saturating_sub(1)).map(|i| unsafe { field(v.as_ptr(), 1 + i) }).collect();
            Ok(vm.make_list_raw(&items)) };
        /// Call PROCEDURE with ARG and ARGS, the last of which is a list.
        /// The elements of that list are passed as separate arguments.
        "(apply procedure arg . args)" => apply;
        // `eval` and `eval-source` (prelude) compile here and call what
        // they compiled from Scheme, so that it can wait in a task.
        "(%compile-expression expression module)" => compile_expression;
        "(%read-forms source module file)" => |vm: &mut Vm, a, _| {
            let source = string(vm, arg(vm, a, 0), "eval-source")?;
            let module = module_arg(vm, arg(vm, a, 1), "eval-source")?;
            let file = string(vm, arg(vm, a, 2), "eval-source")?;
            let forms = vm.read_forms(module, &file, &source)?;
            Ok(vm.make_foreign_raw(std::rc::Rc::new(forms), "forms")) };
                // While what `eval` and `eval-source` compiled runs, its module is
        // current (#f: the current one stays), and the one before after.
                "(%enter-module module)" => |vm: &mut Vm, a, _| {
            let m = evaluated_module(vm, arg(vm, a, 0), "%enter-module")?;
            vm.enter_module(m);
            Ok(Value::VOID) };
                "(%leave-module)" => |vm: &mut Vm, _, _| { vm.leave_module(); Ok(Value::VOID) };
        // A module the next form requires, loaded from Scheme first
        // (`%eval-forms`), or a package's main module (`%package-stage`).

        // The forms of a file's module from text not its file's (`load-module-from`).
        "(%module-forms-from path text)" => |vm: &mut Vm, a, _| {
            let path = string(vm, arg(vm, a, 0), "load-module-from")?;
            let text = string(vm, arg(vm, a, 1), "load-module-from")?;
            match vm.module_forms_from(std::path::Path::new(&path), text)? {
                Some(forms) => Ok(vm.make_foreign_raw(std::rc::Rc::new(forms), "forms")),
                None => Ok(Value::FALSE),
            } };
        "(%drop-forms forms)" => |vm: &mut Vm, a, _| {
            let forms = forms_arg(vm, arg(vm, a, 0), "%drop-forms")?;
            vm.drop_forms(&forms);
            Ok(Value::VOID) };
        "(%forms-evaluated forms)" => |vm: &mut Vm, a, _| {
            let forms = forms_arg(vm, arg(vm, a, 0), "%forms-evaluated")?;
            vm.complete_forms_load(&forms)?;
            Ok(Value::VOID) };
        "(%module-loaded forms)" => |vm: &mut Vm, a, _| {
                        let forms = forms_arg(vm, arg(vm, a, 0), "%module-loaded")?;
            vm.end_forms_load(&forms);
            Ok(Value::VOID) };
        // Whether FORMS belong to the world or to the actively staged package.
        "(%forms-of-world? forms)" => |vm: &mut Vm, a, _| {
            let forms = forms_arg(vm, arg(vm, a, 0), "%forms-of-world?")?;
            Ok(Value::bool(vm.forms_of_world(&forms))) };
        "(%forms-of-staging? forms)" => |vm: &mut Vm, a, _| {
            let forms = forms_arg(vm, arg(vm, a, 0), "%forms-of-staging?")?;
            Ok(Value::bool(vm.forms_of_staging(&forms))) };
        "(%package-begin path)" => |vm: &mut Vm, a, _| {
            let path = string(vm, arg(vm, a, 0), "load-package")?;
            let (forms, _) = vm.begin_package(std::path::Path::new(&path))?;
            Ok(vm.make_foreign_raw(std::rc::Rc::new(forms), "forms")) };
        // The main module's name and the generation, or #f.
        "(%package-end ok)" => |vm: &mut Vm, a, _| {
            let ok = arg(vm, a, 0).is_truthy();
            match vm.end_package(ok) {
                Some((m, generation)) => {
                    let name = vm.module_name(m);
                    let name = vm.make_string_raw(&name);
                    Ok(vm.make_list_raw(&[name, Value::int_unchecked(generation as i64)]))
                }
                None => Ok(Value::FALSE),
            } };
                // The next form compiled, a module to load first, or eof.
        "(%next-form forms)" => |vm: &mut Vm, a, n| {
            vm.clear_dead_registers(a + n);
            let forms = forms_arg(vm, arg(vm, a, 0), "%next-form")?;
            if let Some(required) = vm.next_required(&forms)? {
                return Ok(vm.make_foreign_raw(std::rc::Rc::new(required), "forms"));
            }
            Ok(vm.next_form(&forms)?.unwrap_or(Value::EOF)) };
        // The host driver's protocol avoids two native predicates per form:
        // #f at EOF, a closure, or a one-element list of forms to load first.
        "(%input-form forms)" => |vm: &mut Vm, a, n| {
            vm.clear_dead_registers(a + n);
            let forms = forms_arg(vm, arg(vm, a, 0), "%input-form")?;
            if let Some(required) = vm.next_required(&forms)? {
                let next = vm.make_foreign_raw(std::rc::Rc::new(required), "forms");
                return Ok(vm.alloc_pair_raw(next, Value::NIL));
            }
            Ok(vm.next_form(&forms)?.unwrap_or(Value::FALSE)) };
        /// Make MODULE current for what is evaluated after this.
        /// MODULE is named by a string: "root", "user" or a file's path.
        "(in-module module)" => |vm: &mut Vm, a, _| { let m = module_arg(vm, arg(vm, a, 0), "in-module")?; vm.set_current_module(m); Ok(Value::VOID) };
        /// Return the name of the current module: "root", "user" or a path.
        "(current-module)" => |vm: &mut Vm, _, _| { let name = vm.module_name(vm.current_module()); Ok(vm.make_string_raw(&name)) };


        /// Return the parts of STRING between occurrences of SEPARATOR.


        /// SEPARATOR is a string or a character; without it, STRING is split at


        /// whitespace, leaving out empty parts.


        "(string-split string [separator])" => string_split;
        /// Return the STRINGS joined, with SEPARATOR (a space by default) between.
        "(string-join strings [separator])" => string_join;
        /// Search STRING for PART: return the first index of it between character START and END, or #f.
        "(string-contains string part [start] [end])" => string_contains;
        /// Search STRING for CHAR: return the index of the first, or #f.
        "(string-index string char)" => string_index;
        /// Return STRING with every occurrence of OLD replaced by NEW.
        "(string-replace string old new)" => string_replace;
        /// Return STRING in upper case.
        "(string-upcase string)" => |vm: &mut Vm, a, _| str_fn(vm, a, "string-upcase", str::to_uppercase);
        /// Return STRING in lower case.
        "(string-downcase string)" => |vm: &mut Vm, a, _| str_fn(vm, a, "string-downcase", str::to_lowercase);
        /// Return STRING without whitespace at its start and end.
        "(string-trim string)" => |vm: &mut Vm, a, _| str_fn(vm, a, "string-trim", |s| s.trim().to_owned());
        /// Return STRING without whitespace at its start.
        "(string-trim-left string)" => |vm: &mut Vm, a, _| str_fn(vm, a, "string-trim-left", |s| s.trim_start().to_owned());
        /// Return STRING without whitespace at its end.
        "(string-trim-right string)" => |vm: &mut Vm, a, _| str_fn(vm, a, "string-trim-right", |s| s.trim_end().to_owned());
        /// Return #t if STRING ends with SUFFIX.
        "(string-suffix? suffix string)" => |vm: &mut Vm, a, _| { let x = str_arg(vm, arg(vm, a, 0), "string-suffix?")?; let s = str_arg(vm, arg(vm, a, 1), "string-suffix?")?; Ok(Value::bool(s.ends_with(x))) };
        /// Return a new string of CHARS.
        "(string . chars)" => string_from_chars;
        /// Return #t if STRING and STRINGS are in decreasing order.
        "(string>? string . strings)" => |vm: &mut Vm, a, n| string_cmp(vm, a, n, "string>?", false, |o| o.is_gt());
        /// Return #t if STRING and STRINGS never decrease.
        "(string<=? string . strings)" => |vm: &mut Vm, a, n| string_cmp(vm, a, n, "string<=?", false, |o| o.is_le());
        /// Return #t if STRING and STRINGS never increase.
        "(string>=? string . strings)" => |vm: &mut Vm, a, n| string_cmp(vm, a, n, "string>=?", false, |o| o.is_ge());
        /// Return #t if STRING and STRINGS are the same, ignoring case.
        "(string-ci=? string . strings)" => |vm: &mut Vm, a, n| string_cmp(vm, a, n, "string-ci=?", true, |o| o.is_eq());
        /// Return #t if STRING and STRINGS increase, ignoring case.
        "(string-ci<? string . strings)" => |vm: &mut Vm, a, n| string_cmp(vm, a, n, "string-ci<?", true, |o| o.is_lt());
        /// Return #t if STRING and STRINGS decrease, ignoring case.
        "(string-ci>? string . strings)" => |vm: &mut Vm, a, n| string_cmp(vm, a, n, "string-ci>?", true, |o| o.is_gt());
        /// Return #t if STRING and STRINGS never decrease, ignoring case.
        "(string-ci<=? string . strings)" => |vm: &mut Vm, a, n| string_cmp(vm, a, n, "string-ci<=?", true, |o| o.is_le());
        /// Return #t if STRING and STRINGS never increase, ignoring case.
        "(string-ci>=? string . strings)" => |vm: &mut Vm, a, n| string_cmp(vm, a, n, "string-ci>=?", true, |o| o.is_ge());
        /// Return CHAR in upper case.
        "(char-upcase char)" => |vm: &mut Vm, a, _| { let c: char = vm.get_raw(arg(vm, a, 0))?; Ok(Value::char(c.to_uppercase().next().unwrap_or(c))) };
        /// Return CHAR in lower case.
        "(char-downcase char)" => |vm: &mut Vm, a, _| { let c: char = vm.get_raw(arg(vm, a, 0))?; Ok(Value::char(c.to_lowercase().next().unwrap_or(c))) };
        /// Return #t if CHAR is an upper-case letter.
        "(char-upper-case? char)" => |vm: &mut Vm, a, _| { let c: char = vm.get_raw(arg(vm, a, 0))?; Ok(Value::bool(c.is_uppercase())) };
        /// Return #t if CHAR is a lower-case letter.
        "(char-lower-case? char)" => |vm: &mut Vm, a, _| { let c: char = vm.get_raw(arg(vm, a, 0))?; Ok(Value::bool(c.is_lowercase())) };

        /// Return a new vector of the elements of VECTOR from START to END.

        "(vector-copy vector [start] [end])" => vector_copy;
        /// Return a list of the keys of TABLE.
        "(hash-table-keys table)" => hash_keys;
        /// Return a list of the values of TABLE.
        "(hash-table-values table)" => hash_values;
        /// Return the entries of TABLE as a list of (key . value).
        "(hash-table->alist table)" => hash_to_alist;
        /// Return #t if OBJ is a hash table.
        "(hash-table? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(is_kind(arg(vm, a, 0), Kind::Table)));

        /// Return the milliseconds since the Unix epoch.

        "(current-milliseconds)" => |vm: &mut Vm, _, _| Ok(Value::int_unchecked((now_micros(vm, "current-milliseconds")? / 1000) as i64));
        /// Return the seconds since the Unix epoch, as an inexact number.
        "(current-second)" => |vm: &mut Vm, _, _| Ok(Value::float(now_micros(vm, "current-second")? as f64 / 1e6));
        /// Return a count of jiffies (microseconds) from an arbitrary start.
        "(current-jiffy)" => |vm: &mut Vm, _, _| {
            vm.need(Capability::Clock, "current-jiffy")?;
            let us = vm.coarsen(jiffy_epoch().elapsed().as_micros() as u64);
            Ok(vm.make_int_raw(us as i64)) };
        /// Return how many jiffies make a second.
        "(jiffies-per-second)" => |_: &mut Vm, _, _| Ok(Value::int_unchecked(1_000_000));
        /// Return the feature identifiers `cond-expand` recognizes.
        "(features)" => |vm: &mut Vm, _, _| {
            let syms: Vec<Value> = crate::library::FEATURES.iter().map(|n| Value::symbol(reader::intern(n))).collect();
            Ok(vm.make_list_raw(&syms)) };

        /// Return the chain of references that keeps OBJECT alive, or #f.
        /// Each step is a string, from a root to OBJECT.
        "(why-retained object)" => |vm: &mut Vm, a, n| {
            let Some(steps) = vm.why_retained_raw(arg(vm, a, 0), a..a + n) else { return Ok(Value::FALSE) };
            let mark = vm.scratch.len();
            for step in &steps {
                let s = vm.make_string_raw(step);
                vm.scratch.push(s);
            }
            let items = vm.scratch.split_off(mark);
            Ok(vm.make_list_raw(&items)) };
        "(%retire-generation generation)" => |vm: &mut Vm, a, _| {
            let generation = crate::num::integer(arg(vm, a, 0), "%retire-generation")? as u32;
            vm.retire_generation(generation);
            Ok(Value::VOID) };
        "(%package-publish)" => |vm: &mut Vm, _, _| { vm.publish_staged(); Ok(Value::VOID) };
        // Whose libraries are found where (`(techne package)`): NAME is a
        // 2-part `(owner pkg)` list of symbols or strings.
        "(%provide-libraries! name directory)" => |vm: &mut Vm, a, _| {
            let (owner, pkg) = package_prefix(vm, arg(vm, a, 0), "%provide-libraries!")?;
            let directory = string(vm, arg(vm, a, 1), "%provide-libraries!")?;
            vm.provide_libraries(&owner, &pkg, std::path::Path::new(&directory))?;
            Ok(Value::VOID) };
        // What the files of the package PACKAGE, in ROOT, import among the
        // libraries packages provide: those of the packages NAMES, each `(owner pkg)`.
        "(%package-imports! root package names)" => |vm: &mut Vm, a, _| {
            let root = string(vm, arg(vm, a, 0), "%package-imports!")?;
            let (owner, pkg) = package_prefix(vm, arg(vm, a, 1), "%package-imports!")?;
            let items = crate::builtins::list_values(arg(vm, a, 2)).ok_or_else(|| Error::new("%package-imports!: expected a list of names"))?;
            let names = items.into_iter().map(|name| package_prefix(vm, name, "%package-imports!")).collect::<Result<Vec<_>, _>>()?;
            vm.declare_imports(std::path::Path::new(&root), (&owner, &pkg), &names)?;
            Ok(Value::VOID) };
        // What `(techne package)` reads by the authority to load, which a
        // world deciding what it loads has, not that over files: a package's
        // manifest, as (directory text), DIRECTORY resolved and the text of
        // its `techne-package.scm`, or #f where there is none to read; and
        // a path resolved, or #f if nothing there may be loaded.
        "(%package-manifest directory)" => |vm: &mut Vm, a, _| {
            let directory = string(vm, arg(vm, a, 0), "%package-manifest")?;
            vm.check_loading()?;
            if vm.bundle().is_some() || vm.is_reading_denied() {
                return Ok(Value::FALSE);
            }
            let Some(dir) = std::path::Path::new(&directory).canonicalize().ok() else { return Ok(Value::FALSE) };
            let file = dir.join("techne-package.scm");
            if !file.is_file() || !vm.may_read(&file) {
                return Ok(Value::FALSE);
            }
            let text = vm.read_file_admitted(&file.to_string_lossy(), 2)?;
            let rooted: Vec<_> = [dir.display().to_string(), text].iter().map(|s| { let v = vm.make_string_raw(s); vm.root(v) }).collect();
            let values: Vec<Value> = rooted.iter().map(|r| r.get()).collect();
            Ok(vm.make_list_raw(&values)) };
        "(%loadable-path path)" => |vm: &mut Vm, a, _| {
            let path = string(vm, arg(vm, a, 0), "%loadable-path")?;
            vm.check_loading()?;
            if vm.bundle().is_some() || vm.is_reading_denied() {
                return Ok(Value::FALSE);
            }
            match std::path::Path::new(&path).canonicalize().ok().filter(|p| vm.may_read(p)) {
                Some(p) => Ok(vm.make_string_raw(&p.display().to_string())),
                None => Ok(Value::FALSE),
            } };
        // Why NAME's libraries cannot be provided from DIRECTORY, or #f.
        "(%library-conflict name directory)" => |vm: &mut Vm, a, _| {
            let (owner, pkg) = package_prefix(vm, arg(vm, a, 0), "%library-conflict")?;
            let directory = string(vm, arg(vm, a, 1), "%library-conflict")?;
            vm.check_loading()?;
            match vm.library_conflict(&owner, &pkg, std::path::Path::new(&directory)) {
                Some(conflict) => Ok(vm.make_string_raw(&conflict)),
                None => Ok(Value::FALSE),
            } };
        "(%library-provider name)" => |vm: &mut Vm, a, _| {
            let (owner, pkg) = package_prefix(vm, arg(vm, a, 0), "%library-provider")?;
            match vm.library_provider(&owner, &pkg).map(|dir| dir.display().to_string()) {
                Some(dir) => Ok(vm.make_string_raw(&dir)),
                None => Ok(Value::FALSE),
            } };
        "(%package-discard)" => |vm: &mut Vm, _, _| { vm.discard_staged(); Ok(Value::VOID) };
        // The names a module sees, for completion: a list of (name kind),
        // the name a string, the kind `syntax`, `macro`, `procedure` or
        // `variable`. A module not loaded yet is not loaded (completing
        // must not run a file): the user module's names are offered.
        /// Return the names MODULE sees, each (name kind), for completion.
        "(module-completions module)" => |vm: &mut Vm, a, _| {
            let name = string(vm, arg(vm, a, 0), "module-completions")?;
            let module = vm.loaded_module(&name).unwrap_or(crate::vm::USER_MODULE);
            let items: Vec<_> = vm
                .completions(module)
                .into_iter()
                .map(|(name, kind)| {
                    let name = vm.make_string_raw(&name);
                    let item = vm.make_list_raw(&[name, Value::symbol(reader::intern(kind.name()))]);
                    vm.root(item)
                })
                .collect();
            let values: Vec<Value> = items.iter().map(|r| r.get()).collect();
            Ok(vm.make_list_raw(&values)) };
        /// Return where PROCEDURE is defined, (file line column), or #f.
        "(procedure-location procedure)" => |vm: &mut Vm, a, _| {
            let v = arg(vm, a, 0);
            match vm.procedure_info_raw(v).filter(|i| i.file.is_some() && i.line > 0) {
                Some(i) => {
                    let (file, line, column) = (i.file.unwrap_or_default().to_string(), i.line as i64, i.column as i64);
                    let file = vm.make_string_raw(&file);
                    let file = vm.root(file);
                    let items = [file.get(), Value::int_unchecked(line), Value::int_unchecked(column)];
                    Ok(vm.make_list_raw(&items))
                }
                None => Ok(Value::FALSE),
            } };
        // Name the current module as a library, e.g. `(techne editor)`, for
        // a host to give its own interface a library name.
        "(%name-library name)" => |vm: &mut Vm, a, _| {
            let items = list_values(arg(vm, a, 0)).ok_or_else(|| Error::new("%name-library: expected a library name list"))?;
            if items.is_empty() {
                return Err(Error::new("%name-library: expected a non-empty library name"));
            }
            let mut parts = Vec::with_capacity(items.len());
            for item in items {
                if item.is_symbol() {
                    parts.push(reader::symbol_name(item.as_symbol()).to_string());
                } else if item.is_int() && item.as_int() >= 0 {
                    parts.push(item.as_int().to_string());
                } else {
                    return Err(Error::new("%name-library: expected identifiers or non-negative integers"));
                }
            }
            let m = vm.current_module();
            let provenance = vm.current_eval_provenance();
            let under_lisp = matches!(provenance, crate::vm::SourceProvenance::Stdlib(_));
            if parts.first().is_some_and(|s| matches!(s.as_str(), "scheme" | "srfi")) && !under_lisp {
                return Err(Error::new(format!("%name-library: namespace ({} ...) is reserved", parts[0])));
            }
            vm.check_library_ownership(&parts, &provenance, "%name-library")?;
            let name = crate::library::module_name(&parts);
            if vm.loaded_module_by_parts(&parts).is_some_and(|existing| existing != m) {
                return Err(Error::new(format!("%name-library: {name} is already defined")));
            }
            vm.modules[m as usize].name = name.into();
            vm.modules[m as usize].library_parts = Some(parts.into_iter().map(Into::into).collect());
            vm.recharge_module(m);
            Ok(Value::VOID) };
        "(%environment import-sets)" => |vm: &mut Vm, a, _| {
            let sets = list_values(arg(vm, a, 0)).ok_or_else(|| Error::new("environment: expected import sets"))?;
            let meter = Meter::new(vm);
            let sets = sets.into_iter().map(|s| value_to_sexp_metered(s, &meter)).collect::<Result<Vec<_>, _>>();
            let sets = sets.map_err(|e| meter.error(vm).unwrap_or(e))?;
            let m = vm.environment(&sets)?;
            let name = vm.module_name(m);
            Ok(vm.make_string_raw(&name)) };
        /// Return #t if Z is an exact number.
        "(exact? z)" => |vm: &mut Vm, a, _| { let v = arg(vm, a, 0); crate::num::num(v, "exact?")?; Ok(Value::bool(crate::num::is_exact(v))) };
        /// Return #t if OBJ is an exact integer.
        "(exact-integer? obj)" => |vm: &mut Vm, a, _| { let v = arg(vm, a, 0); Ok(Value::bool(v.is_int() || is_kind(v, Kind::BigInt))) };
        /// Return a new symbol, distinct from every other; PREFIX is ignored.
        "(gensym [prefix])" => |vm: &mut Vm, _, _| { vm.admit(32 + reader::SYMBOL_BYTES + reader::intern_growth())?; let id = vm.fresh_id(); Ok(Value::symbol(reader::intern(&format!(" g{id}")))) };
        /// Return OBJ written as `write` writes it, as a string.
        /// With LIMIT (3 to 4096 bytes), return a bounded diagnostic prefix,
        /// ending in ... if clipped; cycles are clipped, not labelled. It
        /// need not be readable Scheme. No user printer is called.
        "(repr obj [limit])" => repr_string;
    }
    vm.requiring(Capability::Files, |vm| {
        crate::natives! { vm;
            /// Return the contents of the file at PATH.
            "(file->string path)" => file_to_string;
            /// Delete the file at PATH.
            "(delete-file path)" => |vm: &mut Vm, a, _| {
                let path = string(vm, arg(vm, a, 0), "delete-file")?;
                vm.check_os_files("delete-file")?;
                std::fs::remove_file(&path).map_err(|e| Error::new(format!("{path}: {e}")).with_kind(crate::vm::ErrorKind::File))?;
                Ok(Value::VOID) };
            /// Return #t if a file exists at PATH.
            "(file-exists? path)" => |vm: &mut Vm, a, _| {
                let path = string(vm, arg(vm, a, 0), "file-exists?")?;
                vm.check_os_files("file-exists?")?;
                Ok(Value::bool(std::path::Path::new(&path).exists())) };
        }
        #[cfg(unix)]
        files(vm);
    });
    vm.requiring(Capability::Environment, |vm| {
        crate::natives! { vm;
            /// Return the program's arguments, as a list of strings.
            "(command-line)" => |vm: &mut Vm, _, _| {
                let args = COMMAND_LINE.get().cloned().unwrap_or_else(|| std::env::args().skip(1).collect());
                vm.convert_raw(args)
            };
            /// Return the value of the environment variable NAME, or #f.
            "(get-environment-variable name)" => |vm: &mut Vm, a, _| { let k = string(vm, arg(vm, a, 0), "get-environment-variable")?; vm.convert_raw(std::env::var(k).ok()) };
            "(%environment-variables)" => |vm: &mut Vm, _, _| {
                let flat: Vec<String> = std::env::vars().flat_map(|(k, v)| [k, v]).collect();
                vm.convert_raw(flat) };
            /// Return the value of the environment variable NAME, or #f.
            "(getenv name)" => |vm: &mut Vm, a, _| { let k = string(vm, arg(vm, a, 0), "getenv")?; vm.convert_raw(std::env::var(k).ok()) };
        }
    });
}

/// Directories and what is in them (`files.rs`): listing, making,
/// moving, copying and deleting entries, for worlds with files.
#[cfg(unix)]
fn files(vm: &mut Vm) {
    use std::cell::RefCell;
    use std::path::Path;

    use crate::{api::Foreign, files};
    vm.foreign_type_names.insert(std::any::type_name::<RefCell<files::PinnedDir>>(), reader::intern("pinned-dir"));
    techne_vm::procedures! { vm;
        /// Return the entries of DIRECTORY, sorted.
        /// Subdirectories have a slash after their name.
        #[vm]
        "(directory-list directory)" => |vm: &mut Vm, dir: String| -> Result<Vec<String>, Error> {
            vm.check_os_files("directory-list")?;
            files::list(Path::new(&dir)).map_err(|e| Error::new(format!("{dir}: {e}")))
        };
        /// Return what is at PATH, or #f if nothing is there.
        /// It is (kind size modified mode target): KIND `file`,
        /// `directory`, `symlink` or `other`, a symbolic link not
        /// followed; MODIFIED in seconds since the epoch; MODE the
        /// permission bits; TARGET a link's target, else #f.
        #[vm]
        "(file-attributes path)" => |vm: &mut Vm, path: String| -> Result<Option<crate::data::Data>, Error> {
            vm.check_os_files("file-attributes")?;
            files::attributes(Path::new(&path)).map_err(|e| Error::new(format!("{path}: {e}")))
        };
        /// Move the file or directory FROM to TO, which must not exist.
        /// Where the system cannot refuse to replace TO as it renames, it
        /// checks first, and what appears at TO in between is replaced.
        #[vm]
        "(rename-file from to)" => |vm: &mut Vm, from: String, to: String| -> Result<(), Error> {
            vm.check_os_files("rename-file")?;
            files::rename(Path::new(&from), Path::new(&to)).map_err(|e| Error::new(format!("{from} to {to}: {e}")))
        };
        /// Write TEXT to the file PATH in place of what is there, at once:
        /// whole to a new file beside it, readable by its user only, then
        /// renamed over it. A write that fails leaves the file as it was.
        #[vm]
        "(replace-file path text)" => |vm: &mut Vm, path: String, text: String| -> Result<(), Error> {
            vm.check_os_files("replace-file")?;
            files::replace(Path::new(&path), &text).map_err(|e| Error::new(format!("{path}: {e}")))
        };
        /// Copy the file or directory FROM to TO, which must not exist.
        /// A directory is copied with all it holds, a symbolic link as
        /// a link.
        #[vm]
        "(copy-file from to)" => |vm: &mut Vm, from: String, to: String| -> Result<(), Error> {
            vm.check_os_files("copy-file")?;
            files::copy(Path::new(&from), Path::new(&to)).map_err(|e| Error::new(format!("{from} to {to}: {e}")))
        };
        /// Return PATH absolute, its symbolic links and . and .. resolved.
        /// A file that does not exist yet is named in its directory's
        /// true name. Raises an error if the canonical path is not valid UTF-8.
        #[vm]
        "(file-truename path)" => |vm: &mut Vm, path: String| -> Result<String, Error> {
            vm.check_os_files("file-truename")?;
            files::truename_utf8(Path::new(&path)).map_err(|e| Error::new(format!("{path}: {e}")))
        };
        /// Return canonical UTF-8 directory path for absolute local PATH.
        /// Requires paths containing .. to resolve to an existing directory,
        /// rejects dangling symlinks, non-directories, and non-UTF-8 targets.
        #[vm]
        "(canonical-dir-path path)" => |vm: &mut Vm, path: String| -> Result<String, Error> {
            vm.check_os_files("canonical-dir-path")?;
            files::canonical_dir_path(Path::new(&path)).map_err(|e| Error::new(format!("{path}: {e}")))
        };
        /// Make the directory PATH, and those above it that are missing.
        /// One already there is left as it is.
        #[vm]
        "(make-directory path)" => |vm: &mut Vm, path: String| -> Result<(), Error> {
            vm.check_os_files("make-directory")?;
            std::fs::create_dir_all(&path).map_err(|e| Error::new(format!("{path}: {e}")))
        };
        /// Make the directory PATH, with permission bits MODE (less the
        /// process's umask), in a directory that is there: an error if
        /// anything is at PATH, so that a directory made is this call's.
        #[vm]
        "(create-directory path mode)" => |vm: &mut Vm, path: String, mode: usize| -> Result<(), Error> {
            vm.check_os_files("create-directory")?;
            let mode = u32::try_from(mode).ok().filter(|m| *m <= 0o7777).ok_or_else(|| Error::new(format!("create-directory: {mode} is not a mode")))?;
            files::create_directory(Path::new(&path), mode).map_err(|e| Error::new(format!("{path}: {e}")))
        };
        /// Set the permission bits of the file or directory PATH to MODE.
        #[vm]
        "(set-file-mode! path mode)" => |vm: &mut Vm, path: String, mode: usize| -> Result<(), Error> {
            use std::os::unix::fs::PermissionsExt;
            vm.check_os_files("set-file-mode!")?;
            let mode = u32::try_from(mode).map_err(|_| Error::new(format!("set-file-mode!: {mode} is not a mode")))?;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).map_err(|e| Error::new(format!("{path}: {e}")))
        };
        /// Delete the file or directory at PATH.
        /// A directory must be empty unless RECURSIVE; a symbolic link
        /// is deleted, not what it points to.
        #[vm]
        "(delete-path path recursive)" => |vm: &mut Vm, path: String, recursive: bool| -> Result<(), Error> {
            vm.check_os_files("delete-path")?;
            files::delete(Path::new(&path), recursive).map_err(|e| Error::new(format!("{path}: {e}")))
        };
        /// Return the first BYTES bytes of the file at PATH, as text.
        /// What is not UTF-8 is replaced; a character cut at the end is
        /// left out.
        #[vm]
        "(file-head path bytes)" => |vm: &mut Vm, path: String, bytes: usize| -> Result<String, Error> {
            vm.check_os_files("file-head")?;
            files::head(Path::new(&path), bytes).map_err(|e| Error::new(format!("{path}: {e}")))
        };
        /// Read at most MAX-BYTES raw bytes from regular file LEAF in ROOT.
        /// Returns a bytevector, or #f if ROOT or LEAF does not exist; refuses
        /// symlinks, parent components, and non-regular files.
        #[vm]
        "(read-confined-bytes-nofollow root leaf max-bytes)" => |vm: &mut Vm, root: String, leaf: String, max_bytes: usize| -> Result<Option<crate::api::Bytes>, Error> {
            vm.check_os_files("read-confined-bytes-nofollow")?;
            files::read_confined_bytes_nofollow(Path::new(&root), Path::new(&leaf), max_bytes)
                .map(|o| o.map(crate::api::Bytes))
                .map_err(|e| Error::new(format!("{root}/{leaf}: {e}")))
        };
        /// Atomically write BYTES to private regular file LEAF in ROOT.
        /// Creates missing directories when CREATE-DIRS is true. Writes with
        /// mode 0600 and refuses symlinks and parent components.
        #[vm]
        "(write-confined-file-private-nofollow! root leaf bytes create-dirs)" => |vm: &mut Vm, root: String, leaf: String, bytes: crate::api::Bytes, create_dirs: bool| -> Result<(), Error> {
            vm.check_os_files("write-confined-file-private-nofollow!")?;
            files::write_confined_file_private_nofollow(Path::new(&root), Path::new(&leaf), &bytes.0, create_dirs)
                .map_err(|e| Error::new(format!("{root}/{leaf}: {e}")))
        };
        /// Delete regular file LEAF in ROOT without following symlinks.
        /// Returns #t if LEAF was removed, #f if ROOT or LEAF did not exist.
        #[vm]
        "(delete-confined-file-nofollow! root leaf)" => |vm: &mut Vm, root: String, leaf: String| -> Result<bool, Error> {
            vm.check_os_files("delete-confined-file-nofollow!")?;
            files::delete_confined_file_nofollow(Path::new(&root), Path::new(&leaf))
                .map_err(|e| Error::new(format!("{root}/{leaf}: {e}")))
        };
        /// Open directory ROOT without following symlinks and return a handle.
        /// When CREATE-DIRS is true, creates missing directories with mode 0700;
        /// when false, returns #f if ROOT does not exist.
        #[vm]
        "(open-pinned-dir root create-dirs)" => |vm: &mut Vm, root: String, create_dirs: bool| -> Result<Option<Foreign<RefCell<files::PinnedDir>>>, Error> {
            vm.check_os_files("open-pinned-dir")?;
            files::PinnedDir::open(Path::new(&root), create_dirs)
                .map(|o| o.map(|d| Foreign::new(RefCell::new(d))))
                .map_err(|e| Error::new(format!("{root}: {e}")))
        };
        /// Close the pinned directory handle DIR.
        "(pinned-dir-close! dir)" => |dir: Foreign<RefCell<files::PinnedDir>>| {
            dir.borrow_mut().close();
        };
        /// Read at most MAX-BYTES raw bytes from regular file LEAF in DIR.
        /// Returns a bytevector, or #f if LEAF does not exist; refuses symlinks
        /// and non-regular files.
        "(pinned-dir-read-bytes dir leaf max-bytes)" => |dir: Foreign<RefCell<files::PinnedDir>>, leaf: String, max_bytes: usize| {
            dir.borrow()
                .read_bytes(Path::new(&leaf), max_bytes)
                .map(|o| o.map(crate::api::Bytes))
                .map_err(|e| format!("{leaf}: {e}"))
        };
        /// Atomically publish BYTES to private LEAF in DIR without dir fsync.
        /// Writes with mode 0600, syncs the file before rename, and refuses
        /// symlinks.
        "(pinned-dir-publish-private! dir leaf bytes)" => |dir: Foreign<RefCell<files::PinnedDir>>, leaf: String, bytes: crate::api::Bytes| {
            dir.borrow()
                .publish_private(Path::new(&leaf), &bytes.0)
                .map_err(|e| format!("{leaf}: {e}"))
        };
        /// Atomically write BYTES to private regular file LEAF in DIR.
        /// Writes with mode 0600, syncs the file and DIR, and refuses symlinks.
        "(pinned-dir-write-private! dir leaf bytes)" => |dir: Foreign<RefCell<files::PinnedDir>>, leaf: String, bytes: crate::api::Bytes| {
            dir.borrow()
                .write_private(Path::new(&leaf), &bytes.0)
                .map_err(|e| format!("{leaf}: {e}"))
        };
        /// Unlink regular file LEAF in DIR without syncing DIR.
        /// Returns #t if LEAF was removed, #f if absent; refuses symlinks.
        "(pinned-dir-unlink! dir leaf)" => |dir: Foreign<RefCell<files::PinnedDir>>, leaf: String| {
            dir.borrow()
                .unlink(Path::new(&leaf))
                .map_err(|e| format!("{leaf}: {e}"))
        };
        /// Delete regular file LEAF in DIR and sync DIR when removed.
        /// Returns #t if LEAF was removed, #f if absent; refuses symlinks.
        "(pinned-dir-delete! dir leaf)" => |dir: Foreign<RefCell<files::PinnedDir>>, leaf: String| {
            dir.borrow()
                .delete(Path::new(&leaf))
                .map_err(|e| format!("{leaf}: {e}"))
        };
        /// Fsync the pinned directory descriptor DIR.
        "(pinned-dir-sync! dir)" => |dir: Foreign<RefCell<files::PinnedDir>>| {
            dir.borrow().sync().map_err(|e| e.to_string())
        };
        /// Try to acquire an exclusive non-blocking lock on pinned directory DIR.
        /// Returns #t if acquired, #f if another open handle holds the lock.
        "(pinned-dir-try-lock! dir)" => |dir: Foreign<RefCell<files::PinnedDir>>| {
            dir.borrow().try_lock().map_err(|e| e.to_string())
        };
        /// Read a regular UTF-8 file at PATH bounded by MAX-BYTES without blocking on FIFOs.
        "(read-regular-file path max-bytes)" => |path: String, max_bytes: usize| files::read_regular_file(Path::new(&path), max_bytes).map_err(|e| format!("{path}: {e}"));
        /// Read RELATIVE confined beneath canonical ROOT as a regular UTF-8 file bounded by MAX-BYTES.
        /// Opens ROOT via no-follow traversal; returns #f only when the direct entry does not exist.
        /// Symlinked roots, escapes, dangling symlinks, non-regular files, and oversized files raise an error.
        "(read-confined-file root relative max-bytes)" => |root: String, relative: String, max_bytes: usize| files::read_confined_file(Path::new(&root), Path::new(&relative), max_bytes).map_err(|e| format!("{relative}: {e}"));
        /// Read RELATIVE beneath canonical ROOT as a regular UTF-8 file bounded by MAX-BYTES, refusing all symlinks.
        /// Opens ROOT and every component of RELATIVE with O_NOFOLLOW and validates the opened descriptor.
        /// Returns #f when ROOT or RELATIVE is absent; symlinks, non-regular files, and oversized files raise an error.
        "(read-confined-file-nofollow root relative max-bytes)" => |root: String, relative: String, max_bytes: usize| files::read_confined_file_nofollow(Path::new(&root), Path::new(&relative), max_bytes).map_err(|e| format!("{relative}: {e}"));
    }
    vm.foreign_type_names.insert(std::any::type_name::<std::cell::RefCell<files::FileLock>>(), reader::intern("file-lock"));
    crate::natives! { vm;
        /// Try to acquire an exclusive lock on LOCK-LEAF in pinned DIR.
        /// Opens DIR without following symlinks (creating missing tail
        /// directories with mode 0700), opens LOCK-LEAF with O_NOFOLLOW and
        /// mode 0600, and returns a pinned lock handle or #f if already locked.
        "(file-try-lock-pinned dir lock-leaf)" => |vm: &mut Vm, a, _| {
            let dir = string(vm, arg(vm, a, 0), "file-try-lock-pinned")?;
            let lock_leaf = string(vm, arg(vm, a, 1), "file-try-lock-pinned")?;
            match files::try_lock_pinned(Path::new(&dir), Path::new(&lock_leaf)) {
                Ok(Some(lock)) => Ok(vm.make_foreign_raw(
                    std::rc::Rc::new(std::cell::RefCell::new(lock)),
                    std::any::type_name::<std::cell::RefCell<files::FileLock>>(),
                )),
                Ok(None) => Ok(Value::FALSE),
                Err(e) => Err(Error::new(format!("{dir}/{lock_leaf}: {e}")).with_kind(crate::vm::ErrorKind::File)),
            }
        };
        /// Read at most MAX-BYTES UTF-8 text from LEAF in LOCK's pinned directory.
        /// Refuses symlinks and non-regular files; returns #f if LEAF is absent.
        "(file-lock-read-text lock leaf max-bytes)" => |vm: &mut Vm, a, _| {
            let v = arg(vm, a, 0);
            let lock = vm.foreign_raw(v)
                .and_then(|(f, _)| f.clone().downcast::<std::cell::RefCell<files::FileLock>>().ok())
                .ok_or_else(|| type_error("file-lock-read-text", "file-lock", v))?;
            let leaf = string(vm, arg(vm, a, 1), "file-lock-read-text")?;
            let max_bytes = usize::try_from(crate::num::integer(arg(vm, a, 2), "file-lock-read-text")?)
                .map_err(|_| Error::new("file-lock-read-text: expected a non-negative integer"))?;
            match lock.borrow().read_text(Path::new(&leaf), max_bytes) {
                Ok(Some(text)) => Ok(vm.make_string_raw(&text)),
                Ok(None) => Ok(Value::FALSE),
                Err(e) => Err(Error::new(format!("{leaf}: {e}")).with_kind(crate::vm::ErrorKind::File)),
            }
        };
        /// Atomically write TEXT to private file LEAF in LOCK's pinned directory.
        /// Writes with mode 0600 and refuses symlinks and non-regular destinations.
        "(file-lock-replace-private! lock leaf text)" => |vm: &mut Vm, a, _| {
            let v = arg(vm, a, 0);
            let lock = vm.foreign_raw(v)
                .and_then(|(f, _)| f.clone().downcast::<std::cell::RefCell<files::FileLock>>().ok())
                .ok_or_else(|| type_error("file-lock-replace-private!", "file-lock", v))?;
            let leaf = string(vm, arg(vm, a, 1), "file-lock-replace-private!")?;
            let text = string(vm, arg(vm, a, 2), "file-lock-replace-private!")?;
            lock.borrow()
                .replace_private(Path::new(&leaf), &text)
                .map_err(|e| Error::new(format!("{leaf}: {e}")).with_kind(crate::vm::ErrorKind::File))?;
            Ok(Value::VOID)
        };
        /// Release file LOCK returned by `file-try-lock-pinned`.
        "(file-unlock lock)" => |vm: &mut Vm, a, _| {
            let v = arg(vm, a, 0);
            let lock = vm.foreign_raw(v)
                .and_then(|(f, _)| f.clone().downcast::<std::cell::RefCell<files::FileLock>>().ok())
                .ok_or_else(|| type_error("file-unlock", "file-lock", v))?;
            lock.borrow_mut().unlock();
            Ok(Value::VOID)
        };
    }
}
