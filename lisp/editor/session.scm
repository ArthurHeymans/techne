;;; Editing sessions: views in panes, driven by one key profile.
;;;
;;; A session is a property table, so profiles and packages keep their own
;;; state on it. It holds its panes (views, techne-editor), the focused one
;;; and a profile (keymaps.scm). While the minibuffer is open, commands edit
;;; its input (`session-view`).
;;;
;;; Each frontend attached to the runtime has a session of its own
;;; (EDITOR.md, section 6); they share the documents and buffers.

(require "keymaps.scm")

(provide make-session make-session-for-view sget sset! current-session set-current-session!
         attach-session! detach-session! attached-sessions shown-views add-unseen-session!
         session-view session-document session-panes session-focus set-session-panes! focus-view! view=? view-point
         session-tree set-session-tree! tree-leaves split-pane! delete-pane! pane-places
         pane-view set-pane-view! document=?
         private-document? set-document-private-hook!)

(define %document-private-hook
  (lambda (d)
    (and d (eq? (guard (e (#t #f)) (document-retention d)) 'none))))

(define (set-document-private-hook! proc)
  "Register PROC used by `private-document?` to check document privacy."
  (unless (procedure? proc)
    (error "set-document-private-hook!: expected procedure" proc))
  (set! %document-private-hook proc))

(define (private-document? d)
  "Return #t if D is a document using the private profile."
  (and (%document-private-hook d) #t))

(define (sget s k)
  "Return the value of the key K in the session S, or #f."
  (hash-table-ref/default s k #f))
(define (sset! s k v)
  "Store V as the value of the key K in the session S."
  (hash-table-set! s k v))

(define (make-session doc actor profile)
  "Return a new session over a new view of DOC, made by ACTOR.
PROFILE is the key profile that decides what keys mean."
  (make-session-for-view (make-view doc actor) profile))

(define (make-session-for-view view profile)
  "Return a new session showing VIEW in one pane, keys read by PROFILE."
  (let ((s (make-hash-table)))
    (set-session-panes! s (list view) 0)
    (sset! s 'profile profile)
    ((profile-init profile) s)
    s))

;;; Panes: the views shown, in order, and the focused one; and how they
;;; tile the frame, a tree as Emacs's windows (EDITOR.md, section 9). A
;;; leaf is a pane's index; a split is (split dir parts), DIR `below` or
;;; `right`, PARTS a list of (share . tree), the shares summing to 1.

(define (session-panes s)
  "Return the views the panes of session S show, in order."
  (sget s 'panes))
(define (session-focus s)
  "Return the index of the focused pane of session S."
  (sget s 'focus))

(define (set-session-panes! s views focus)
  "Make VIEWS the panes of session S, the one at FOCUS focused.
With as many views as the tiling has panes, the tiling stays; else
the panes are stacked evenly. A view another attached session shows
is split, so that S gets a view of its own."
  (sset! s 'panes (map (lambda (v) (if (shown-elsewhere? s v) (view-split v) v)) views))
  (sset! s 'focus focus)
  ;; A buffer can reuse its last view in another pane. Retire ownership
  ;; as soon as the output view leaves this layout, not on the next toggle.
  (let ((v (sget s 'popped)))
    (when (and v (or (null? (cdr views)) (not (any (lambda (p) (view=? p v)) (session-panes s)))))
      (sset! s 'popped #f)))
  (unless (and (sget s 'tree) (= (length (tree-leaves (sget s 'tree))) (length views)))
    (sset! s 'tree (stacked (length views)))))

(define (session-tree s)
  "Return how the panes of session S tile the frame.
A leaf is a pane's index; a split is (split dir parts), DIR `below` or
`right` and PARTS a list of (share . tree), the shares summing to 1."
  (sget s 'tree))
(define (set-session-tree! s tree)
  "Make TREE the tiling of the panes of session S."
  (sset! s 'tree tree))

(define (stacked n)
  (if (= n 1) 0 (list 'split 'below (map (lambda (i) (cons (/ 1.0 n) i)) (iota n)))))

(define (tree-leaves t)
  "Return the indices of the panes in the tiling T, in order."
  (if (integer? t) (list t) (append-map (lambda (p) (tree-leaves (cdr p))) (caddr t))))

;; The tree with each leaf K replaced by (F K): a number or a tree.
(define (tree-map t f)
  (if (integer? t) (f t) (list 'split (cadr t) (map (lambda (p) (cons (car p) (tree-map (cdr p) f))) (caddr t)))))

(define (split-pane! s dir view)
  "Split the focused pane of session S in two, in DIR.
DIR is `below` or `right`; the new pane, after it, shows VIEW. The
panes after it move up one; the focus stays."
  (let ((i (session-focus s)) (panes (session-panes s)))
    (sset! s 'tree (tree-map (session-tree s)
                             (lambda (k)
                               (cond ((< k i) k)
                                     ((> k i) (+ k 1))
                                     (else (list 'split dir (list (cons 0.5 i) (cons 0.5 (+ i 1)))))))))
    (sset! s 'panes (append (take panes (+ i 1)) (list view) (drop panes (+ i 1))))))

(define (delete-pane! s i)
  "Delete pane I of session S.
Its space goes to the part before it, else after it, whose nearest pane
gets the focus."
  (define (without t)
    (if (integer? t)
        t
        (let* ((parts (caddr t))
               (k (list-index (lambda (p) (equal? (cdr p) i)) parts)))
          (if k
              (let* ((gone (car (list-ref parts k)))
                     (to (if (> k 0) (- k 1) 1))
                     (heir (cdr (list-ref parts to)))
                     (rest (filter-map (lambda (j)
                                         (let ((p (list-ref parts j)))
                                           (cond ((= j k) #f)
                                                 ((= j to) (cons (+ (car p) gone) (cdr p)))
                                                 (else p))))
                                       (iota (length parts)))))
                (sset! s 'heir (if (> k 0) (last (tree-leaves heir)) (car (tree-leaves heir))))
                (if (null? (cdr rest)) (cdr (car rest)) (list 'split (cadr t) rest)))
              (list 'split (cadr t) (map (lambda (p) (cons (car p) (without (cdr p)))) parts))))))
  (let* ((tree (without (session-tree s)))
         (heir (sget s 'heir))
         (panes (session-panes s)))
    (sset! s 'tree (tree-map tree (lambda (k) (if (> k i) (- k 1) k))))
    (when (and (sget s 'popped) (or (= (length panes) 2) (view=? (list-ref panes i) (sget s 'popped))))
      (sset! s 'popped #f))
    (sset! s 'panes (append (take panes i) (drop panes (+ i 1))))
    (sset! s 'focus (if (> heir i) (- heir 1) heir))))

(define (pane-places s)
  "Return where each pane of session S is in the frame, in order.
Each is (x y w h), fractions of the frame."
  (let ((places (make-vector (length (session-panes s)) #f)))
    (let place ((t (session-tree s)) (x 0.0) (y 0.0) (w 1.0) (h 1.0))
      (if (integer? t)
          (vector-set! places t (list x y w h))
          (let loop ((parts (caddr t)) (at 0.0))
            (unless (null? parts)
              (let ((share (car (car parts))))
                (if (eq? (cadr t) 'right)
                    (place (cdr (car parts)) (+ x (* w at)) y (* w share) h)
                    (place (cdr (car parts)) x (+ y (* h at)) w (* h share)))
                (loop (cdr parts) (+ at share)))))))
    (vector->list places)))
(define (view=? a b)
  "Return #t if the views A and B are the same view.
The host may hand Lisp a new handle to a view it has already, so views
are compared by their ids."
  (= (view-id a) (view-id b)))

(define (focus-view! s view)
  "Focus the pane of session S showing VIEW; return #f if none does."
  (let loop ((vs (session-panes s)) (i 0))
    (cond ((null? vs) #f)
          ((view=? (car vs) view) (sset! s 'focus i) #t)
          (else (loop (cdr vs) (+ i 1))))))

(define (session-view s)
  "Return the view the commands of session S act on.
That is the focused pane's, or the minibuffer's input while it is
open."
  (or (sget s 'input-view) (pane-view s)))
(define (session-document s)
  "Return the document of the view the commands of session S act on."
  (view-document (session-view s)))

(define (view-point v)
  "Return the head of the primary range of view V: its point."
  (cadr (list-ref (view-ranges v) (view-primary v))))

(define (pane-view s)
  "Return the view of the focused pane of session S."
  (list-ref (session-panes s) (session-focus s)))
(define (set-pane-view! s view)
  "Show VIEW in the focused pane of session S."
  (let ((panes (session-panes s)) (i (session-focus s)))
    (set-session-panes! s (append (take panes i) (list view) (drop panes (+ i 1))) i)))

(define (document=? a b)
  "Return #t if the documents A and B are the same document.
Each handle Lisp gets is a new object, so documents are compared by
their ids."
  (= (document-id a) (document-id b)))

;; The session whose input is handled, or was last: the one code evaluated
;; from the editor acts on.
(define %session #f)
(define (current-session)
  "Return the session whose input is handled, or was last.
That is the one evaluated code acts on; #f with no frontend attached."
  %session)
(define (set-current-session! s)
  "Make S the session evaluated code acts on."
  (set! %session s))

;; The sessions of the frontends attached, in the order they attached.
(define %sessions '())

(define (attached-sessions)
  "Return the sessions of the frontends attached, in attaching order."
  %sessions)
(define (attach-session! s)
  "Add S to the sessions of attached frontends and make it current."
  (set! %sessions (append %sessions (list s)))
  (set-current-session! s))
(define (detach-session! s)
  "Take S off the sessions of attached frontends.
When it was current, the first one left is current instead."
  (set! %sessions (remove (lambda (x) (eq? x s)) %sessions))
  (when (eq? %session s)
    (set-current-session! (and (pair? %sessions) (car %sessions)))))

;; Sessions no frontend shows, which have views of their own as attached
;; ones do: that of programs evaluating (`techne eval --detached`).
(define %unseen '())

(define (add-unseen-session! s)
  "Make S, a session no frontend shows, keep views of its own.
A view S shows is not shown in another session, as one an attached
session shows is not: its caret and scrolling are S's."
  (set! %unseen (cons s %unseen)))

(define (shown-elsewhere? s v)
  (any (lambda (o) (and (not (eq? o s)) (any (lambda (p) (view=? p v)) (session-panes o))))
       (append %sessions %unseen)))

(define (shown-views s)
  "Return the views shown in the panes of S and of every other session.
Those are the attached sessions and those no frontend shows."
  (append-map session-panes (cons s (remove (lambda (x) (eq? x s)) (append %sessions %unseen)))))
