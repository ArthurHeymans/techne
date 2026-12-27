//! Language step 7: code, globals, source text and JIT code of what is no
//! longer reachable are freed; what is retained stays safe.

use techne_vm::vm::Vm;

fn eval(vm: &mut Vm, src: &str) -> String {
    let v = vm.eval_source(src).unwrap_or_else(|e| panic!("{src}: {e}"));
    vm.repr(&v)
}

#[test]
fn redefinitions_free_the_code_they_replace() {
    let mut vm = Vm::new();
    let mut live = Vec::new();
    for i in 0..1000 {
        eval(&mut vm, &format!("(define (f x) (let ((g (lambda (y) (+ x y {i})))) (g \"a string {i}\")))"));
        if i % 100 == 99 {
            vm.full_collect();
            live.push((vm.live_codes(), vm.live_files()));
        }
    }
    assert!(live.windows(2).all(|w| w[1] == w[0]), "codes and files: {live:?}");
}

/// Closures name their code by id, and freed ids are reused: a kept
/// closure must still resolve to its own code after the codes around
/// it died and their slots were taken by new compilations, in the
/// interpreter and in compiled code (which resolves ids through the
/// code table). A stale id here would call the wrong function. The
/// churn is genuinely discarded code (results dropped, one global
/// redefined), and reclamation of it is asserted, not assumed; the
/// kept closures are held three ways: host roots, a weak table's
/// value (ephemeron shading), and a suspended task's frame.
#[test]
fn kept_closures_survive_code_slot_reuse() {
    for jit in [None, Some(1)] {
        let mut vm = Vm::new();
        vm.set_jit(jit);
        // Kept closures with distinct bodies, rooted from Rust.
        let kept: Vec<_> = (0..8).map(|i| vm.eval_source(&format!("(lambda (x) (+ (* x {i}) {i}))")).unwrap()).collect();
        // One kept only as a weak table's value, its key a global.
        eval(
            &mut vm,
            "(define weak (make-weak-hash-table)) (define key (list 'key)) \
             (hash-table-set! weak key (lambda (x) (+ x 1000)))",
        );
        // One on a suspended task's stack.
        eval(&mut vm, "(define sleeper (spawn (lambda () (let ((f (lambda (x) (* x 3)))) (sleep 60) (f 14)))))");
        vm.run_tasks_for(std::time::Duration::from_millis(5)).unwrap();
        vm.full_collect();
        let live0 = vm.live_codes();
        // Churn: discarded compilations and one redefined global, so
        // slots free and are reused by later compilations.
        for i in 0..300 {
            vm.eval_source(&format!("((lambda (f) (f {i})) (lambda (x) (let ((g (lambda (y) (+ x y)))) (g 1))))")).unwrap();
            vm.eval_source(&format!("(define churn (lambda (x) (+ x {i})))")).unwrap();
            if i % 50 == 49 {
                vm.full_collect();
            }
        }
        vm.full_collect();
        assert!(vm.live_codes() <= live0 + 40, "churn codes not reclaimed: {} > {live0} + 40 (jit {jit:?})", vm.live_codes());
        // Each kept closure still computes its own function, called in
        // a hot loop so the JIT (when on) compiles the calls.
        for (i, f) in kept.iter().enumerate() {
            vm.set_global(&format!("kept-{i}"), f).unwrap();
            let got = eval(&mut vm, &format!("(do ((k 0 (+ k 1)) (acc 0 (kept-{i} acc))) ((= k 30) acc))"));
            let want = (0..30).fold(0i128, |acc, _| acc * i as i128 + i as i128);
            assert_eq!(got, want.to_string(), "closure {i} (jit {jit:?})");
        }
        assert_eq!(eval(&mut vm, "((hash-table-ref weak key) 1)"), "1001", "weak-table closure (jit {jit:?})");
        assert_eq!(eval(&mut vm, "(task-join sleeper)"), "42", "suspended-task closure (jit {jit:?})");
    }
}

/// What a VM holds that reclamation must bound: codes, globals, modules,
/// source files, the bytes held besides the heap and the JIT, JIT arenas,
/// the bytes of JIT code and old-generation words.
fn sizes(vm: &mut Vm) -> [usize; 8] {
    vm.full_collect();
    // Arenas are freed on the compiler thread, after the releases sent now.
    std::thread::sleep(std::time::Duration::from_millis(20));
    let held = vm.held();
    [
        vm.live_codes(),
        vm.live_globals(),
        vm.live_modules(),
        vm.live_files(),
        held.other,
        vm.live_jit_arenas(),
        held.jit,
        vm.heap().old_words(),
    ]
}

