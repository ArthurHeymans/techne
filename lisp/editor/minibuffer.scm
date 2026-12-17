;;; The minibuffer (EDITOR.md, section 10): a prompt, an input document
;;; edited with the usual commands, and the candidates matching the input,
;;; one selected. The reference is Vertico with Orderless: the input is
;;; split at spaces into parts that must all occur in a candidate, in any
;;; order; the candidates keep their source's order.
;;;
;;; `completing-read` opens it and returns at once: what is chosen is handed
;;; to the accept procedure later, when RET is pressed. A preview procedure
;;; sees each candidate the selection moves to; C-g puts back the panes the
;;; preview changed.
;;;
;;; While it is open the minibuffer takes the keys of either profile: its
;;; keymap first, printable keys insert into the input.
;;;
;;; A source can be asynchronous (`async-source`): its candidates for an
;;; input come from a task, a service's answer say, while typing goes on;
;;; a newer input cancels the request for the one before. They match the
;;; input already, and are not matched again.
;;;
;;; Candidates with targets can be acted on (C-;): the actions on
;;; the target's kind are offered in the minibuffer in turn, as Embark
;;; offers them. The same works on the target at point in a buffer.
;;;
;;; What is taken can be remembered in a named history (`#:history`),
;;; which M-p and M-n go through, as Emacs's minibuffer histories: the
;;; commands run by name, the files found, the searches and the shell
;;; commands. They are kept across runs (`keep-histories!`). The
;;; candidates taken before come first, the last first, as vertico sorts
;;; them.

(require "session.scm")
(require "keymaps.scm")
(require "dispatch.scm")
(require "commands.scm")
(require "targets.scm")
(require "requests.scm")
(require "operations.scm")
(require "files.scm")
(require "orderless.scm")

(provide completing-read async-source candidate candidate? candidate-text candidate-annotation candidate-target candidate-table
         minibuffer-map minibuffer-keymaps minibuffer-open? minibuffer-input minibuffer-candidates minibuffer-match-count minibuffer-selected
         minibuffer-insert-text!
         editor-minibuffer open-minibuffer close-minibuffer! abort-minibuffer! minibuffer-replace-document! with-pane act-on! act-at-point act-default-at-point
         minibuffer-history add-history! history-length history-save-interval keep-histories! save-histories!
         take-target pattern-parts matches? match-spans candidate-row
         minibuffer-retry minibuffer-custom-export! minibuffer-set-prompt!
         set-extra-actions! extra-action collect-candidates-buffer! read-multiple-choice act-all-limit)

;;; Candidates: text to match and show, a suffix shown after it (a key),
;;; an annotation in a column of its own, as Marginalia aligns them, and a
;;; target, what it stands for.

(define-record-type candidate
  (%candidate text suffix annotation target folded)
  candidate?
  (text candidate-text)
  ;; Shown right after the text, not matched: a command's key.
  (suffix candidate-suffix)
  (annotation candidate-annotation)
  (target candidate-target)
  ;; The text in lower case, once matching needed it.
  (folded %candidate-folded set-candidate-folded!))

