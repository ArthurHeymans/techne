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

(define (remote-command path args)
  (let* ((hop (ssh-hop path)) (dir (location-path path)) (home (home-relative dir))
         ;; ssh starts in the login directory. Prefix relative names with
         ;; ./ so even a directory named '-' cannot mean the last directory.
         (cwd (if home (string-append "./" home) dir))
         (script (string-append "CDPATH=; cd \"$1\" || exit 1; shift; "
                                (if (null? args) "exec \"${SHELL:-/bin/sh}\" -i" "exec \"$@\"")))
         (ssh ((caddr (find-method 'ssh)) hop '() (append (list "sh" "-c" script "techne" cwd) args))))
    (if (null? args) (cons "ssh" (cons "-t" (cdr ssh))) ssh)))

;; SSHFS deliberately refuses readlink on absolute and upward links. Let
;; the host's ls report those links and the real parent directory instead.
;; Never send a local filename to a server, even after an explicit --.
(define (remote-listing args)
  (let loop ((rest args) (prefix #f) (options? #t) (out '()))
    (if (null? rest)
        (and prefix
             (let ((ssh (remote-command prefix (cons "ls" (reverse out)))))
               (cons "ssh" (cons "-n" (cdr ssh)))))
        (let ((arg (car rest)))
          (cond ((and options? (string-prefix? "-" arg) (> (string-length arg) 1))
                 (loop (cdr rest) prefix (not (equal? arg "--")) (cons arg out)))
                ((string-prefix? "/ssh:" arg)
                 (let* ((route (location-prefix arg)) (path (location-path arg))
                        (home (home-relative path)))
                   (and (or (not prefix) (equal? prefix route))
                        (loop (cdr rest) route options?
                              (cons (if home (string-append "./" home) path) out)))))
                (else #f))))))

(define (shell-path-plan args)
  "Plan t run, shell or at for ARGS as NUL-safe argument fields."
  (cond ((and (>= (length args) 2) (equal? (car args) "run"))
         (when (or (string-prefix? "-" (cadr args)) (string-prefix? "/ssh:" (cadr args)))
           (error "Expected a local program name" (cadr args)))
         (let* ((program (cadr args)) (words (cddr args))
                (operands (map (lambda (arg) (operand program arg)) words)))
           (or (and (equal? program "ls") (remote-listing words))
               (cons "local" (cons program (apply append operands))))))
        ((and (= (length args) 2) (equal? (car args) "shell")) (remote-command (cadr args) '()))
        ((and (>= (length args) 3) (equal? (car args) "at")) (remote-command (cadr args) (cddr args)))
        (else (error "usage: t run PROGRAM [ARG ...] | t shell LOCATION | t at LOCATION PROGRAM [ARG ...]"))))