const PACKAGE: &str = r#"
(define greeting "hello from the package")
(define (helper x) (* 2 x))
(define (work n)
  (let loop ((i 0) (acc 0))
    (if (= i n) acc (loop (+ i 1) (+ acc (helper i))))))
(define (make-counter)
  (let ((n 0))
    (lambda () (set! n (+ n 1)) (list n (helper n) greeting))))
"#;

#[test]
fn load_use_unload_cycles_plateau_and_retained_closures_stay_safe() {
    // Compiling in the background, the JIT's state grows when a larger
    // function is compiled, at times the load of the host decides.
    cycles(Vm::new(), 1 << 20);
}

#[test]
fn cycles_with_everything_compiled() {
    let mut vm = Vm::new();
    vm.set_jit(Some(1));
    cycles(vm, 64 << 10);
}

/// Cycles of loading, using and unloading a package; what is held besides
/// the heap and the JIT levels off within `slack` bytes.
fn cycles(mut vm: Vm, slack: usize) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pkg.scm");
    std::fs::write(&path, PACKAGE).unwrap();
    let load = format!("(load-package 'pkg {:?})", path.display().to_string());
    let module = "(package-module (find-package 'pkg))";
    eval(&mut vm, &load);
    // A closure of the first generation, kept past every unload.
    eval(&mut vm, &format!("(define kept (eval '(make-counter) {module}))"));
    assert_eq!(eval(&mut vm, "(kept)"), r#"(1 2 "hello from the package")"#);
    eval(&mut vm, "(unload-package 'pkg)");
    // Shared package/evaluation helpers can cross their default JIT hotness
    // threshold late, retaining a larger compiler workspace independently
    // of package generations. Under CPU contention that step used to land
    // between the early and late samples. Warm those helpers first; retain
    // the same 2000 measured cycles, eight samples and all memory tolerances.
    let warmup = 2000;
    let mut samples = Vec::new();
    for i in 1..=warmup + 2000 {
        eval(&mut vm, &load);
        assert_eq!(eval(&mut vm, &format!("(eval '(work 2000) {module})")), "3998000");
        eval(&mut vm, "(unload-package 'pkg)");
        if i > warmup && (i - warmup) % 250 == 0 {
            samples.push(sizes(&mut vm));
        }
    }
    assert_eq!(eval(&mut vm, "(kept)"), r#"(2 4 "hello from the package")"#);
    let first = samples[0];
    assert!(samples.iter().all(|s| s[..4] == first[..4]), "codes, globals, modules, files: {samples:?}");
    // What is held besides, JIT arenas and the heap level off: a sample of
    // the second half holds no more than the first did, give or take the
    // arenas of compilations in flight and their code, at most a page or
    // two per function. A sample may catch compilations in flight (as
    // many as a slow host lets pile up); a leak raises every sample after
    // it, an arena a cycle at least, each generation's apart. Long-lived
    // codes queued for the JIT late hold a copy of their instructions from
    // then on, and the heap may grow a table early on.
    let level = |i: usize, slack: usize| {
        let (early, late) = samples.split_at(samples.len() / 2);
        late.iter().map(|s| s[i]).min().unwrap() <= early.iter().map(|s| s[i]).max().unwrap() + slack
    };
    assert!(
        level(4, slack) && level(5, 8) && level(6, 2 << 20) && level(7, 0),
        "bytes held besides, JIT arenas and bytes, old words: {samples:?}"
    );
    // Once the closure goes, so does the first generation.
    eval(&mut vm, "(set! kept #f)");
    let after = sizes(&mut vm);
    assert!(after[0] < first[0] && after[1] < first[1], "{after:?} after dropping the closure, {first:?} before");
}

/// A continuation keeps what it goes on in as a closure does: entered after
/// its package is unloaded it still runs, and dropped it frees the package,
/// though it is reachable from its own frames.
#[test]
fn a_continuation_outlives_its_package_and_frees_it() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pkg.scm");
    std::fs::write(
        &path,
        "(define (helper x) (* 2 x))
         (define (work keep) (let ((own #f)) (let ((v (call/cc (lambda (k) (set! own k) (keep k) 1)))) (if own (helper v)))))",
    )
    .unwrap();
    for jit in [None, Some(1)] {
        let mut vm = Vm::new();
        vm.set_jit(jit);
        eval(&mut vm, &format!("(load-package 'pkg {:?})", path.display().to_string()));
        eval(
            &mut vm,
            "(define m (package-module (find-package 'pkg)))
             (define results '())
             (define kept #f)
             (define weak (make-weak-hash-table))
             (hash-table-set! weak (eval 'helper m) #t)
             (define (run work) (set! results (cons (work (lambda (k) (set! kept k))) results)))
             (run (eval 'work m))
             (unload-package 'pkg)
             (collect-garbage 'full)",
        );
        eval(&mut vm, "(kept 21)");
        eval(&mut vm, "(collect-garbage 'full) (kept 50)");
        assert_eq!(eval(&mut vm, "results"), "(100 42 2)");
        assert_eq!(eval(&mut vm, "(collect-garbage 'full) (hash-table-count weak)"), "1");
        assert_eq!(eval(&mut vm, "(set! kept #f) (collect-garbage 'full) (hash-table-count weak)"), "0", "jit={jit:?}");
    }
}

/// A continuation taken in what `eval` or `eval-source` evaluates goes on in
/// that very module, once a package of the same name is loaded in its place
/// too, and keeps it.
#[test]
fn a_continuation_of_eval_goes_on_in_its_module() {
    for call in ["(eval '((vector-ref hook 0)) m)", "(eval-source \"((vector-ref hook 0))\" m \"hook.scm\")"] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("pkg.scm");
        let load = format!("(load-package 'pkg {:?})", path.display().to_string());
        let mut vm = Vm::new();
        std::fs::write(&path, "(define version 1) (define hook (vector #f))").unwrap();
        eval(&mut vm, &load);
        let taken = "(define m (package-module (find-package 'pkg)))
             (define kept #f) (define seen '())
             (define (look) (call/cc (lambda (k) (set! kept k))) (set! seen (cons (eval 'version) seen)))
             (vector-set! (eval 'hook m) 0 look)";
        eval(&mut vm, &format!("{taken} {call}"));
        std::fs::write(&path, "(define version 2)").unwrap();
        eval(&mut vm, &load);
        eval(&mut vm, "(collect-garbage 'full) (kept #f)");
        assert_eq!(eval(&mut vm, "seen"), "(1 1)", "{call}");
    }
}

#[test]
fn why_a_retired_generation_is_retained() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pkg.scm");
    std::fs::write(&path, PACKAGE).unwrap();
    let mut vm = Vm::new();
    eval(&mut vm, &format!("(load-package 'pkg {:?})", path.display().to_string()));
    // A weak table holds the package's helper without keeping it.
    eval(
        &mut vm,
        "(define m (package-module (find-package 'pkg)))
         (define kept (eval '(make-counter) m))
         (define weak (make-weak-hash-table))
         (hash-table-set! weak (eval 'helper m) #t)
         (unload-package 'pkg)
         (collect-garbage 'full)
         (define (helper) (car (hash-table-keys weak)))",
    );
    let why = eval(&mut vm, "(why-retained (helper))");
    for step in ["the global kept of user", "the code of lambda", "global helper of", "(retired), which lambda uses"] {
        assert!(why.contains(step), "{step} in {why}");
    }
    eval(&mut vm, "(set! kept #f)");
    let why = eval(&mut vm, "(why-retained (helper))");
    assert!(!why.contains("kept"), "only what asking used is left: {why}");
    assert_eq!(eval(&mut vm, "(collect-garbage 'full) (hash-table-count weak)"), "0");
}

/// A constant in the nursery when its code is compiled (here the closure
/// an inlined call is guarded by) is kept current as the collector moves
/// it: the guard does not match whatever comes to live at its old place.
#[test]
fn constants_move_with_their_objects() {
    for jit in [None, Some(1)] {
        let mut vm = Vm::new();
        vm.set_jit(jit);
        vm.eval_in(techne_vm::vm::ROOT_MODULE, "root.scm", "(define (rootmap f x) (f x))").unwrap();
        eval(&mut vm, "(define (caller) (rootmap (lambda (y) 42) 0))");
        assert_eq!(eval(&mut vm, "(caller)"), "42");
        vm.collect();
        vm.eval_in(techne_vm::vm::ROOT_MODULE, "root.scm", "(define (rootmap f x) 999)").unwrap();
        assert_eq!(eval(&mut vm, "(caller)"), "999", "jit {jit:?}");
    }
}

/// A macro imported from a retired package keeps that package's bindings,
/// which its expansions refer to.
#[test]
fn an_imported_macro_keeps_its_module() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("macros.scm");
    std::fs::write(&path, "(define secret 42) (define-syntax reveal (syntax-rules () ((_) secret))) (provide reveal)").unwrap();
    let mut vm = Vm::new();
    eval(&mut vm, &format!("(load-package 'macros {:?})", path.display().to_string()));
    eval(&mut vm, &format!("(require {:?})", path.display().to_string()));
    eval(&mut vm, "(unload-package 'macros)");
    vm.full_collect();
    // Other modules may take the freed slots.
    eval(&mut vm, "(define secret 0)");
    assert_eq!(eval(&mut vm, "(reveal)"), "42");
}

/// Where a macro is defined is kept by value: its file's slot may go to
/// another file.
#[test]
fn a_macro_remembers_its_file() {
    let mut vm = Vm::new();
    vm.eval_in(techne_vm::vm::USER_MODULE, "macro-definition.scm", "\n(define-syntax twice (syntax-rules () ((_ e) (begin e e))))")
        .unwrap();
    vm.full_collect();
    vm.eval_in(techne_vm::vm::USER_MODULE, "unrelated.scm", "(define x 1)").unwrap();
    let d = vm.describe_name(techne_vm::vm::USER_MODULE, "twice");
    assert_eq!((d.file.as_deref(), d.line), (Some("macro-definition.scm"), 2));
}

/// A macro that a package's macro defined elsewhere keeps the package's
/// bindings its rules refer to, also once the package is reloaded.
#[test]
fn a_macro_made_by_a_macro_keeps_its_modules() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("maker.scm");
    std::fs::write(
        &path,
        "(define secret 42)
         (define-syntax define-revealer
           (syntax-rules () ((_ name) (define-syntax name (syntax-rules () ((_) (list secret)))))))
         (provide define-revealer)",
    )
    .unwrap();
    let mut vm = Vm::new();
    let (load, require) =
        (format!("(load-package 'maker {:?})", path.display().to_string()), format!("(require {:?})", path.display().to_string()));
    eval(&mut vm, &load);
    eval(&mut vm, &require);
    eval(&mut vm, "(define-revealer reveal)");
    assert_eq!(eval(&mut vm, "(reveal)"), "(42)");
    eval(&mut vm, &load);
    eval(&mut vm, &require);
    vm.full_collect();
    eval(&mut vm, "(define secret 0)");
    assert_eq!(eval(&mut vm, "(reveal)"), "(42)");
}

/// Source text evaluated a form at a time stays while its evaluation does,
/// also across waits, and goes once that is over, finished or killed.
#[test]
fn source_evaluated_in_tasks_is_freed() {
    let mut vm = Vm::new();
    eval(
        &mut vm,
        "(define (evaluating i) (eval-source (string-append \"(define v \" (number->string i) \") (sleep 100000)\") \"user\" \"f.scm\"))",
    );
    let mut live = Vec::new();
    for _ in 0..20 {
        // Ten evaluations wait, are killed, then ten finish.
        eval(&mut vm, "(define ts (map (lambda (i) (spawn (lambda () (evaluating i)))) (iota 10))) (sleep 1) (for-each task-kill ts)");
        eval(&mut vm, "(for-each (lambda (i) (eval-source \"(define w 1) w\" \"user\" \"g.scm\")) (iota 10))");
        vm.full_collect();
        eval(&mut vm, "(eval-source \"1\" \"user\" \"h.scm\")");
        live.push(vm.live_files());
    }
    assert!(live[19] <= live[4], "{live:?}");
    // Tasks the host runs, outside any evaluation of its own.
    let f = vm.eval_source("(lambda () (eval-source \"(define z 1) z\" \"user\" \"host.scm\"))").unwrap();
    let mut live = Vec::new();
    for _ in 0..20 {
        vm.spawn(&f);
        vm.run_tasks().unwrap();
        vm.full_collect();
        eval(&mut vm, "(eval-source \"1\" \"user\" \"h.scm\")");
        live.push(vm.live_files());
    }
    assert!(live[19] <= live[4], "host-driven: {live:?}");
}

/// The current module of a task waiting, and the module source text is
/// evaluated in, stay while they are used: a package unloaded meanwhile
/// is retired, not freed.
#[test]
fn modules_tasks_wait_in_stay() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pkg.scm");
    std::fs::write(&path, PACKAGE).unwrap();
    let mut vm = Vm::new();
    eval(&mut vm, &format!("(load-package 'pkg {:?})", path.display().to_string()));
    let src = "(define m (package-module (find-package 'pkg)))
               (eval '(define go (make-channel 2)) \"root\")
               (define in-module-task (spawn (lambda () (in-module m) (channel-recv go) (eval '(helper 7)))))
               (define forms-task (spawn (lambda () (eval-source \"(channel-recv go) (helper 8)\" m \"f.scm\"))))
               (sleep 1)
               (unload-package 'pkg)
               (collect-garbage 'full)
               (eval '(define (helper x) 'not-the-package's))
               (collect-garbage 'full)
               (channel-send go #t) (channel-send go #t)
               (list (task-join in-module-task) (task-join forms-task))";
    assert_eq!(eval(&mut vm, src), "(14 16)");
}

/// `eval` restores the very module that was current, not the module its
/// name names by then: a task in a package's first generation stays there
/// once the second is published.
#[test]
fn eval_restores_the_module_not_its_name() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pkg.scm");
    std::fs::write(&path, PACKAGE).unwrap();
    let mut vm = Vm::new();
    let load = format!("(load-package 'pkg {:?})", path.display().to_string());
    eval(&mut vm, &load);
    eval(
        &mut vm,
        "(eval '(define go (make-channel 2)) \"root\")
         (define t (spawn (lambda ()
           (in-module (package-module (find-package 'pkg)))
           (channel-recv go)
           (let* ((a (eval '(helper 7))) (b (eval '(helper 8)))) (list a b))))) (sleep 1)",
    );
    std::fs::write(&path, PACKAGE.replace("(* 2 x)", "(* 3 x)")).unwrap();
    eval(&mut vm, &load);
    assert_eq!(eval(&mut vm, "(eval '(helper 7) (package-module (find-package 'pkg)))"), "21");
    assert_eq!(eval(&mut vm, "(collect-garbage 'full) (channel-send go #t) (task-join t)"), "(14 16)");
}

/// A package load killed half way leaves no staging behind: the next
/// package stages, from Scheme or from Rust.
#[test]
fn a_package_load_killed_is_given_up() {
    let dir = tempfile::tempdir().unwrap();
    let (stuck, ok) = (dir.path().join("stuck.scm"), dir.path().join("ok.scm"));
    std::fs::write(&stuck, "(sleep 100000)").unwrap();
    std::fs::write(&ok, PACKAGE).unwrap();
    let mut vm = Vm::new();
    eval(
        &mut vm,
        &format!("(define t (spawn (lambda () (load-package 'stuck {:?})))) (sleep 5) (task-kill t)", stuck.display().to_string()),
    );
    vm.stage_package(&ok).unwrap();
    vm.discard_staged();
    eval(
        &mut vm,
        &format!("(define t (spawn (lambda () (load-package 'stuck {:?})))) (sleep 5) (task-kill t)", stuck.display().to_string()),
    );
    assert_eq!(eval(&mut vm, &format!("(load-package 'ok {:?})", ok.display().to_string())), "1");
}

/// A package generation loaded from Scheme and unloaded goes at the next
/// collection: the forms it was loaded from let it go when done, not only
/// once the collector finds them unreachable.
#[test]
fn unloaded_generations_go_at_the_next_collection() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pkg.scm");
    std::fs::write(&path, PACKAGE).unwrap();
    let mut vm = Vm::new();
    let cycle = format!("(load-package 'pkg {:?}) (unload-package 'pkg)", path.display().to_string());
    eval(&mut vm, &cycle);
    vm.full_collect();
    let before = vm.live_modules();
    for _ in 0..50 {
        eval(&mut vm, &cycle);
    }
    vm.full_collect();
    assert!(vm.live_modules() <= before + 1, "{} modules, {before} before", vm.live_modules());
}

/// Codes go only in a full collection, which forms that allocate nothing
/// never come to: past a number of live codes, one is run between forms.
#[test]
fn codes_of_forms_that_allocate_nothing_are_collected() {
    let mut vm = Vm::new();
    eval(&mut vm, "(define x 1)");
    for _ in 0..100_000 {
        vm.eval_source("x").unwrap();
    }
    assert!(vm.live_codes() < 70_000, "{} codes live", vm.live_codes());
}