(define (candidate text #:suffix [suffix #f] #:annotation [annotation ""] #:target [target #f])
  "Return a candidate of the minibuffer, showing TEXT.
SUFFIX is shown right after it, not matched (a command's key);
ANNOTATION in a column of its own; TARGET is what it stands for."
  (%candidate text suffix annotation target #f))

(define (candidate-folded c)
  (or (%candidate-folded c)
      (let ((f (string-downcase (candidate-text c))))
        (set-candidate-folded! c f)
        f)))

(define (as-candidate c) (if (candidate? c) c (candidate c)))

;;; A source of many candidates: a matcher's entries (`make-matcher`,
;;; `lines-matcher`), matched natively, each made a candidate only when it
;;; is shown, selected or asked for. A list source becomes one.

(define-record-type candidate-table
  (%candidate-table matcher make made)
  candidate-table?
  (matcher table-matcher)
  (make table-make)
  ;; The candidates made, by entry: an entry has one.
  (made table-made))

(define (candidate-table matcher make)
  "Return a source of candidates for `completing-read`: MATCHER's entries.
MATCHER is made by `make-matcher` or `lines-matcher`; (MAKE entry)
returns an entry's candidate (or string), once it is shown, selected
or asked for."
  (%candidate-table matcher make (make-hash-table)))

(define (table-ref t entry)
  (or (hash-table-ref/default (table-made t) entry #f)
      (let ((c (as-candidate ((table-make t) entry))))
        (hash-table-set! (table-made t) entry c)
        c)))

(define (list-table cs)
  (let* ((cs (map as-candidate cs)) (v (list->vector cs)))
    (%candidate-table (make-matcher (map candidate-text cs)) (lambda (e) (vector-ref v e)) (make-hash-table))))

;;; A source whose candidates come later.

(define-record-type async-source
  (%async-source produce min-input filter? fresh-only once?)
  async-source?
  (once? async-once?)
  (produce async-produce)
  (min-input async-min-input)
  (filter? async-filter?)
  (fresh-only async-fresh-only?))

(define (async-source produce #:min-input [min-input 3] #:filter [filter #f] #:fresh-only [fresh-only #f] #:once [once #f])
  "Return a source of candidates for `completing-read` that come later.
(PRODUCE input) returns the candidates for the input, as a list; it
runs in a task, so it can wait, for a service's answer say. The input
changing cancels it, for the new input. An input shorter than
MIN-INPUT has no candidates. Until they come, those for the input
before are shown unless FRESH-ONLY is true. When FILTER is true,
returned candidates are also filtered by Orderless against the input
pattern. ONCE requests one table for the entire prompt, regardless of
input, and filters it locally. PRODUCE then receives the empty string
and can return a fresh candidate table instead of a list."
  (%async-source produce (if once 0 min-input) (or once filter) fresh-only once))

;;; The open minibuffer.

(define-record-type minibuffer
  (make-minibuffer prompt view source pattern accept preview require-match restore)
  minibuffer?
  (prompt mb-prompt set-mb-prompt!)
  ;; The input: a view of a document of its own.
  (view mb-view)
  ;; A list of candidates, a candidate table, a procedure
  ;; (input) -> list, or an async source.
  (source mb-source)
  ;; (input) -> the part of it candidates are matched against.
  (pattern mb-pattern)
  (accept mb-accept)
  (preview mb-preview)
  (require-match mb-require-match)
  ;; What the panes were when it opened, for C-g after previews.
  (restore mb-restore set-mb-restore!)
  ;; How many candidates match the input at `revision`; the selected one;
  ;; the first one shown; the one last previewed.
  (matches mb-matches set-mb-matches!)
  (revision mb-revision set-mb-revision!)
  (selected mb-selected* set-mb-selected!)
  (offset mb-offset set-mb-offset!)
  (previewed mb-previewed set-mb-previewed!)
  ;; The candidate table matched: the source's, or for a procedure, its
  ;; candidates for the input.
  (table mb-table set-mb-table!)
  ;; (session) -> undoes what previews did beyond moving in panes.
  (abort mb-abort set-mb-abort!)
  (export mb-export set-mb-export!)
  (submit mb-submit set-mb-submit!)
  (invalidate mb-invalidate set-mb-invalidate!)
  (failure mb-failure set-mb-failure!)
  ;; For an async source: its request slot, the input last asked for,
  ;; and (thunk) -> calls THUNK in the scope `completing-read` was
  ;; called in, so that the request's task is owned there.
  (slot mb-slot set-mb-slot!)
  (asked mb-asked set-mb-asked!)
  (in-scope mb-in-scope set-mb-in-scope!)
  (session mb-session set-mb-session!)
  ;; The prompt's own keymap, looked up before the minibuffer's, or #f.
  (keymap mb-keymap set-mb-keymap!)
  ;; (input) -> whether the input is selected first, or #f.
  (select-input mb-select-input set-mb-select-input!)
  ;; (input) -> target for the input itself when no candidate is selected, or #f.
  (input-target mb-input-target set-mb-input-target!)
  ;; Marked candidates in this minibuffer session for batch act-all.
  (marked mb-marked set-mb-marked!)
  ;; The name of its history, or #f; what it remembers (`choice`,
  ;; `input` or a procedure); how far back in it the input is (0: what
  ;; was typed, kept in `unfinished` while going through the entries as
  ;; they were when it left it); the entry put in the input last, or #f.
  (history mb-history set-mb-history!)
  (remember mb-remember set-mb-remember!)
  (history-index mb-history-index set-mb-history-index!)
  (unfinished mb-unfinished set-mb-unfinished!)
  (entries mb-entries set-mb-entries!)
  (recalled mb-recalled set-mb-recalled!)
  ;; The operation it reads for (operations.scm), or #f, and its hold on
  ;; it: accepting runs in it, and closing releases it.
  (operation mb-operation set-mb-operation!)
  (hold mb-hold set-mb-hold!)
  ;; Owned by the scope it was opened in: shutting it aborts the reading.
  (owned mb-owned set-mb-owned!)
  ;; Latched privacy state when the minibuffer opened (suppresses history
  ;; even if focus moves to a non-private buffer before accepting).
  (private? mb-private? set-mb-private?!))

;; Candidates shown at once.
;; Candidates shown at once, as Arthur's vertico-count.
(define minibuffer-rows 17)

(define (minibuffer s) (sget s 'minibuffer))
(define (open-minibuffer s)
  "Return the open minibuffer of session S, for its commands.
\\[execute-extended-command] can run them when it is not open, which
is an error."
  (or (minibuffer s) (error "The minibuffer is not open")))
(define (minibuffer-open? s)
  "Return #t if the minibuffer of session S is open."
  (and (minibuffer s) #t))
(define (minibuffer-keymaps s)
  "Return the keymaps keys are looked up in while reading in session S.
The prompt's own keymap first, then `minibuffer-map`."
  (let ((mb (minibuffer s)))
    (append (if (and mb (mb-keymap mb)) (list (mb-keymap mb)) '()) (list minibuffer-map))))

(define (completing-read s prompt source
                         #:accept [accept take-target]
                         #:preview [preview #f]
                         #:export [export #f]
                         #:submit [submit #f]
                         #:invalidate [invalidate #f]
                         #:initial [initial ""]
                         #:pattern [pattern (lambda (input) input)]
                         #:require-match [require-match #t]
                         #:abort [abort #f]
                         #:keymap [keymap #f]
                         #:select-input [select-input #f]
                         #:input-target [input-target #f]
                         #:history [history #f]
                         #:remember [remember 'choice])
  "Read a choice in the minibuffer of session S with PROMPT and INITIAL.
SOURCE is a list of candidates (strings or `candidate`s), a
`candidate-table` (for many), a procedure from the input to a list,
or an `async-source`.
On \\[minibuffer-accept],
(ACCEPT session candidate) is called with the selected candidate, or
one made of the input when nothing matches and REQUIRE-MATCH is false
(\\[minibuffer-accept-input] takes the input as it is); by default,
the default action on the candidate's target is done. PREVIEW, if
given, is called the same way for each candidate selected while
reading; \\[minibuffer-abort] undoes what it did to the panes, and
calls ABORT, if given, for what else they did. EXPORT, if given, is
called with the session instead of the default export. SUBMIT, if given,
receives the session, chosen candidate and a continuation accepting a
prepared candidate; the prompt closes only when it calls the continuation.
INVALIDATE, if given, is called before an async source is asked for new
input and on close, to cancel related work. PATTERN gives the part
of the input candidates are matched against (the file name after its
directory). KEYMAP, if given, holds the keys of what is being read
(a file name's, say): it is looked up before `minibuffer-map`. A key
bound to a candidate accepts it directly, like pressing RET on it.
SELECT-INPUT, if given, is a procedure (input) saying when the input
itself is selected first rather than the first candidate, as vertico
selects an existing directory's name. INPUT-TARGET, if given, is a
procedure (input) returning a target when the input itself is acted on.
HISTORY, if given, is the name
of the history \\[minibuffer-previous-history] and
\\[minibuffer-next-history] go through, a symbol; what is taken is
remembered there: the input completed with the candidate taken, or,
with REMEMBER `input`, the input as typed (a search's words, not the
line found). REMEMBER can also be a procedure (entry candidate)
returning what to remember of the candidate taken instead of ENTRY,
the input completed with it, or #f for nothing (a directory gone
into). The procedures run in the scope this is called in, as the
command calling it does, and in its operation: it is held while the
minibuffer is open, and aborting cancels it."
  (when (minibuffer s) (close-minibuffer! s))
  (let* ((owned (lambda (p) (and p (scope-procedure p))))
         (source (cond ((procedure? source) (owned source))
                       ((async-source? source) (%async-source (owned (async-produce source)) (async-min-input source)
                                                               (async-filter? source) (async-fresh-only? source) (async-once? source)))
                       ;; Its own matcher: filtering is the minibuffer's.
                       ((candidate-table? source)
                        (%candidate-table (matcher-copy (table-matcher source)) (owned (table-make source)) (table-made source)))
                       (else source)))
         (accept (owned accept))
         (preview (operation-procedure (owned preview) #:fail #f))
         (abort (operation-procedure (owned abort) #:fail #f))
         (d (make-document initial))
         (v (make-view d "user"))
         (pane (pane-view s))
         (restore (list (session-panes s) (session-focus s) pane (view-ranges pane) (view-scroll pane) (session-tree s)))
         (mb (make-minibuffer prompt v source pattern accept preview require-match restore)))
    (view-set-ranges! v (list (list (document-length d) (document-length d))) 0)
    (set-mb-revision! mb #f)
    (set-mb-offset! mb 0)
    (set-mb-previewed! mb #f)
    (set-mb-history! mb history)
    (set-mb-remember! mb (if (procedure? remember) (owned remember) remember))
    (set-mb-history-index! mb 0)
    (set-mb-unfinished! mb #f)
    (set-mb-entries! mb '())
    (set-mb-recalled! mb #f)
    (set-mb-table! mb (cond ((procedure? source) #f)
                            ((candidate-table? source) source)
                            ((async-source? source) (list-table '()))
                            (else (list-table (history-first mb initial source)))))
    (set-mb-abort! mb abort)
    (set-mb-export! mb (owned export))
    (set-mb-submit! mb (owned submit))
    (set-mb-invalidate! mb (owned invalidate))
    (set-mb-failure! mb #f)
    (set-mb-slot! mb (and (async-source? source) (make-request-slot)))
    (set-mb-asked! mb #f)
    (set-mb-in-scope! mb (owned (lambda (thunk) (thunk))))
    (set-mb-session! mb s)
    (set-mb-keymap! mb keymap)
    (set-mb-select-input! mb (owned select-input))
    (set-mb-input-target! mb (owned input-target))
    (set-mb-marked! mb '())
    (set-mb-private?! mb (session-document-private? s))
    (let ((op (current-operation)) (owned (list 'minibuffer)))
      (set-mb-operation! mb op)
      (set-mb-hold! mb (and op (operation-hold! op #:cancel (lambda () (when (eq? (minibuffer s) mb) (abort-minibuffer! s))))))
      (set-mb-owned! mb owned)
      (scope-own! owned (lambda (r) (when (eq? (minibuffer s) mb) (abort-minibuffer! s)))))
    (sset! s 'minibuffer mb)
    (sset! s 'input-view v)
    (sset! s 'transient minibuffer-key)
    (sset! s 'transient-map (append (if keymap (list (cons 'prompt keymap)) '())
                                     (list (cons 'minibuffer minibuffer-map))))
    (sset! s 'extend #f)
    ;; Start a one-shot source while handling the command. Waiting for the
    ;; first redisplay to ask would enqueue the task after the runtime has
    ;; checked for runnable work. An idle editor would wait for another key.
    (when (and (async-source? source) (async-once? source)) (ask! mb ""))
    (preview! s)))

(define (close-minibuffer! s)
  "Close the minibuffer of session S, keeping what it previewed.
It releases the operation it read for."
  (let ((mb (minibuffer s)))
    (when (and mb (mb-invalidate mb)) ((mb-invalidate mb)))
    (when (and mb (mb-slot mb)) (cancel-request! (mb-slot mb)))
    (when (and mb (mb-owned mb)) (scope-disown! (mb-owned mb)))
    (when (and mb (mb-hold mb))
      (let ((hold (mb-hold mb)))
        (set-mb-hold! mb #f)
        (operation-release! (mb-operation mb) hold))))
  (sset! s 'minibuffer #f)
  (sset! s 'input-view #f)
  (sset! s 'transient #f)
  (sset! s 'transient-map #f)
  (sset! s 'mb-pending '())
  (sset! s 'extend #f))

(define (minibuffer-set-prompt! s prompt)
  "Change the label of session S's open minibuffer to PROMPT."
  (set-mb-prompt! (open-minibuffer s) prompt))

(define (minibuffer-input s)
  "Return the input of the open minibuffer of session S."
  (minibuffer-input* (minibuffer s)))
(define (minibuffer-input* mb) (document-string (view-document (mb-view mb))))

(define (with-pane s thunk)
  "Call THUNK with the commands of S acting on the focused pane.
While the minibuffer is open they act on its input otherwise."
  (let ((v (sget s 'input-view)))
    (sset! s 'input-view #f)
    (guard (e (#t (sset! s 'input-view v) (raise e)))
      (let ((r (thunk)))
        (sset! s 'input-view v)
        r))))

;;; Matching (delegated to `orderless.scm`, shared with the popup and
;;; project search).

(define (pattern-parts pattern)
  "Return the Orderless component strings of PATTERN.
Unescaped spaces split components; `\\ ` keeps a space inside one."
  (orderless-split pattern))

(define (matches? c parts)
  "Return #t if every one of PARTS matches the text of candidate C."
  (orderless-matches? (candidate-text c) parts #:folded (candidate-folded c)))

(define (match-spans c parts)
  "Return the merged spans PARTS match in candidate C's text, or #f."
  (orderless-match-spans (candidate-text c) parts #:folded (candidate-folded c)))

;; How many candidates match the current input. Which parts of them
;; match is found again for the few shown.
(define (matches mb)
  (let* ((d (view-document (mb-view mb))) (rev (document-revision d)))
    (unless (eqv? rev (mb-revision mb))
      (let ((input (document-string d)))
        (when (procedure? (mb-source mb))
          (set-mb-table! mb (list-table (history-first mb input ((mb-source mb) input)))))
        (when (async-source? (mb-source mb))
          (ask! mb (if (async-once? (mb-source mb)) "" input)))
        (let* ((source (mb-source mb))
               (filter? (or (not (async-source? source)) (async-filter? source)))
               (pat (if filter? ((mb-pattern mb) input) ""))
               (m (table-matcher (mb-table mb)))
               (n (if (or (not filter?) (> (string-length pat) 1024) (orderless-simple-pattern? pat))
                      (matcher-filter! m pat)
                      (matcher-filter-parts! m (orderless-filter-specs (orderless-parse pat))))))
          (set-mb-matches! mb n)
          (set-mb-revision! mb rev)
          (set-mb-selected! mb (cond ((recalled-match mb input n))
                                     ((and (allow-prompt? mb) (mb-select-input mb) ((mb-select-input mb) input)) -1)
                                     ((> n 0) 0)
                                     ((allow-prompt? mb) -1)
                                     (else #f)))
          (set-mb-offset! mb 0))))
    (mb-matches mb)))

;; The candidates CS for INPUT, those taken before first, the last taken
;; first, as vertico sorts them; the others as they were. A choice is
;; remembered completing the input: one in another directory than the
;; input's is not among its candidates.
(define (history-first mb input cs)
  (let* ((keep (substring input 0 (- (string-length input) (string-length ((mb-pattern mb) input)))))
         (taken (if (and (mb-history mb) (not (eq? (mb-remember mb) 'input)))
                    (filter-map (lambda (e) (and (string-prefix? keep e) (substring e (string-length keep) (string-length e))))
                                (minibuffer-history (mb-history mb)))
                    '())))
    (if (null? taken)
        cs
        (let ((cs (map as-candidate cs)) (rank (make-hash-table)))
          (for-each (lambda (text i) (hash-table-set! rank text i)) taken (iota (length taken)))
          (let ((rank-of (lambda (c) (hash-table-ref/default rank (candidate-text c) #f))))
            (append (sort (filter rank-of cs) (lambda (a b) (< (rank-of a) (rank-of b))))
                    (remove rank-of cs)))))))

;; With INPUT an entry of the history, the first of the N matches whose
;; text it completes to, if it remembers choices: M-p then RET takes the
;; command or file it took before, not another with that in its name.
;; An async source's are those for the input once they come.
(define (recalled-match mb input n)
  (let* ((rec (mb-recalled mb))
         (completed? (and (pair? rec) (eq? (car rec) 'complete) (equal? input (cdr rec))))
         (history? (and (string? rec) (equal? input rec) (not (eq? (mb-remember mb) 'input)))))
    (and (or completed? history?)
         (let ((m (table-matcher (mb-table mb))) (text ((mb-pattern mb) input)))
           ;; A directory: no candidate is named "".
           (let loop ((k (if (string=? text "") n 0)))
             (cond ((>= k n) #f)
                   ((string=? (matcher-text m (matcher-match m k)) text) k)
                   (else (loop (+ k 1)))))))))

;; Ask an async source for the candidates for INPUT, unless asked
;; already. When they come they replace those shown, the first selected
;; and previewed, if the minibuffer is still open.
(define (ask! mb input)
  (unless (equal? input (mb-asked mb))
    (when (mb-invalidate mb) ((mb-invalidate mb)))
    (set-mb-asked! mb input)
    (set-mb-failure! mb #f)
    (let ((source (mb-source mb)) (slot (mb-slot mb)) (s (mb-session mb)))
      (when (async-fresh-only? source) (set-mb-table! mb (list-table '())))
      (if (< (string-length input) (async-min-input source))
          (begin (cancel-request! slot) (set-mb-table! mb (list-table '())))
          ;; Candidates are the reading's, not work of the operation it
          ;; reads for: a request superseded as the input changes cancels
          ;; nothing of it.
          ((mb-in-scope mb)
           (lambda ()
             (without-operation
              (lambda ()
                (request! slot (lambda () ((async-produce source) input))
                          (lambda (cs)
                            (set-mb-table! mb (if (and (async-once? source) (candidate-table? cs)) cs (list-table cs)))
                            (set-mb-revision! mb #f)
                            (when (eq? (minibuffer s) mb) (preview! s)))
                          #:fail (lambda (e)
                                   (when (async-fresh-only? source) (set-mb-failure! mb #t))
                                   (failed! s 'candidates e)))))))))))

(define (minibuffer-custom-export! s)
  "Call the export of S's minibuffer, if any; return whether it had one."
  (let ((export (mb-export (open-minibuffer s))))
    (and export (begin (export s) #t))))

(define-command (minibuffer-retry s n)
  "Ask the minibuffer's asynchronous source again for the current input."
  (let ((mb (open-minibuffer s)))
    (when (mb-slot mb)
      (set-mb-asked! mb #f)
      (set-mb-revision! mb #f)
      (matches mb)
      (preview! s))))

;; The Kth candidate matching the input.
(define (match-ref mb k)
  (matches mb)
  (table-ref (mb-table mb) (matcher-match (table-matcher (mb-table mb)) k)))

(define (mb-selected mb) (matches mb) (mb-selected* mb))

(define (minibuffer-candidates-bounded mb limit)
  (let* ((total (matches mb))
         (n (if limit (min total limit) total)))
    (cons total (map (lambda (k) (match-ref mb k)) (iota n)))))

(define (minibuffer-candidates s)
  "Return the candidates matching the input of S's minibuffer."
  (let ((mb (minibuffer s)))
    (map (lambda (k) (match-ref mb k)) (iota (matches mb)))))

(define (minibuffer-match-count s)
  "Return how many candidates match the input of S's minibuffer.
Unlike `minibuffer-candidates`, it makes none of them."
  (matches (minibuffer s)))

(define (minibuffer-selected s)
  "Return the selected candidate of S's minibuffer, or #f.
It is #f also when the input itself is selected."
  (let* ((mb (minibuffer s)) (i (mb-selected mb)))
    (and i (>= i 0) (match-ref mb i))))

;; Where the input does not have to match, the input itself can be
;; selected, as vertico's prompt: before the first candidate (index -1).
(define (allow-prompt? mb) (not (mb-require-match mb)))

;; Select candidate I, cycling through the candidates and, when it can be
;; selected, the input, as with vertico-cycle.
(define (select! s i)
  (let* ((mb (minibuffer s)) (n (matches mb))
         (low (if (allow-prompt? mb) -1 0))
         (span (- n low)))
    (when (> span 0)
      (set-mb-selected! mb (+ low (modulo (- i low) span))))))

;; Show the selected candidate if it is not the one shown. A preview that
;; fails shows its error, as a command does: it runs after the key's
;; command, outside it.
(define (preview! s)
  (let ((mb (minibuffer s)))
    (when (and mb (mb-preview mb))
      (let ((c (minibuffer-selected s)))
        (when (and c (not (eq? c (mb-previewed mb))))
          (set-mb-previewed! mb c)
          (guard (e (#t (failed! s 'preview e)))
            (with-pane s (lambda () ((mb-preview mb) s c)))))))))

;;; Commands

(define-command (minibuffer-next s n)
  "Select the next candidate."
  (open-minibuffer s)
  (let ((i (mb-selected (minibuffer s)))) (when i (select! s (+ i n)))))

(define-command (minibuffer-previous s n)
  "Select the previous candidate."
  (open-minibuffer s)
  (let ((i (mb-selected (minibuffer s)))) (when i (select! s (- i n)))))

(define-command (minibuffer-first s n)
  "Select the first candidate."
  (open-minibuffer s)
  (select! s 0))
(define-command (minibuffer-last s n)
  "Select the last candidate."
  (open-minibuffer s)
  (select! s (- (matches (minibuffer s)) 1)))

(define-command (minibuffer-complete s n)
  "Put the selected candidate's text in the input.
It goes after the part the pattern leaves out."
  (open-minibuffer s)
  (let ((c (minibuffer-selected s)) (mb (minibuffer s)))
    (when c
      (let ((text (completed mb c)))
        (set-mb-recalled! mb (cons 'complete text))
        (set-input! mb text)))))

(define-command (minibuffer-insert-separator s n)
  "Insert a space separating Orderless completion parts."
  (open-minibuffer s)
  (insert-text! s (make-string (max n 0) #\space) "new"))

;; The input of MB completed with candidate C: its text after the part
;; the pattern leaves out (a file name after its directory).
(define (completed mb c)
  (let* ((input (minibuffer-input* mb))
         (keep (- (string-length input) (string-length ((mb-pattern mb) input)))))
    (string-append (substring input 0 keep) (candidate-text c))))

;; Replace the input of MB with TEXT, the caret at its end.
(define (set-input! mb text)
  (let ((v (mb-view mb)))
    (view-edit! v (list (list 0 (document-length (view-document v)) text)) "new")
    (let ((end (document-length (view-document v))))
      (view-set-ranges! v (list (list end end)) 0))))

(define (session-document-private? s)
  (and s
       (let ((v (guard (e (#t #f)) (pane-view s))))
         (and v (document-private? (view-document v))))))

;; Close the minibuffer and hand CHOSEN to its accept procedure, after
;; remembering it in its history. ENTRY is what a choice is remembered
;; as: the input completed with it.
(define (accept! s chosen entry)
  (let* ((mb (open-minibuffer s)) (submit (mb-submit mb)))
    (if submit
        (submit s chosen (lambda (prepared)
                           (when (eq? (minibuffer s) mb) (finish-accept! s prepared entry))))
        (finish-accept! s chosen entry))))

(define (finish-accept! s chosen entry)
  (let* ((mb (minibuffer s)) (remember (mb-remember mb)))
    (when (and (mb-history mb) (not (mb-private? mb)) (not (session-document-private? s)))
      (let ((entry (cond ((eq? remember 'input) (minibuffer-input* mb))
                         ((procedure? remember) (remember entry chosen))
                         (else entry))))
        (when entry (add-history! (mb-history mb) entry))))
    ;; In the operation it read for, held until the procedure returns.
    (let ((accept (lambda () (close-minibuffer! s) ((mb-accept mb) s chosen))))
      (if (mb-operation mb) (call-in-operation (mb-operation mb) accept) (accept)))))

(define-command (minibuffer-accept s n)
  "Take the selected candidate.
Without one, or with the input selected, take the input if a match is
not required."
  (open-minibuffer s)
  (let ((c (or (sget s 'mb-keyed-choice) (minibuffer-selected s))) (mb (minibuffer s)))
    (sset! s 'mb-keyed-choice #f)
    (cond (c (accept! s c (completed mb c)))
          ((mb-require-match mb) (message! s "No match"))
          (else (let ((input (minibuffer-input s))) (accept! s (candidate input) input))))))

(define-command (minibuffer-accept-input s n)
  "Take the input as typed, whatever it matches.
Where a match is required, the input must be a candidate's text."
  (let* ((mb (open-minibuffer s)) (input (minibuffer-input s)))
    (if (mb-require-match mb)
        ;; Found natively: making every candidate to compare took 200 ms
        ;; among the lines of a 100k-line file.
        (let ((entry (begin (matches mb) (matcher-find (table-matcher (mb-table mb)) input))))
          (if entry
              (let ((c (table-ref (mb-table mb) entry))) (accept! s c (completed mb c)))
              (message! s "No match")))
        (accept! s (candidate input) input))))

;;; Histories: what was taken, by history, newest first, each once, at
;;; most `history-length`. Every session shares them, as the kill ring.

(define history-length 100
  "The most entries a minibuffer history keeps.")

(define %histories (make-hash-table))

(define (minibuffer-history name)
  "Return the entries of the minibuffer history NAME, newest first."
  (hash-table-ref/default %histories name '()))

(define (add-history! name entry)
  "Remember ENTRY, a string, as the newest of the history NAME.
An empty one is not remembered, nor anything entered while a private
document is focused."
  (unless (or (string=? entry "") (session-document-private? (current-session)))
    (hash-table-set! %histories name (merge-history (list entry) (minibuffer-history name)))
    (hash-table-set! %added name (merge-history (list entry) (added name)))))

;; NEWER's entries, then OLDER's that NEWER has not, at most
;; `history-length`.
(define (merge-history newer older)
  (let ((h (append newer (remove (lambda (e) (member e newer)) older))))
    (if (> (length h) history-length) (take h history-length) h)))

;;; Kept across runs, as Emacs's savehist keeps them: all of them, the
;;; shell commands and expressions too, in a file of the state directory
;;; only its user can read, written every `history-save-interval` and
;;; when a frontend detaches. An editor writes what it added since it
;;; last did ahead of what the file has then, so editors sharing it keep
;;; each other's; two writing at the very same moment may still lose
;;; the other's latest, as savehist, which does not merge at all, would
;;; lose all of them.

(define history-save-interval 300000
  "How often the histories are written while they change, in milliseconds.
As `savehist-autosave-interval`; they are written when a frontend
detaches as well.")

;; Where the histories are kept, or #f; what was added to each since it
;; was last written there, newest first.
(define %history-file #f)
(define %added (make-hash-table))
(define (added name) (hash-table-ref/default %added name '()))

;; The histories in the file at PATH, an alist (name entry ...), each
;; at most `history-length`: those of a file that cannot be read are
;; left out, and so are entries that are not strings.
(define (read-histories path)
  (let ((data (guard (e (#t '())) (if (file-exists? path) (call-with-input-file path read) '()))))
    (if (list? data)
        (filter-map (lambda (h)
                      (and (pair? h) (symbol? (car h)) (list? (cdr h))
                           (let ((entries (filter string? (cdr h))))
                             (cons (car h) (if (> (length entries) history-length) (take entries history-length) entries)))))
                    data)
        '())))

(define (keep-histories! path)
  "Keep the minibuffer histories in the file at PATH, across runs.
PATH #f is the editor's state file history (`state-file`). They are
read from it now, and written to it every `history-save-interval`
while they change and when a frontend detaches, as Emacs's savehist
writes them."
  (define file (or path (state-file "history")))
  ;; What there is already is this editor's to add.
  (for-each (lambda (name) (hash-table-set! %added name (minibuffer-history name))) (hash-table-keys %histories))
  (take-file-histories! file)
  (unless %history-file
    (spawn (lambda ()
             (let loop ()
               (sleep history-save-interval)
               (guard (e (#t #f)) (save-histories!))
               (loop)))))
  (set! %history-file file))

;; Make the histories what was added here ahead of what FILE has.
(define (take-file-histories! file)
  (let ((theirs (read-histories file)))
    (for-each (lambda (name)
                (hash-table-set! %histories name (merge-history (added name) (let ((h (assq name theirs))) (if h (cdr h) '())))))
              (delete-duplicates (append (map car theirs) (hash-table-keys %added))))))

(define (save-histories!)
  "Write the minibuffer histories where `keep-histories!` keeps them.
What was added since they were last written goes ahead of what the
file has then, another editor's too; the file is replaced at once,
never left half written."
  (when (and %history-file (pair? (hash-table-keys %added)))
    (take-file-histories! %history-file)
    (replace-file %history-file
                  (call-with-output-string
                   (lambda (p)
                     (display ";;; The minibuffer histories of techne's editor, newest first.\n" p)
                     (write (map (lambda (name) (cons name (minibuffer-history name))) (hash-table-keys %histories)) p)
                     (newline p))))
    (set! %added (make-hash-table))))

;; Go N entries back in the history of S's minibuffer, forward with N
;; negative. Leaving what was typed, it is kept, and coming back to it
;; puts it back. The entries are those there were on leaving it: another
;; session adding one meanwhile does not shift them.
(define (history-move! s n)
  (let* ((mb (open-minibuffer s))
         (typed? (= (mb-history-index mb) 0))
         (entries (cond ((not typed?) (mb-entries mb))
                        ((mb-history mb) (minibuffer-history (mb-history mb)))
                        (else '())))
         (i (+ (mb-history-index mb) n)))
    (cond ((> i (length entries)) (message! s "Beginning of history; no preceding item"))
          ((< i 0) (message! s "End of history; no default available"))
          (else
           (when typed?
             (set-mb-unfinished! mb (minibuffer-input* mb))
             (set-mb-entries! mb entries))
           (set-mb-history-index! mb i)
           (let ((text (if (= i 0) (mb-unfinished mb) (list-ref entries (- i 1)))))
             (set-mb-recalled! mb (and (> i 0) text))
             (set-input! mb text))))))

(define-command (minibuffer-previous-history s n)
  "Put the entry before in the minibuffer's history in the input.
What was typed is kept: \\[minibuffer-next-history] past the newest
entry puts it back."
  (history-move! s n))

(define-command (minibuffer-next-history s n)
  "Put the entry after in the minibuffer's history in the input.
After the newest, it is what was typed."
  (history-move! s (- n)))

(define-command (minibuffer-abort s n)
  "Close the minibuffer; panes go back to how they were before previews."
  (open-minibuffer s)
  (abort-minibuffer! s)
  (message! s "Quit"))

(define (minibuffer-replace-document! s d new-view)
  "Make \\[minibuffer-abort] in S bring back no view of the document D.
Panes it would bring back showing D show (NEW-VIEW) instead."
  (let ((mb (minibuffer s)))
    (when mb
      (let* ((r (mb-restore mb))
             (gone? (lambda (v) (document=? (view-document v) d)))
             (focused (if (gone? (caddr r)) (new-view) (caddr r))))
        (set-mb-restore! mb (if (gone? (caddr r))
                                (list (map (lambda (v) (cond ((eq? v (caddr r)) focused) ((gone? v) (new-view)) (else v))) (car r))
                                      (cadr r) focused (view-ranges focused) (view-scroll focused) (list-ref r 5))
                                (cons (map (lambda (v) (if (gone? v) (new-view) v)) (car r)) (cdr r))))))))

(define (abort-minibuffer! s)
  "Close the minibuffer of session S, undoing its previews.
The operation it read for is cancelled."
  (let* ((mb (minibuffer s)) (op (mb-operation mb)) (hold (mb-hold mb)))
    ;; Released once its previews are undone, cancelled.
    (set-mb-hold! mb #f)
    (close-minibuffer! s)
    ;; The panes go back and the operation is cancelled even when undoing
    ;; the previews raises.
    (dynamic-wind
     (lambda () #f)
     (lambda () (when (mb-abort mb) (with-pane s (lambda () ((mb-abort mb) s)))))
     (lambda ()
       (dynamic-wind
        (lambda () #f)
        (lambda ()
          (when (mb-preview mb)
            (let ((r (mb-restore mb)))
              (set-session-panes! s (car r) (cadr r))
              (set-session-tree! s (list-ref r 5))
              ;; The focused pane's view, which is the one saved unless
              ;; another session took it meanwhile.
              (view-set-ranges! (pane-view s) (cadddr r) 0)
              (view-set-scroll! (pane-view s) (list-ref r 4)))))
        (lambda ()
          (when op
            (operation-cancelled! op)
            (operation-release! op hold))))))))

;;; Acting on targets

(define (take-target s c)
  "Do the default action on the target of candidate C in session S.
This is how `completing-read` accepts by default."
  (if (target? (candidate-target c))
      (act-default! s (candidate-target c))
      (error "No target for" (candidate-text c))))

(define %extra-actions #f)
(define (set-extra-actions! proc)
  "Register PROC as the lazy dispatcher for extra target action operations."
  (set! %extra-actions proc))

(define (extra-action op . args)
  "Invoke lazy extra-actions dispatcher with OP and ARGS."
  (unless %extra-actions (actions-for 'file))
  (apply %extra-actions op args))

(define (collect-candidates-buffer! s title cands #:total [total #f])
  "Open a `*Targets*` buffer named TITLE for CANDS in session S.
Optional TOTAL is the full match count before bounding."
  (extra-action 'collect s title cands (or total (length cands))))

(define (act-on! s t name #:minibuffer-context [mb-ctx #f])
  "Choose an action on target T, named NAME, in session S.
Optional MB-CTX enables batch/meta keys (E, S, A)."
  (extra-action 'act-on s t name mb-ctx))

(define-command (minibuffer-toggle-mark s n)
  "Mark or unmark the selected candidate for batch actions, then move next."
  (let ((mb (open-minibuffer s)))
    (extra-action 'toggle-mark s mb (mb-marked mb) set-mb-marked! minibuffer-next)))

(define-command (minibuffer-collect s n)
  "Collect matching minibuffer candidates into a `*Targets*` buffer."
  (let ((mb (open-minibuffer s)))
    (extra-action 'collect-cmd s (mb-prompt mb) (minibuffer-candidates-bounded mb 200))))

(define act-all-limit 1000
  "The most matches \\[minibuffer-act-all] acts on without marks.
More are refused, to be narrowed or marked first: acting on every line
of a large search would take minutes.")

(define-command (minibuffer-act-all s n)
  "Act on all marked candidates, or all matches if none are marked.
Without marks, at most `act-all-limit` matches."
  (let ((mb (open-minibuffer s)))
    (if (pair? (mb-marked mb))
        (extra-action 'act-all s (mb-marked mb))
        (let ((total (matches mb)))
          (if (> total act-all-limit)
              (message! s (string-append (number->string total) " matches are too many to act on all; narrow them or mark some"))
              (extra-action 'act-all s (minibuffer-candidates s)))))))

(define-command (minibuffer-act s n)
  "Act on the selected candidate's target in the minibuffer.
Falls back to the input target; closes the minibuffer first."
  (let ((mb (open-minibuffer s)))
    (extra-action 'act s mb (mb-prompt mb) (mb-input-target mb) (mb-marked mb)
                  (lambda (limit) (minibuffer-candidates-bounded mb limit)))))

(define (target-at-point s)
  (or (extra-action 'region-target s)
      (target-at (doc s) (point s))
      (error "No target at point")))

(define-command (act-at-point s n)
  "Act on the target at point: choose an action for its kind."
  (let ((t (target-at-point s)))
    (act-on! s t (symbol->string (target-kind t)))))

(define-command (act-default-at-point s n)
  "Do the default action on the target at point."
  (act-default! s (target-at-point s)))

(define minibuffer-map (make-keymap)
  "The keys of the minibuffer, in either profile.")

(for-each (lambda (b) (define-key! minibuffer-map (car b) (cadr b)))
          '(("C-n" minibuffer-next) ("<down>" minibuffer-next) ("C-p" minibuffer-previous) ("<up>" minibuffer-previous)
            ("M-<" minibuffer-first) ("M->" minibuffer-last)
            ("M-p" minibuffer-previous-history) ("M-n" minibuffer-next-history)
            ("RET" minibuffer-accept) ("M-RET" minibuffer-accept-input) ("TAB" minibuffer-complete)
            ("M-SPC" minibuffer-insert-separator)
            ("C-g" minibuffer-abort) ("ESC" minibuffer-abort)
            ("C-;" minibuffer-act) ("C-." minibuffer-act) ("C-c a" minibuffer-act)
            ("C-SPC" minibuffer-toggle-mark) ("C-c S" minibuffer-collect) ("C-c A" minibuffer-act-all)
            ;; Editing the input.
            ("C-f" forward-char) ("C-b" backward-char) ("M-f" forward-word) ("M-b" backward-word)
            ("C-a" beginning-of-line) ("C-e" end-of-line) ("<left>" backward-char) ("<right>" forward-char)
            ("<home>" beginning-of-line) ("<end>" end-of-line)
            ("C-d" delete-char) ("<delete>" delete-forward-char) ("DEL" delete-backward-char)
            ("M-d" kill-word) ("M-DEL" backward-kill-word) ("C-k" kill-line) ("C-y" yank)
            ("C-/" undo)))

;; The binding of KEYS in MAPS, the first map binding them winning.
(define (minibuffer-binding maps keys)
  (and (pair? maps) (or (lookup-key (car maps) keys) (minibuffer-binding (cdr maps) keys))))

(define (minibuffer-insert-text! s text)
  "Insert committed TEXT in S's minibuffer and refresh its candidates."
  (sset! s 'mb-pending '())
  (insert-text! s text "new")
  (preview! s))

(define (minibuffer-key s key)
  (let* ((keys (append (or (sget s 'mb-pending) '()) (list key)))
         (binding (minibuffer-binding (minibuffer-keymaps s) keys)))
    (cond ((keymap? binding) (sset! s 'mb-pending keys))
          ((candidate? binding)
           (sset! s 'mb-pending '())
           ;; Run through the same command/error handling as RET.
           (sset! s 'mb-keyed-choice binding)
           (run-command s 'minibuffer-accept 1 #:operation #f))
          ((symbol? binding) (sset! s 'mb-pending '()) (run-command s binding 1 #:operation #f))
          ((and (null? (cdr keys)) (printable-key? key))
           (insert-text! s (string (key-char key)) "new"))
          (else
           (sset! s 'mb-pending '())
           (message! s (string-append (string-join keys " ") " is undefined in the minibuffer")))))
  (preview! s))

;;; Choosing with one key, as Emacs's `read-multiple-choice` and Org's
;;; fast TODO selection do: the prompt in the echo area, the keys below
;;; the panes as which-key shows them, the next key taking its choice.

(define (read-multiple-choice s prompt choices accept)
  "Ask in session S for one of CHOICES with a single key.
CHOICES are (key description value [face]). PROMPT is shown in the echo
area and the choices below the panes, as which-key shows keys, each
description in its FACE if it has one. A choice's key calls (ACCEPT
session value) in the operation of the command that asked. A key may
be a sequence, as \"k x\": its first key shows the choices under it;
no key may be another's prefix. \\[keyboard-quit] quits, and another
key asks again. A prompt still open is quit first. Return at once."
  (for-each (lambda (c)
              (when (any (lambda (o) (and (not (eq? o c))
                                          (or (string=? (car o) (car c)) (string-prefix? (string-append (car c) " ") (car o)))))
                         choices)
                (error "A choice's key is another's or a prefix of it" (car c))))
            choices)
  (let ((previous (sget s 'choice-abort))) (when previous (previous)))
  (let* ((op (current-operation))
         (hold #f)
         ;; The keys typed of a longer choice key.
         (typed '())
         (hints
          (lambda ()
            (let* ((p (if (null? typed) "" (string-append (string-join typed " ") " ")))
                   (under (filter (lambda (c) (string-prefix? p (car c))) choices))
                   (seen '()))
              (append
               (filter-map
                (lambda (c)
                  (let* ((rest (substring (car c) (string-length p) (string-length (car c))))
                         (next (car (string-split rest " ")))
                         (more? (not (string=? next rest))))
                    (cond ((member next seen) #f)
                          (else (set! seen (cons next seen))
                                (if more?
                                    (list next (string-append "+" (cadr c)) #t)
                                    (append (list next (cadr c) #f) (if (pair? (cdddr c)) (list (cadddr c)) '())))))))
                under)
               (list (list "C-g" "quit" #f))))))
         (reader #f)
         ;; Both are idempotent, and leave a later prompt's state alone.
         (done! (lambda ()
                  (when (eq? (sget s 'choice-reader) reader)
                    (when (eq? (sget s 'transient) reader) (sset! s 'transient #f))
                    (sset! s 'choice-reader #f)
                    (sset! s 'choice-abort #f)
                    (sset! s 'action-prompt-hints #f)
                    (when (eq? (sget s 'which-key) 'action-prompt) (sset! s 'which-key #f)))))
         (release! (lambda (cancel?)
                     (when (and op cancel?) (operation-cancelled! op))
                     (let ((h hold))
                       (set! hold #f)
                       (when h (operation-release! op h))))))
    (set! reader
          (lambda (s key)
            (let* ((keys (string-join (append typed (list key)) " "))
                   (c (assoc keys choices)))
              (cond ((and (not c) (any (lambda (c) (string-prefix? (string-append keys " ") (car c))) choices))
                     (set! typed (append typed (list key)))
                     (message! s (string-append prompt " " keys "-")))
                    (c (done!)
                       (guard (e (#t (message! s (error-text e))))
                         (dynamic-wind
                          (lambda () #f)
                          (lambda () (if op (call-in-operation op (lambda () (accept s (caddr c)))) (accept s (caddr c))))
                          (lambda () (release! #f)))))
                    ((member key '("C-g" "ESC")) (done!) (release! #t) (message! s "Quit"))
                    (else (message! s (string-append keys " is not one of the choices. " prompt)))))))
    ;; The operation cancelled from elsewhere ends the prompt and its hold.
    (set! hold (and op (operation-hold! op #:cancel (lambda () (done!) (release! #f)))))
    ;; A pending which-key timer must not hide the choices.
    (sset! s 'which-key-token (+ 1 (or (sget s 'which-key-token) 0)))
    (sset! s 'choice-reader reader)
    (sset! s 'choice-abort (lambda () (done!) (release! #t)))
    (sset! s 'transient reader)
    (sset! s 'action-prompt-hints hints)
    (sset! s 'which-key 'action-prompt)
    (message! s prompt)))

;;; What the frontend shows: (prompt input-view rows selected
;;; input-selected?), rows around the selected one.

(define (candidate-row c spans)
  "Return candidate C as the frontend shows a row of it.
SPANS are where the input matches, highlighted."
  (let* ((text (candidate-text c))
         (runs (let loop ((at 0) (spans spans) (acc '()))
                 (cond ((null? spans) (reverse (if (< at (string-length text)) (cons (substring text at (string-length text)) acc) acc)))
                       ((< (caar spans) at) (loop at (cdr spans) acc))
                       (else (let ((from (caar spans)) (to (cadar spans)))
                               (loop to (cdr spans)
                                     (cons (list (substring text from to) 'match)
                                           (if (< at from) (cons (substring text at from) acc) acc)))))))))
    (let ((runs (if (candidate-suffix c) (append runs (list (list (string-append " " (candidate-suffix c)) 'key))) runs)))
      (if (string=? (candidate-annotation c) "")
          (list runs)
          (list runs (list (list (candidate-annotation c) 'comment)))))))

(define (editor-minibuffer s)
  "Return the minibuffer of session S for the frontend, or #f.
It is (prompt input-view rows selected input-selected?), rows around
the selected one."
  (let ((mb (minibuffer s)))
    (and mb
         (let* ((n (matches mb))
                (i (mb-selected mb))
                (offset (cond ((or (not i) (< i 0)) 0)
                              ((< i (mb-offset mb)) i)
                              ((>= i (+ (mb-offset mb) minibuffer-rows)) (+ (- i minibuffer-rows) 1))
                              (else (mb-offset mb))))
                (shown (let loop ((k offset) (acc '()))
                         (if (or (>= k n) (>= k (+ offset minibuffer-rows)))
                             (reverse acc)
                             (loop (+ k 1) (cons (match-ref mb k) acc))))))
           (set-mb-offset! mb offset)
           ;; The count, unless the input is read without candidates.
           (list (if (equal? (mb-source mb) '())
                     (mb-prompt mb)
                     (string-append (cond ((mb-failure mb) "Search failed · C-c C-r retry · ")
                                           ((and (mb-slot mb) (request-pending? (mb-slot mb))) "… ")
                                           (else ""))
                                    (if (and i (>= i 0)) (number->string (+ i 1)) "*") "/" (number->string n) " " (mb-prompt mb)))
                 (mb-view mb)
                 (let* ((pat ((mb-pattern mb) (minibuffer-input* mb)))
                        (parts (if (> (string-length pat) 1024)
                                   '()
                                   (orderless-parse pat))))
                   (map (lambda (c) (candidate-row c (or (match-spans c parts) '()))) shown))
                 (and i (>= i 0) (- i offset))
                 (eqv? i -1))))))
