//! `techne run FILE` and `techne repl` (or the `techne-vm` binary): run a
//! Scheme file, or start a REPL without one.

use std::{
    path::{Path, PathBuf},
    process::ExitCode,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicI32, Ordering},
    },
};

use crate::vm::Vm;

/// Run the file ARGS names, its other arguments being its `(command-line)`
/// after it; or, with no arguments, the REPL on the terminal.
pub fn main(mut args: Vec<String>) -> ExitCode {
    let profile = args.first().is_some_and(|s| s == "--profile");
    if profile {
        args.remove(0);
    }
    if args.first().is_some_and(|s| s == "--") {
        args.remove(0);
    }
    main_with(args, |vm| if profile { install_profile(vm) } else { Ok(()) })
}

/// Options controlling how [`run_with`] resolves a script's package world.
#[derive(Default, Clone, Debug)]
pub struct RunOptions {
    /// Require and verify `techne.lock` strictly offline before running.
    pub locked: bool,
    /// Explicit package root directory instead of searching above the script.
    pub package_dir: Option<PathBuf>,
    /// Override the content-addressed package store directory.
    pub store_dir: Option<PathBuf>,
}

/// [`main`], in a world SETUP has added to: the other crates' natives,
/// for a command that has them.
pub fn main_with(args: Vec<String>, setup: impl FnOnce(&mut Vm) -> Result<(), crate::vm::Error>) -> ExitCode {
    run_with_grants(args, crate::vm::Grants::ALL, RunOptions::default(), setup)
}

/// Give a trusted script access to aggregate diagnostics. Enabling host
/// counters alone never authorizes Scheme to inspect the world.
pub fn install_profile(vm: &mut Vm) -> Result<(), crate::vm::Error> {
    check_profile_access(vm)?;
    vm.enable_diagnostics()?;
    vm.register_fn_vm("profile-snapshot", profile_snapshot);
    Ok(())
}

fn check_profile_access(vm: &Vm) -> Result<(), crate::vm::Error> {
    if vm.grants() != crate::vm::Grants::ALL || vm.clock_coarsened() {
        return Err(crate::vm::Error::new("--profile requires a trusted world with an unrestricted clock"));
    }
    Ok(())
}

fn profile_snapshot(vm: &mut Vm) -> Result<Vec<Vec<crate::api::Value>>, crate::vm::Error> {
    use crate::{
        api::Value,
        vm::{Error, PAUSE_US},
    };
    check_profile_access(vm)?;
    // Freeze before allocating any Scheme values: even a read can collect.
    let d = vm.diagnostics().ok_or_else(|| Error::new("profile-snapshot: diagnostics disabled"))?;
    let mut field = |key: &str, values: &[u64]| -> Result<Vec<Value>, Error> {
        let mut row = vec![Value::symbol(key)];
        for &n in values {
            row.push(vm.make_int(i64::try_from(n).map_err(|_| Error::new("profile-snapshot: counter overflow"))?)?);
        }
        Ok(row)
    };

    Ok(vec![
        field("pause-us-below", &PAUSE_US)?,
        field("regular", &d.regular)?,
        field("full", &d.full)?,
        field("native-returns", &[d.native_returns])?,
        field("slow-steps", &[d.slow_steps])?,
        field("entry-misses", &[d.entry_misses])?,
        field("compiler-results", &[d.compiler_results])?,
        field("compiler-us", &[u64::try_from(d.compiler_time.as_micros()).unwrap_or(u64::MAX)])?,
    ])
}

#[test]
fn host_counters_do_not_grant_scheme_access() {
    let mut vm = Vm::new();
    vm.enable_diagnostics().unwrap();
    assert!(vm.eval_source("(profile-snapshot)").is_err());
    // Like other CLI natives, install before compiling any user code.
    let mut vm = Vm::new();
    install_profile(&mut vm).unwrap();
    let counts = vm.eval_source("(begin (collect-garbage 'full) (apply + (cdr (assq 'full (profile-snapshot)))))").unwrap();
    assert_eq!(vm.repr(&counts), "1");
    vm.set_clock_resolution(std::time::Duration::from_millis(1));
    assert!(vm.eval_source("(profile-snapshot)").is_err());
    vm.set_clock_resolution(std::time::Duration::from_micros(1));
    vm.set_grant(crate::vm::Capability::Clock, false);
    assert!(vm.eval_source("(profile-snapshot)").is_err());
    assert!(install_profile(&mut vm).is_err());
}

