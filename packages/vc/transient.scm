;;; Transient menus, as Magit's: a prefix key shows, below the panes,
;;; the commands that can follow it in groups, and the switches and
;;; options that change what they do. One key runs a command with the
;;; arguments set; C-g or q leaves. The focused pane keeps the focus, so
;;; a command acts on what point is on, as it would without the menu.
;;;
;;; A menu is data: (title group ...), a group (heading entry ...), an
;;; entry one of
;;;
;;;   (suffix KEY DESCRIPTION ACTION [ENABLED?])  ACTION a command name or
;;;       (lambda (session args)); ENABLED? a predicate of the session;
;;;   (switch KEY DESCRIPTION ARGUMENT [ON?])     a flag such as "--all";
;;;   (option KEY DESCRIPTION ARGUMENT [VALUE])   ARGUMENT ends in "=", its
;;;       value is read in the minibuffer;
;;;   (choice KEY DESCRIPTION (ARGUMENT ...) [INDEX]) one of exclusive flags;
;;;   (pick KEY DESCRIPTION FLAG GROUP MANY?)     what FLAG names, picked in
;;;       the buffer: KEY picks or drops the item at point, FLAG typed out
;;;       reads one. A pick drops those of its GROUP's other flags; without
;;;       MANY? it replaces the last;
;;;   (clear KEY DESCRIPTION)                     drop every pick;
;;;   (run KEY DESCRIPTION ACTION)                a suffix that waits until
;;;       the picks say enough; ACTION also gets the plan they make.
;;;
;;; KEY is typed key by key: "-a" is - then a. A suffix's command reads
;;; the arguments set with (vc-transient-args s).
;;;
;;; A menu with picks has a picker, and point moves while it is open.

(import (techne editor))
(require "../../lisp/editor/session.scm")
(require "../../lisp/editor/modes.scm")
(require "log-columns.scm")

(provide vc-transient! vc-transient-args vc-transient-arg? vc-transient-value
         vc-read-char-choice! make-vc-picker)

;; TABLE holds the items picked, by flag. (AT s) is the item at point,
;; (CANDIDATES s deliver) gives DELIVER, now or later, the candidates one
;; is read from, their targets items; other text is an item itself.
;; (LABEL item) shows one. (STATUS s args) is (PLAN . TEXT): what a `run`
;; entry would do, and the command it is; or #f and what is missing.
;; (CHANGED) runs after a pick, (CLOSED) as the menu goes. MOVES are (KEY
;; . COMMAND), run with the menu open, and HINT says what its flags read.
(define-record-type <vc-picker>
  (make-vc-picker table at candidates label status changed closed moves hint)
  vc-picker?
  (table picker-table) (at picker-at) (candidates picker-candidates) (label picker-label)
  (status picker-status) (changed picker-changed) (closed picker-closed) (moves picker-moves) (hint picker-hint))

(define (entry-kind e) (car e))
(define (entry-key e) (cadr e))
(define (entry-description e) (caddr e))
(define (entry-ref e i default) (if (> (length e) i) (list-ref e i) default))

