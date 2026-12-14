(import (techne) (techne test))
(test-file #:environment 'host)
(require "../../terminal-integration/paths.scm")

(define-test "one command can address local, remote home and remote absolute files"
  (assert-equal '("local" "cp" "local" "--" "local" "a b" "mount" "user@build:" "2222" "a\nb"
                  "mount" "other:/" "" "tmp/out")
                (shell-path-plan '("run" "cp" "--" "a b" "/ssh:user@build#2222:~/a\nb" "/ssh:other:/tmp/out"))))

(define-test "file operands round trip through the planner without splitting or expansion"
  ;; Deterministic cross product: the assertion identifies the exact failing name.
  (for-each
    (lambda (root)
      (for-each
        (lambda (a)
          (for-each
            (lambda (b)
              (let* ((name (string-append a b))
                     (arg (string-append "/ssh:user@build#2022:" root name)))
                (check arg
                       (list "local" "cp" "local" "--" "local" name "mount"
                             (if (equal? root "/") "user@build:/" "user@build:") "2022" name)
                       (shell-path-plan (list "run" "cp" "--" name arg)))))
            '(".txt" "'quoted'" "\nnext" " *" "$(pwd)" "界")))
        '("-flag" "a b" "home/" "#" "a:b" "λ")))
    '("~/" "/" "")))

(define-test "bad operands fail before a program or mount can start"
  (for-each (lambda (path) (assert-raises (shell-path-plan (list "run" "ls" path))))
            '("/ssh:-o:foo" "/ssh:build#22x:foo" "/ssh:build#65536:" "/ssh:build:~/../local"
              "/ssh:build|ssh:other:/etc" "/ssh:build" "/ssh::/" "/ssh:host:~other/")))

(define-test "a mount must not defeat rm's root protection"
  (for-each (lambda (path) (assert-raises (shell-path-plan (list "run" "/bin/rm" "-r" path))))
            '("/ssh:build:/" "/ssh:build:~/" "/ssh:build:" "/ssh:build://.//")))

(define-test "the shell bridge preserves argv and stops on a planning error"
  (define (invoke args)
    (call-with-process "sh" (cons (string-append (test-file-directory) "/../../terminal-integration/t.sh") args)
      (lambda (p) (list (process-wait p) (process-read p 'stdout)))
      #:environment (list (cons "TECHNE_SHELL_CLI" (test-executable)) (cons "TECHNE_LAST" "unused"))))
  (assert-equal '(0 "[a b][][$(pwd)]") (invoke '("run" "printf" "[%s]" "a b" "" "$(pwd)")))
  (assert-equal (list 2 (eof-object)) (invoke '("run" "printf" "not reached" "/ssh:-bad:/tmp"))))

(define-test "interactive startup keeps the user's rc and installs t before the first command"
  (call-with-temporary-directory
    (lambda (home)
      (call-with-output-file (string-append home "/.bashrc")
        (lambda (out) (display "startup_marker=ready\n" out)))
      (call-with-process "sh" (list (string-append (test-file-directory) "/../../terminal-integration/start.sh") "bash")
        (lambda (p)
          (process-write p "test \"$startup_marker\" = ready && t run true\nexit $?\n")
          (process-close-input p)
          (assert-equal 0 (process-wait p)))
        #:directory home
        #:environment `(("HOME" . ,home) ("TERM_PROGRAM" . "techne") ("NOSYSBASHRC" . "1")
                        ("TECHNE_SHELL_CLI" . ,(test-executable)) ("TECHNE_LAST" . "unused"))))))

(define-test "ls reads absolute symlink targets on their own host"
  (call-with-temporary-directory
    (lambda (home)
      (let ((plan (shell-path-plan '("run" "ls" "-al" "/ssh:box:~/"))))
        (assert-equal '("ssh" "-n" "-o" "BatchMode=yes" "--" "box") (take plan 6))
        (assert-equal 0 (call-with-process "ln" '("-s" "/nix/store/example" ".profile") process-wait #:directory home))
        (call-with-process "sh" (list "-c" (string-join (drop plan 6) " "))
          (lambda (p)
            (assert-equal 0 (process-wait p))
            (let read ((text ""))
              (let ((chunk (process-read p 'stdout)))
                (if (eof-object? chunk)
                    (assert-contains ".profile -> /nix/store/example" text)
                    (read (string-append text chunk))))))
          #:directory home)))))

(define-test "ls option values are not file operands"
  (define (where . args) (car (shell-path-plan (append '("run" "ls") args '("/ssh:box:~/src")))))
  (for-each (lambda (flag) (check flag "ssh" (where flag "*.o")))
            '("-I" "-alI" "--ignore" "--hide" "--sort" "--time-style" "-w" "-T"))
  (check "attached value still leaves local path" "local" (where "-I*.o" "here"))
  (check "after separator" "local" (where "--" "-I" "here"))
  (check "pattern is literal even in a mixed command"
         '("local" "ls" "local" "-I" "local" "/ssh:other:*.o" "local" "here" "mount" "box:" "" "src")
         (shell-path-plan '("run" "ls" "-I" "/ssh:other:*.o" "here" "/ssh:box:~/src"))))

(define-test "interactive eza parses tree flags and separate option values"
  (define (route . args)
    (car (shell-path-plan (append '("run" "ls") args '("/ssh:box:/srv")) #:style "eza")))
  (check "tree has no argument" "ssh" (route "-T"))
  (check "clustered level" "ssh" (route "-TL" "2"))
  (check "sort field" "ssh" (route "-s" "name"))
  (check "time field" "ssh" (route "-t" "created"))
  (check "ignore glob" "ssh" (route "--ignore-glob" "*.o"))
  (check "tree followed by local operand" "local" (route "-T" "here")))

(define-test "mixed ls operands stay local"
  (for-each (lambda (tail)
              (assert-equal "local" (car (shell-path-plan (append '("run" "ls" "/ssh:box:~/") tail)))))
            '(("here") ("--" "-local") ("/ssh:other:~/"))))

(define-test "only interactive handoff requests a PTY"
  (assert-equal '("ssh" "-t" "-o" "BatchMode=yes" "-p" "22" "-l" "dev" "--" "box")
                (take (shell-path-plan '("shell" "/ssh:dev@box#22:~/")) 10)))

(define-test "remote at honors the chosen directory and passes literal arguments"
  ;; Run exactly the command string OpenSSH passes to the login shell.
  (let* ((arg "spaces ' $HOME ; *")
         (plan (shell-path-plan (list "at" "/ssh:box:~/terminal" "printf" "%s" arg)))
         (cmd (string-join (drop plan 5) " ")))
    (assert-equal '("ssh" "-o" "BatchMode=yes" "--" "box") (take plan 5))
    (call-with-process "sh" (list "-c" cmd)
      (lambda (p)
        (assert-equal arg (process-read p 'stdout))
        (assert-equal 0 (process-wait p)))
      #:directory (string-append (test-file-directory) "/.."))))
