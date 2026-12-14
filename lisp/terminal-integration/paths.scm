;;; Shell operands use the editor's location grammar. Emit data, not shell
;;; source. The first field distinguishes local mount plans from SSH argv.
(import (techne location))
(provide shell-path-plan)

(define (ssh-hop path)
  (define (name? s)
    (and s (positive? (string-length s))
         (every (lambda (c) (or (char-alphabetic? c) (char-numeric? c)
                                (memv c '(#\. #\_ #\-)))) (string->list s))))
  (let* ((route (location-route path)) (h (and (= 1 (length route)) (car route))))
    (unless (and h (eq? (hop-method h) 'ssh) (name? (hop-host h))
                 (or (not (hop-user h)) (name? (hop-user h)))
                 (or (not (hop-port h))
                     (let ((p (hop-port h)))
                       (and (<= 1 (string-length p) 5)
                            (every (lambda (c) (char<=? #\0 c #\9)) (string->list p))
                            (<= 1 (string->number p) 65535)))))
      (error "Expected /ssh:[user@]host[#port]:path" path))
    h))

(define (home-relative path)
  (cond ((string-prefix? "/" path) #f)
        ((equal? path "~") "")
        ((string-prefix? "~/" path) (substring path 2))
        ((string-prefix? "~" path) (error "Only the login user's ~ is supported" path))
        (else path)))

(define (operand program arg)
  (if (not (string-prefix? "/ssh:" arg)) (list "local" arg)
      (let* ((h (ssh-hop arg)) (path (location-path arg)) (relative (home-relative path))
             (user (hop-user h)) (host (hop-host h)))
        ;; '..' above a mount would resolve on the client, not the server.
        (when (member ".." (string-split path "/"))
          (error "Use an absolute remote path without .." arg))
        ;; rm's normal preserve-root check sees only a temporary directory.
        (when (and (equal? (last (string-split program "/")) "rm")
                   (every (lambda (part) (member part '("" "."))) (string-split (or relative path) "/")))
          (error "Refusing to remove a remote root or home directory" arg))
        (list "mount" (string-append (if user (string-append user "@") "") host
                                     (if relative ":" ":/"))
              (or (hop-port h) "") (or relative (substring path 1))))))

(define (remote-command path args #:tty [tty #f])
  (let* ((hop (ssh-hop path)) (dir (location-path path)) (home (home-relative dir))
         ;; ssh starts in the login directory. Prefix relative names with
         ;; ./ so even a directory named '-' cannot mean the last directory.
         (cwd (if home (string-append "./" home) dir))
         (script (string-append "CDPATH=; cd \"$1\" || exit 1; shift; "
                                (if (null? args) "exec \"${SHELL:-/bin/sh}\" -i" "exec \"$@\"")))
         (ssh ((caddr (find-method 'ssh)) hop '() (append (list "sh" "-c" script "techne" cwd) args))))
    (cond (tty (append '("ssh" "-t" "-o" "LogLevel=ERROR") (cdr ssh)))
          ((null? args) (cons "ssh" (cons "-t" (cdr ssh))))
          (else ssh))))

;; In a short cluster the first value-taking flag consumes the suffix.
;; In particular -T means tab size to GNU ls but tree layout to eza.
(define (ls-needs-value? arg style)
  (let ((eza? (equal? style "eza")))
    (if (string-prefix? "--" arg)
        (member arg (if eza?
                        '("--level" "--width" "--color-scale-mode" "--ignore-glob" "--sort" "--time" "--time-style")
                        '("--block-size" "--format" "--hide" "--ignore" "--indicator-style"
                          "--quoting-style" "--sort" "--tabsize" "--time" "--time-style" "--width")))
        (let loop ((i 1))
          (and (< i (string-length arg))
               (if (memv (string-ref arg i) (if eza? '(#\I #\L #\s #\t #\w) '(#\I #\T #\w)))
                   (= (+ i 1) (string-length arg)) (loop (+ i 1))))))))

;; Classify options once for both routes. A pattern like /ssh:box:*.o is
;; still a pattern, even when another argument requires a local mount.
(define (ls-plan args style)
  ;; SSH has no tty here. Request presentation explicitly only when the
  ;; local destination is a terminal. User flags follow our defaults.
  (define (listing words)
    (cond ((equal? style "eza")
           (append '("sh" "-c" "if command -v eza >/dev/null; then exec eza --icons=always --color=always \"$@\"; fi; exec ls --color=always \"$@\"" "ls") words))
          ((equal? style "color") (append '("ls" "--color=always") words))
          (else (cons "ls" words))))
  (let loop ((rest args) (options? #t) (hosts '()) (local '()) (remote '()))
    (if (null? rest)
        ;; SSHFS refuses readlink on absolute and upward links. Use the
        ;; server's ls only when every file belongs to that one server.
        (if (and (pair? hosts) (car hosts) (every (lambda (h) (equal? h (car hosts))) hosts))
            (let ((ssh (remote-command (car hosts) (listing (reverse remote)))))
              (cons "ssh" (cons "-n" (cdr ssh))))
            (append (if (equal? style "eza") '("local" "eza" "local" "--icons=auto") '("local" "ls"))
                    (apply append (reverse local))))
        (let ((arg (car rest)))
          (if (and options? (string-prefix? "-" arg) (> (string-length arg) 1))
              (if (and (ls-needs-value? arg style) (pair? (cdr rest)))
                  (loop (cddr rest) #t hosts (cons (list "local" arg "local" (cadr rest)) local)
                        (cons (cadr rest) (cons arg remote)))
                  (loop (cdr rest) (not (equal? arg "--")) hosts (cons (list "local" arg) local) (cons arg remote)))
              (let* ((field (operand "ls" arg)) (mounted? (equal? (car field) "mount"))
                     (path (and mounted? (location-path arg))) (home (and path (home-relative path))))
                (loop (cdr rest) options? (cons (and mounted? (location-prefix arg)) hosts)
                      (cons field local) (cons (if home (string-append "./" home) path) remote))))))))

(define (shell-path-plan args #:style [style #f])
  "Plan ARGS as NUL-safe fields, using STYLE for interactive listings."
  (cond ((and (>= (length args) 2) (equal? (car args) "run"))
         (when (or (string-prefix? "-" (cadr args)) (string-prefix? "/ssh:" (cadr args)))
           (error "Expected a local program name" (cadr args)))
         (let ((program (cadr args)) (words (cddr args)))
           (if (equal? program "ls") (ls-plan words style)
               (cons "local" (cons program (apply append (map (lambda (arg) (operand program arg)) words)))))))
        ((and (pair? args) (equal? (car args) "shell"))
         (unless (= (length args) 2)
           (error "Remote cd takes one directory. Run cd first, then type the command at the remote prompt, or use t tty LOCATION PROGRAM [ARG ...]."))
         (remote-command (cadr args) '()))
        ((and (>= (length args) 3) (member (car args) '("at" "tty")))
          (remote-command (cadr args) (cddr args) #:tty (equal? (car args) "tty")))
        (else (error "usage: t run PROGRAM [ARG ...] | t shell LOCATION | t at|tty LOCATION PROGRAM [ARG ...]"))))