;; The keys of KEY: each character, or the words of a key description.
(define (key-sequence key)
  (cond ((string-contains key " ") (string-split key " "))
        ((member key '("TAB" "RET" "SPC" "DEL" "ESC")) (list key))
        ((and (> (string-length key) 2) (char=? (string-ref key 1) #\-) (memv (string-ref key 0) '(#\C #\M #\s)))
         (list key))
        (else (map string (string->list key)))))

(define (vc-transient-args s)
  "Return the arguments the menu of session S set for the command it runs.
Outside a menu, no arguments: the commands' defaults."
  (or (sget s 'vc-transient-args) '()))

(define (vc-transient-arg? s argument)
  "Return #t when the menu of session S set the switch ARGUMENT.
ARGUMENT is as the menu writes it, \"--all\"."
  (and (member argument (vc-transient-args s)) #t))

(define (vc-transient-value s argument)
  "Return the value the menu of session S gave the option ARGUMENT, or #f.
ARGUMENT ends in =, as \"--author=\"."
  (let ((found (find (lambda (a) (string-prefix? argument a)) (vc-transient-args s))))
    (and found (substring found (string-length argument) (string-length found)))))


;; The arguments the entries set, in their order.
(define (current-args menu values)
  (append-map
   (lambda (group)
     (append-map (lambda (e)
                   (let ((v (hash-table-ref/default values (entry-key e) #f)))
                     (case (entry-kind e)
                       ((switch) (if v (list (cadddr e)) '()))
                       ((option) (if v (list (string-append (cadddr e) v)) '()))
                       ((choice) (if v (list (list-ref (cadddr e) v)) '()))
                       (else '()))))
                 (cdr group)))
   (cdr menu)))

(define (state-picker state) (hash-table-ref/default state 'picker #f))
(define (picked state e) (hash-table-ref/default (picker-table (state-picker state)) (cadddr e) '()))
(define (picks state) (filter (lambda (e) (eq? (entry-kind e) 'pick)) (entries state)))

(define (picker-line s state)
  ((picker-status (state-picker state)) s (current-args (hash-table-ref state 'menu) (hash-table-ref state 'values))))

(define (clear-picks! state)
  (for-each (lambda (e) (hash-table-set! (picker-table (state-picker state)) (cadddr e) '())) (picks state)))

;; Pick ITEM for the entry E, or drop it. Where another flag of the group
;; has it, all of that flag's items change flag: -s to -r, say.
(define (pick! state e item)
  (let* ((table (picker-table (state-picker state))) (now (picked state e))
         (others (filter (lambda (o) (and (not (eq? o e)) (eq? (list-ref o 4) (list-ref e 4)))) (picks state)))
         (from (find (lambda (o) (member item (picked state o))) others))
         (next (cond ((member item now) (delete item now))
                     (from (picked state from))
                     ((list-ref e 5) (append now (list item)))
                     (else (list item)))))
    (for-each (lambda (o) (hash-table-set! table (cadddr o) '())) others)
    (hash-table-set! table (cadddr e) next)))

(define (enabled? s e)
  (let ((p (and (eq? (entry-kind e) 'suffix) (entry-ref e 4 #f))))
    (or (not p) (p s))))

;; A group's lines, each a list of runs, and its width.
(define (group-lines s state group values)
  (let ((lines
         (cons (list (list (car group) 'heading))
               (filter-map
                (lambda (e)
                  (let* ((key (entry-key e)) (v (hash-table-ref/default values key #f))
                         (pad (make-string (max 1 (- 3 (string-length key))) #\space)))
                    (case (entry-kind e)
                      ((suffix)
                       (and (enabled? s e)
                            (list " " (list key 'key) pad (entry-description e))))
                      ((switch)
                       (list " " (list key 'key) pad (entry-description e) " "
                             (list (string-append "(" (cadddr e) ")") (if v 'success 'shadow))))
                      ((option)
                       (list " " (list key 'key) pad (entry-description e) " "
                             (if v (list (string-append "(" (cadddr e) v ")") 'success)
                                 (list (string-append "(" (cadddr e) ")") 'shadow))))
                      ((choice)
                       (append (list " " (list key 'key) pad (entry-description e) " " (list "[" 'shadow))
                               (let loop ((choices (cadddr e)) (i 0) (out '()))
                                 (if (null? choices) (reverse out)
                                     (loop (cdr choices) (+ i 1)
                                           (cons (list (car choices) (if (eqv? v i) 'success 'shadow))
                                                 (if (= i 0) out (cons (list "|" 'shadow) out))))))
                               (list (list "]" 'shadow))))
                      ((pick)
                       (let ((items (picked state e)))
                         (list " " (list key 'key) pad (entry-description e) "  "
                               (if (null? items) (list (string-append "(" (cadddr e) ")") 'shadow)
                                   (list (string-join (map (picker-label (state-picker state)) items) ", ") 'success)))))
                      ((run clear) (list " " (list key 'key) pad (entry-description e)))
                      (else #f))))
                (cdr group)))))
    (cons lines (apply max (map vc-runs-width lines)))))

;; Groups side by side while they fit in WIDTH, a band; bands one below
;; another, a blank line between.
(define (menu-rows s state menu values #:width [width 104])
  (let* ((groups (filter (lambda (g) (> (length (car g)) 1))
                         (map (lambda (g) (group-lines s state g values)) (cdr menu))))
         (bands (let loop ((gs groups) (band '()) (used 0) (out '()))
                  (cond ((null? gs) (reverse (if (null? band) out (cons (reverse band) out))))
                        ((and (pair? band) (> (+ used (cdar gs)) width))
                         (loop gs '() 0 (cons (reverse band) out)))
                        (else (loop (cdr gs) (cons (car gs) band) (+ used (cdar gs) 4) out))))))
    (append
     (list (row (list (list (car menu) 'prompt)
                      (list (if (state-picker state) (string-append "   C-g quit  ·  n/p move  ·  " (picker-hint (state-picker state))) "   C-g quit")
                            'shadow))
                #:key 'title))
     (if (state-picker state)
         (let ((line (hash-table-ref state 'line)))
           (list (row (list (list (cdr line) (if (car line) 'success 'warning))) #:key 'command)
                 (row "" #:key 'command-gap)))
         '())
     (append-map
      (lambda (band i)
        (let ((height (apply max (map (lambda (g) (length (car g))) band))))
          (append
           (if (> i 0) (list (row "" #:key (list 'gap i))) '())
           (map (lambda (line)
                  (row (append-map (lambda (g last?)
                                     (let ((runs (if (< line (length (car g))) (list-ref (car g) line) '())))
                                       (if last? runs
                                           (append runs (list (make-string (+ 4 (- (cdr g) (vc-runs-width runs))) #\space))))))
                                   band (map (lambda (j) (= j (- (length band) 1))) (iota (length band))))
                       #:key (list 'line i line)))
                (iota height)))))
      bands (iota (length bands))))))

(define (new-menu-buffer!)
  (let loop ((i 1))
    (let ((name (if (= i 1) "*vc-menu*" (string-append "*vc-menu " (number->string i) "*"))))
      (if (buffer-named name) (loop (+ i 1))
          (make-generated-buffer! name (make-presentation) 'special-mode)))))

(define (render! s state)
  (when (state-picker state) (hash-table-set! state 'line (picker-line s state)))
  (let* ((b (hash-table-ref state 'buffer))
         (rows (menu-rows s state (hash-table-ref state 'menu) (hash-table-ref state 'values))))
    (present! (buffer-document b) rows)
    (length rows)))

(define (close! s state)
  (let* ((v (hash-table-ref state 'view)) (focus (hash-table-ref state 'focus))
         (i (list-index (lambda (p) (view=? p v)) (session-panes s))))
    (sset! s 'vc-transient #f)
    (sset! s 'transient #f)
    (when i
      (delete-pane! s i)
      (sset! s 'focus (min (if (> focus i) (- focus 1) focus) (- (length (session-panes s)) 1))))
    (forget-buffer! (hash-table-ref state 'buffer))
    (when (state-picker state) ((picker-closed (state-picker state))))))

;; Close the menu and run E's action; a procedure gets MORE as well.
(define (run-suffix! s state e more)
  (let ((args (current-args (hash-table-ref state 'menu) (hash-table-ref state 'values)))
        (action (cadddr e)))
    (close! s state)
    (sset! s 'vc-transient-args args)
    (dynamic-wind
      (lambda () #f)
      (lambda () (if (procedure? action) (apply action s args more) (run-command s action 1)))
      (lambda () (sset! s 'vc-transient-args #f)))))

(define (entries state)
  (append-map cdr (cdr (hash-table-ref state 'menu))))

;; Read a value for E from CANDIDATES, then give the keys back to the
;; menu, whether one was accepted or not.
(define (read-in-menu! s state e candidates accept)
  (let ((back (lambda () (sset! s 'transient (hash-table-ref state 'handler)))))
    (sset! s 'transient #f)
    (completing-read s (string-append (entry-description e) ": ") candidates #:require-match #f
      #:accept (lambda (s c) (back) (accept c))
      #:abort (lambda (s) (back)))))

(define (toggle! s state e)
  (let ((values (hash-table-ref state 'values)) (key (entry-key e)))
    (case (entry-kind e)
      ((switch) (hash-table-set! values key (not (hash-table-ref/default values key #f))) (render! s state))
      ((choice)
       (let ((v (hash-table-ref/default values key #f)) (n (length (cadddr e))))
         (hash-table-set! values key (cond ((not v) 0) ((< (+ v 1) n) (+ v 1)) (else #f)))
         (render! s state)))
      ((option)
       (if (hash-table-ref/default values key #f)
           (begin (hash-table-set! values key #f) (render! s state))
           (read-in-menu! s state e '()
             (lambda (c)
               (let ((text (string-trim (candidate-text c))))
                 (hash-table-set! values key (and (not (string=? text "")) text))
                 (render! s state)))))))))

;; Pick with the key at point, or READ? an item as the flag typed out
;; does. The menu keeps the keys until there is something to read from,
;; and nothing is read if it was left, or reads another value, by then.
(define (pick-entry! s state e read?)
  (let* ((picker (state-picker state))
         (done (lambda (item) (pick! state e item) ((picker-changed picker)) (render! s state))))
    (if (not read?) (done ((picker-at picker) s))
        ((picker-candidates picker) s
          (lambda (candidates)
            (when (and (eq? (sget s 'vc-transient) state) (eq? (sget s 'transient) (hash-table-ref state 'handler)))
              (read-in-menu! s state e candidates
                (lambda (c)
                  (let ((item (or (candidate-target c) (string-trim (candidate-text c)))))
                    (unless (equal? item "") (done item)))))))))))

(define (run-entry! s state e read?)
  (case (entry-kind e)
    ((suffix) (run-suffix! s state e '()))
    ((pick) (pick-entry! s state e read?))
    ((clear) (clear-picks! state) ((picker-changed (state-picker state))) (render! s state))
    ((run)
     ;; What runs is what is shown: a refresh may have changed the picks.
     (let ((shown (hash-table-ref state 'line)))
       (render! s state)
       (let ((line (hash-table-ref state 'line)))
         (cond ((not (car line)) (message! s (cdr line)))
               ((not (equal? shown line)) (message! s "The command is another now; look at it, then run it"))
               (else (run-suffix! s state e (list (car line))))))))
    (else (toggle! s state e))))

(define (handle-key s state key)
  (let* ((typed (append (hash-table-ref/default state 'pending '()) (list key)))
         (starts? (lambda (keys)
                    (let ((ks (key-sequence keys)))
                      (and (<= (length typed) (length ks)) (equal? typed (take ks (length typed)))))))
         ;; What the keys typed begin: (entry sequence flag?).
         (matches (append-map
                   (lambda (e)
                     (if (or (not (eq? (entry-kind e) 'suffix)) (enabled? s e))
                         (append (if (starts? (entry-key e)) (list (list e (entry-key e) #f)) '())
                                 (if (and (eq? (entry-kind e) 'pick) (starts? (cadddr e))) (list (list e (cadddr e) #t)) '()))
                         '()))
                   (entries state)))
         (exact (find (lambda (m) (= (length (key-sequence (cadr m))) (length typed))) matches))
         (move (and (state-picker state) (null? (cdr typed)) (assoc key (picker-moves (state-picker state))))))
    (cond ((member key '("C-g" "ESC" "<escape>")) (close! s state) (message! s "Quit"))
          (exact
           (hash-table-set! state 'pending '())
           (run-entry! s state (car exact) (caddr exact)))
          ((pair? matches) (hash-table-set! state 'pending typed)
                           (message! s (string-append (string-join typed "") "-")))
          (move (run-command s (cdr move) 1) (render! s state))
          ((and (null? (hash-table-ref/default state 'pending '())) (string=? key "q"))
           (close! s state))
          (else (hash-table-set! state 'pending '())
                (message! s (string-append (string-join typed " ") " is not in this menu; C-g quits"))))))

(define (vc-transient! s menu #:values [initial '()] #:picker [picker #f])
  "Show MENU in session S until a key runs one of its commands or quits.
INITIAL is a list of (KEY . VALUE): switches on, options with values.
PICKER is what a menu with picks takes them from."
  (let ((open (sget s 'vc-transient)))
    (when open (close! s open)))
  (let* ((state (make-hash-table))
         (values (make-hash-table))
         (b (new-menu-buffer!))
         (handler (lambda (s key) (handle-key s state key))))
    (for-each (lambda (g)
                (for-each (lambda (e)
                            (let ((default (case (entry-kind e)
                                             ((switch option choice) (entry-ref e 4 #f))
                                             (else #f))))
                              (when default (hash-table-set! values (entry-key e) default))))
                          (cdr g)))
              (cdr menu))
    (for-each (lambda (kv) (hash-table-set! values (car kv) (cdr kv))) initial)
    (hash-table-set! state 'menu menu)
    (hash-table-set! state 'picker picker)
    (hash-table-set! state 'values values)
    (hash-table-set! state 'buffer b)
    (hash-table-set! state 'handler handler)
    (hash-table-set! state 'focus (session-focus s))
    (let* ((lines (render! s state))
           (panes (session-panes s))
           (v (make-view (buffer-document b) "vc-menu"))
           ;; The frame's height is the frontend's: a share that fits a
           ;; menu in a terminal of 24 lines and stays modest in a window.
           (share (min 0.6 (max 0.3 (/ (+ lines 2) 30.0)))))
      (hash-table-set! state 'view v)
      (sset! s 'panes (append panes (list v)))
      (set-session-tree! s (list 'split 'below (list (cons (- 1 share) (session-tree s)) (cons share (length panes))))))
    (sset! s 'vc-transient state)
    (sset! s 'transient handler)))

(define (vc-read-char-choice! s prompt choices)
  "Ask PROMPT in the echo area of session S, answered by one key.
CHOICES are (KEY . THUNK); the thunk of the key typed runs. Quitting,
or a key not among them, answers nothing."
  (message! s prompt)
  (sset! s 'transient
         (lambda (s key)
           (sset! s 'transient #f)
           (let ((choice (assoc key choices)))
             (if choice ((cdr choice)) (message! s "Quit"))))))