fn diagnostics(vm: &mut Vm) -> Result<(), crate::vm::Error> {
    if std::env::var_os("TECHNE_JIT_STATS").is_some() {
        vm.start_diagnostics(crate::vm::jit_stats::Detail::Sites)?;
    }
    Ok(())
}

/// [`main_with`] with explicit package resolution [`RunOptions`].
pub fn run_with(args: Vec<String>, options: RunOptions, setup: impl FnOnce(&mut Vm) -> Result<(), crate::vm::Error>) -> ExitCode {
    run_with_grants(args, crate::vm::Grants::ALL, options, setup)
}

/// [`main_with`], with explicit capability GRANTS on the world.
pub fn main_with_grants(
    args: Vec<String>,
    grants: crate::vm::Grants,
    setup: impl FnOnce(&mut Vm) -> Result<(), crate::vm::Error>,
) -> ExitCode {
    run_with_grants(args, grants, RunOptions::default(), setup)
}

/// [`main_with_grants`] with explicit package resolution [`RunOptions`].
pub fn run_with_grants(
    args: Vec<String>,
    grants: crate::vm::Grants,
    options: RunOptions,
    setup: impl FnOnce(&mut Vm) -> Result<(), crate::vm::Error>,
) -> ExitCode {
    let mut vm = Vm::with_grants(grants);
    if let Err(e) = diagnostics(&mut vm).and_then(|()| setup(&mut vm)) {
        eprintln!("{e}");
        return ExitCode::FAILURE;
    }

    let file = args.first().cloned();
    let stopped = signals(vm.interrupt_handle(), file.is_some());
    crate::stdlib::set_command_line(args);
    let result = match file {
        Some(path) => {
            let prepare = prepare_package(&mut vm, Path::new(&path), &options, grants);
            prepare.and_then(|()| vm.eval_file(Path::new(&path)).map(|_| ()))
        }
        None => {
            crate::repl::run(&mut vm);
            Ok(())
        }
    };
    vm.flush();
    vm.report_jit_stats();
    if std::env::var_os("TECHNE_GC_STATS").is_some() {
        eprintln!("{:?}", vm.heap().stats);
    }
    #[cfg(feature = "allocation-census")]
    if let Some(census) = vm.heap().allocation_census() {
        eprintln!("allocation-census: {census:?}");
    }
    // The process ends here: freeing the world object by object (its
    // symbols, codes, heap blocks) would only delay the exit.
    std::mem::forget(vm);
    // A script the signal stopped, its cleanup done, ends as one a signal
    // ended: 128 and the signal, as a shell says, saying nothing. One that
    // caught it ends as it chose to: its own exit, success, or its error.
    let signal = stopped.load(Ordering::SeqCst);
    if signal != 0
        && let Err(e) = &result
        && e.exit_code().is_none()
        && e.msg == crate::vm::INTERRUPTED
    {
        return ExitCode::from((128 + signal) as u8);
    }
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) if e.exit_code().is_some() => ExitCode::from(e.exit_code().unwrap_or(1) as u8),
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}

/// Run a Scheme test file directly at top level (preserving async suspension
/// and package resolution), passing the opaque `TECHNE_TEST_CONFIG` string
/// and any load error into `(techne test)` without requiring Scheme's
/// `Environment` or `Loading` grants.
pub fn main_test_worker(
    args: Vec<String>,
    grants: crate::vm::Grants,
    setup: impl FnOnce(&mut Vm) -> Result<(), crate::vm::Error>,
) -> ExitCode {
    main_test_worker_with_options(args, grants, RunOptions::default(), setup)
}

