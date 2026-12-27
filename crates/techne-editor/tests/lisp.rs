//! Host-managed multi-world editor Lisp tests.
//! Single-world editor suites under `lisp/editor/tests/*.scm` run via `techne test`.

/// Independent attached editor worlds share only a private on-disk store across install, restore, and rollback.
#[test]
fn installed_packages() {
    let dir = tempfile::tempdir().unwrap();
    let suite = techne_editor::runtime::lisp_dir().join("tests/packages/install.scm");
    for phase in ["install-and-use", "restore-offline", "rollback-offline"] {
        let mut rt = techne_editor::runtime::Runtime::with_document(techne_text::Document::new(""), "emacs").unwrap();
        rt.eval(&format!("(require {:?})", suite.display().to_string())).unwrap();
        assert_eq!(rt.eval(&format!("({phase} {:?})", dir.path().display().to_string())).unwrap(), "0", "{phase}");
    }
}

/// `setup_user_session` restores the active package world (respecting `$TECHNE_PACKAGE_STORE`) before `init.scm` runs.
#[test]
fn startup_restores_packages_before_init() {
    if std::env::var_os("TECHNE_STARTUP_TEST_CHILD").is_some() {
        let mut rt = techne_editor::runtime::Runtime::with_document(techne_text::Document::new(""), "emacs").unwrap();
        rt.setup_user_session();
        assert_eq!(rt.eval("(begin (import (techne editor)) ((command 'startup-cmd) (current-session) 1))").unwrap(), "ok-from-pkg");
        return;
    }

    let tmp = tempfile::tempdir().unwrap();
    let xdg_data = tmp.path().join("data");
    let xdg_config = tmp.path().join("config");
    let xdg_state = tmp.path().join("state");
    let custom_store = tmp.path().join("custom-store");
    let result_file = tmp.path().join("init-result.scm");
    let repo = tmp.path().join("startup-repo");
    std::fs::create_dir_all(&repo).unwrap();
    std::fs::write(
        repo.join("techne-package.scm"),
        "(package (acme startup-pkg) (version \"0.1.0\") (editor \"entry.scm\" (commands (startup-cmd \"Startup cmd.\"))))\n",
    )
    .unwrap();
    std::fs::write(repo.join("entry.scm"), "(import (techne editor))\n(define-command (startup-cmd s n) \"Startup cmd.\" 'ok-from-pkg)\n")
        .unwrap();
    for args in [
        &["init", "--quiet"][..],
        &["add", "."][..],
        &["-c", "user.name=Test", "-c", "user.email=test@example.org", "-c", "commit.gpgSign=false", "commit", "-qm", "v1"][..],
        &["branch", "-M", "main"][..],
    ] {
        let st = std::process::Command::new("git").current_dir(&repo).args(args).status().unwrap();
        assert!(st.success(), "git {:?} failed", args);
    }

    // Install into the default packages directory under xdg_data, using custom_store.
    let pkg_dir = xdg_data.join("techne/packages");
    {
        let mut rt = techne_editor::runtime::Runtime::with_document(techne_text::Document::new(""), "emacs").unwrap();
        let form = format!(
            "(begin (import (techne package-install)) (package-install! '(local {:?} (branch \"main\")) #:directory {:?} #:store {:?}))",
            repo.display().to_string(),
            pkg_dir.display().to_string(),
            custom_store.display().to_string(),
        );
        assert_eq!(rt.eval(&form).unwrap(), "(acme startup-pkg)");
    }

    // Write init.scm that verifies the package command is already advertised and repeat restore is harmless.
    let init_dir = xdg_config.join("techne");
    std::fs::create_dir_all(&init_dir).unwrap();
    let init_src = format!(
        "(import (scheme base) (scheme file) (scheme write) (techne editor) (techne package-install))\n\
         (let ((seen (procedure? (command 'startup-cmd)))\n\
               (rep (package-restore!)))\n\
           (call-with-output-file {:?} (lambda (p) (write (list seen rep) p))))\n",
        result_file.display().to_string(),
    );
    std::fs::write(init_dir.join("init.scm"), init_src).unwrap();

    // Run setup_user_session in a clean child process with isolated XDG and TECHNE_PACKAGE_STORE.
    let out = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "startup_restores_packages_before_init", "--nocapture"])
        .env("TECHNE_STARTUP_TEST_CHILD", "1")
        .env("XDG_DATA_HOME", &xdg_data)
        .env("XDG_CONFIG_HOME", &xdg_config)
        .env("XDG_STATE_HOME", &xdg_state)
        .env("TECHNE_PACKAGE_STORE", &custom_store)
        .env_remove("TECHNE_NO_INIT")
        .env_remove("DIRENV_DIR")
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "child failed:\nstdout:\n{}\nstderr:\n{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(std::fs::read_to_string(&result_file).unwrap(), "(#t ((acme startup-pkg)))");
}