/// [`main_test_worker`] with explicit package resolution [`RunOptions`].
pub fn main_test_worker_with_options(
    args: Vec<String>,
    grants: crate::vm::Grants,
    options: RunOptions,
    setup: impl FnOnce(&mut Vm) -> Result<(), crate::vm::Error>,
) -> ExitCode {
    let mut vm = Vm::with_grants(grants);
    if let Err(e) = diagnostics(&mut vm).and_then(|()| setup(&mut vm)) {
        eprintln!("{e}");
        return ExitCode::FAILURE;
    }
    let Some(path) = args.first().cloned() else {
        eprintln!("techne run --test-worker: expected a test file path");
        return ExitCode::from(2);
    };
    let stopped = signals(vm.interrupt_handle(), true);
    crate::stdlib::set_command_line(args);

    let had_loading = grants.has(crate::vm::Capability::Loading);
    let config = std::env::var("TECHNE_TEST_CONFIG").unwrap_or_default();
    let test_scm = crate::library::lisp_dir().join("test.scm").to_string_lossy().into_owned();

    if !had_loading {
        vm.set_grant(crate::vm::Capability::Loading, true);
    }
    let finish_res = (|| {
        // Resolve these once in the trusted framework's module, and keep the
        // rooted values across evaluation of the test file.
        let module = vm.find_module(&test_scm)?;
        let begin = vm.eval_in(module, "<test worker>", "%test-worker-begin!")?;
        let set_load_error = vm.eval_in(module, "<test worker>", "%test-worker-set-load-error!")?;
        let finish = vm.eval_in(module, "<test worker>", "%test-worker-finish!")?;
        let config = vm.make_string(&config)?;
        vm.call(&begin, &[config])?;
        let pkg_res = prepare_package(&mut vm, Path::new(&path), &options, grants);
        if !had_loading {
            vm.set_grant(crate::vm::Capability::Loading, false);
        }

        let load_res = pkg_res.and_then(|()| vm.eval_file(Path::new(&path)));
        let load_error = match load_res {
            // The tests would go on in a world `emergency-exit` left as it
            // was, no cleanup run: that is an error too.
            Err(e) if e.kind != crate::vm::ErrorKind::Exit(0) => vm.make_string(&e.to_string())?,
            _ => crate::api::Value::FALSE,
        };
        vm.call(&set_load_error, &[load_error])?;
        vm.call(&finish, &[]).map(|_| ())
    })();
    vm.flush();
    vm.report_jit_stats();
    if std::env::var_os("TECHNE_GC_STATS").is_some() {
        eprintln!("{:?}", vm.heap().stats);
    }
    std::mem::forget(vm);
    let signal = stopped.load(Ordering::SeqCst);
    if signal != 0
        && let Err(e) = &finish_res
        && e.exit_code().is_none()
        && e.msg == crate::vm::INTERRUPTED
    {
        return ExitCode::from((128 + signal) as u8);
    }
    match finish_res {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}

/// Format a Rust string as a valid R7RS Scheme string literal.
///
/// Uses the VM reader's own serializer rather than Rust's `{:?}`, which emits
/// `\'` and `\u{...}` escapes that Scheme does not accept.
pub fn scheme_string_literal(s: &str) -> String {
    crate::reader::string_repr(s)
}

/// The directory of the package the file at PATH is in: the nearest one
/// above it holding a manifest, `techne-package.scm`.
pub fn package_root(path: &Path) -> Option<PathBuf> {
    let file = path.canonicalize().ok()?;
    file.ancestors().skip(1).find(|dir| dir.join("techne-package.scm").is_file()).map(Path::to_path_buf)
}

/// Make the package in DIR known to VM via `(techne package)`.
pub fn use_package_dir(vm: &mut Vm, dir: &Path) -> Result<(), crate::vm::Error> {
    let root = dir.canonicalize().map_err(|e| crate::vm::Error::new(format!("package directory {}: {e}", dir.display())))?;
    vm.find_module(&crate::library::lisp_dir().join("techne/package.sld").to_string_lossy())?;
    vm.eval_source(&format!(
        "((eval 'use-package-directory! (environment '(techne package))) {})",
        scheme_string_literal(&root.display().to_string())
    ))
    .map(|_| ())
}

/// Prepare package providers for PATH before user code runs.
///
/// When the target VM has reduced grants (for example `--locked --without files`),
/// verification runs in a short-lived helper VM and only the verified provider
/// map and import boundaries are copied onto `vm`, preserving `vm`'s immutable
/// grant set.
fn prepare_package(vm: &mut Vm, path: &Path, options: &RunOptions, grants: crate::vm::Grants) -> Result<(), crate::vm::Error> {
    use crate::vm::Capability;
    let run_on = |target: &mut Vm| {
        if options.locked {
            use_locked_package_of(target, path, options.package_dir.as_deref(), options.store_dir.as_deref())
        } else if let Some(pkg_dir) = options.package_dir.as_deref() {
            use_package_dir(target, pkg_dir)
        } else {
            use_package_of(target, path)
        }
    };
    if grants.has(Capability::Files) && grants.has(Capability::Loading) && grants.has(Capability::Environment) {
        run_on(vm)
    } else {
        let mut helper = Vm::new();
        run_on(&mut helper)?;
        vm.copy_package_registrations_from(&helper);
        Ok(())
    }
}

/// Make the package the file at PATH is in known to VM, with those it
/// depends on, as `(techne package)` reads its manifest: the file then
/// imports their libraries. A file in no package changes nothing, and
/// loads no code.
///
/// `(techne package)` is loaded from Techne's own Lisp
/// (`library::lisp_dir`), by its file: an import of it from here, which
/// is no file, would look in the working directory first, and run what a
/// `techne/package.sld` there says before the program asked for anything.
pub fn use_package_of(vm: &mut Vm, path: &Path) -> Result<(), crate::vm::Error> {
    let Some(root) = package_root(path) else { return Ok(()) };
    use_package_dir(vm, &root)
}

/// Verify `techne.lock` strictly offline and wire all locked packages into VM.
///
/// Loads `(techne lock)` directly from Techne's own Lisp directory (never CWD),
/// checks `techne.lock` against `techne-package.scm` and every locked package's
/// `tree-sha256` without running Git or touching the network, and registers
/// every package's library provider and direct import boundary.
pub fn use_locked_package_of(
    vm: &mut Vm,
    path: &Path,
    package_dir: Option<&Path>,
    store_dir: Option<&Path>,
) -> Result<(), crate::vm::Error> {
    let root = match package_dir {
        Some(dir) => dir.canonicalize().map_err(|e| crate::vm::Error::new(format!("package directory {}: {e}", dir.display())))?,
        None => package_root(path)
            .ok_or_else(|| crate::vm::Error::new(format!("techne run --locked: no techne-package.scm found for {}", path.display())))?,
    };
    if !root.join("techne-package.scm").is_file() {
        return Err(crate::vm::Error::new(format!("techne run --locked: no techne-package.scm in {}", root.display())));
    }
    vm.set_locked_libraries(true);
    vm.find_module(&crate::library::lisp_dir().join("techne/lock.sld").to_string_lossy())?;
    let root_lit = scheme_string_literal(&root.display().to_string());
    let call = match store_dir {
        Some(store) => {
            let abs_store = if store.is_absolute() {
                store.to_path_buf()
            } else {
                std::env::current_dir().map_err(|e| crate::vm::Error::new(format!("current directory: {e}")))?.join(store)
            };
            format!(
                "((eval 'use-locked-package! (environment '(techne lock))) {root_lit} #:store {})",
                scheme_string_literal(&abs_store.display().to_string())
            )
        }
        None => format!("((eval 'use-locked-package! (environment '(techne lock))) {root_lit})"),
    };
    vm.eval_source(&call).map(|_| ())
}

/// Watch the signals that ask this to stop, for the VM HANDLE interrupts.
///
/// Ctrl-C (SIGINT) interrupts the evaluation; a second one before that is
/// delivered (while a Rust native runs, say) exits. SIGTERM and SIGHUP
/// interrupt a SCRIPT too, so that it unwinds and its dynamic-wind
/// cleanup runs (call-with-process kills its process, say); a second of
/// them exits at once, cleanup or not. For a script, the last signal is
/// returned, to exit by if the interruption ends it. When no evaluation runs (the script is still being read, say),
/// there is nothing to unwind, and any of them exits. The REPL ends at
/// once on SIGTERM and SIGHUP, as before.
#[cfg(unix)]
fn signals(handle: crate::vm::InterruptHandle, script: bool) -> Arc<AtomicI32> {
    use signal_hook::consts::{SIGHUP, SIGINT, SIGTERM};
    let stopped = Arc::new(AtomicI32::new(0));
    let Ok(mut signals) = signal_hook::iterator::Signals::new([SIGINT, SIGTERM, SIGHUP]) else { return stopped };
    let seen = stopped.clone();
    let pending = AtomicBool::new(false);
    let terminated = AtomicBool::new(false);
    std::thread::spawn(move || {
        for signal in signals.forever() {
            if signal != SIGINT {
                // The REPL ends at once; a script on the second, even while
                // its cleanup runs.
                if !script || terminated.swap(true, Ordering::SeqCst) {
                    std::process::exit(128 + signal);
                }
            }
            // What a script ends by if the interruption ends it, Ctrl-C's
            // as SIGTERM's.
            if script {
                seen.store(signal, Ordering::SeqCst);
            }
            if pending.swap(true, Ordering::SeqCst) && handle.is_pending() {
                std::process::exit(128 + signal);
            }
            if !handle.interrupt() && script {
                std::process::exit(128 + signal);
            }
        }
    });
    stopped
}

/// Ctrl-C alone, where there are no Unix signals.
#[cfg(not(unix))]
fn signals(handle: crate::vm::InterruptHandle, _script: bool) -> Arc<AtomicI32> {
    let pending = AtomicBool::new(false);
    let _ = ctrlc::set_handler(move || {
        if pending.swap(true, Ordering::SeqCst) && handle.is_pending() {
            std::process::exit(130);
        }
        handle.interrupt();
    });
    Arc::new(AtomicI32::new(0))
}
