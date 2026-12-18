;;; Headless editor tests for org-mode and org-indent-mode.
(import (techne test))
(test-file #:script #t #:environment 'editor)
(require "../../../lisp/editor/main.scm")
(require "../../../lisp/editor/session.scm")
(require "../../../lisp/editor/dispatch.scm")
(require "../../../lisp/editor/modes.scm")
(require "../../../lisp/editor/api.scm")
(require "../../../lisp/editor/builtins.scm")

(define (editing profile filename text)
  (let ((s (start-session (make-view (make-document text) "user") profile))
        (m (mode-for-file filename)))
    (when (and (eq? m 'org-mode) (not (find-package '(techne org))))
      (activate-command-package! '(techne org)))
    (set-buffer-mode! (current-buffer s) m)
    s))

(define (text s) (document-string (session-document s)))

;; 1. Auto-mode detection for .org files
(check "mode-for-file .org" 'org-mode (mode-for-file "notes.org"))
(check "mode-for-file .md still text-mode" 'text-mode (mode-for-file "README.md"))

;; 1b. org-cycle (TAB) and org-shifttab (S-TAB) visibility cycling
(let* ((doc-str "#+TITLE: Cycle\n* Parent\nParent body\n** Child\nChild body\n")
       (s (editing "emacs" "cycle.org" doc-str))
       (v (session-view s)))
  ;; S-TAB cycles global visibility from anywhere: OVERVIEW -> CONTENTS -> SHOW ALL
  (press-keys s "S-TAB")
  (check-true "S-TAB folds to OVERVIEW" (pair? (buffer-folds v)))
  (press-keys s "S-TAB")
  (check-true "S-TAB advances to CONTENTS" (pair? (buffer-folds v)))
  (press-keys s "S-TAB")
  (check "S-TAB advances to SHOW ALL" '() (buffer-folds v))
  ;; TAB on a plain body line does not fold the enclosing heading (Emacs Org default)
  (let ((body-pos (string-contains doc-str "Parent body")))
    (view-set-ranges! v (list (list body-pos body-pos)) 0)
    (press-keys s "TAB")
    (check "TAB on body line does not fold heading" '() (buffer-folds v)))
  ;; Move to Parent: TAB -> FOLDED -> CHILDREN (Parent body + Child headline visible, Child folded)
  (let* ((cur-text (text s))
         (p-pos (string-contains cur-text "* Parent"))
         (body-pos (string-contains cur-text "Parent body"))
         (c-pos (string-contains cur-text "** Child")))
    (view-set-ranges! v (list (list p-pos p-pos)) 0)
    (press-keys s "TAB")
    (check-true "Parent FOLDED hides subtree" (pair? (buffer-folds v)))
    (press-keys s "TAB")
    (check-true "Parent CHILDREN folds Child subtree" (pair? (buffer-folds v)))
    (check "Parent CHILDREN keeps Parent body visible"
           #f
           (any (lambda (r) (and (<= (car r) body-pos) (< body-pos (cadr r)))) (buffer-folds v)))
    (view-set-ranges! v (list (list c-pos c-pos)) 0)
    (press-keys s "TAB")
    ;; Child body is now unfolded; Parent body was already visible in CHILDREN.
    (check "Child TAB unfolds Child body independently" '() (buffer-folds v))))

;; 2. Highlighting layer & org-indent-mode inlays/projections
(let* ((sample (string-append
                "#+title: Demo\n"
                "* TODO [#A] Top task [1/2] :work:\n"
                "  SCHEDULED: <2026-11-26 Thu 10:00>\n"
                "** REVIEW Sub heading\n"
                "- [ ] item one with *bold* and [[https://example.com][link]]\n"
                "#+begin_src scheme\n"
                "(+ 1 2)\n"
                "#+end_src\n"))
       (s (editing "emacs" "demo.org" sample))
       (d (session-document s))
       (layers (buffer-layers d 0 (document-length d)))
       (faces (map caddr layers)))
  (check-true "has org.keyword face" (and (member 'org.keyword faces) #t))
  (check-true "has org.heading.1 face" (and (member 'org.heading.1 faces) #t))
  (check-true "has org.heading.2 face" (and (member 'org.heading.2 faces) #t))
  (check-true "has org.stars.leading face" (and (member 'org.stars.leading faces) #t))
  (check-true "has org.todo face" (and (member 'org.todo faces) #t))
  (check-true "has org.todo.review face" (and (member 'org.todo.review faces) #t))
  (check-true "has org.priority face" (and (member 'org.priority faces) #t))
  (check-true "has org.tag face" (and (member 'org.tag faces) #t))
  (check-true "has org.planning face" (and (member 'org.planning faces) #t))
  (check-true "has org.timestamp.active face" (and (member 'org.timestamp.active faces) #t))
  (check-true "has org.cookie face" (and (member 'org.cookie faces) #t))
  (check-true "has org.checkbox face" (and (member 'org.checkbox faces) #t))
  (check-true "has org.bold face" (and (member 'org.bold faces) #t))
  (check-true "has org.link face" (and (member 'org.link faces) #t))
  (check-true "has org.block.delimiter face" (and (member 'org.block.delimiter faces) #t))
  (check-true "has org.block.body face" (and (member 'org.block.body faces) #t))
  ;; Turn on org-indent-mode and verify inlays + hang projections appear
  (toggle-mode! s 'org-indent-mode)
  (check-true "org-indent-mode produces inlays" (pair? (buffer-inlays d 0 (document-length d))))
  (check-true "org-indent-mode produces hang projections" (pair? (buffer-projections d 0 (document-length d)))))

;; 3. Navigation: next/prev/forward-same-level/backward-same-level/up
(let ((s (editing "emacs" "nav.org" "* One\n** Child\n* Two\n")))
  (press-keys s "C-c C-n")
  (check "C-c C-n moves to Child" (string-contains (text s) "** Child") (view-point (session-view s)))
  (press-keys s "C-c C-u")
  (check "C-c C-u moves to parent One" 0 (view-point (session-view s)))
  (press-keys s "C-c C-f")
  (check "C-c C-f moves to sibling Two" (string-contains (text s) "* Two") (view-point (session-view s)))
  (press-keys s "C-c C-b")
  (check "C-c C-b moves back to One" 0 (view-point (session-view s))))

;; 4. TODO cycling, priority, checkbox toggle, undo
(let ((s (editing "emacs" "todo.org" "* Alpha [0/2]\n- [ ] first\n- [ ] second\n")))
  (set-option! 'org-log-done #f #:buffer (current-buffer s))
  (press-keys s "C-c C-t t")
  (check "C-c C-t t sets TODO" "* TODO Alpha [0/2]\n- [ ] first\n- [ ] second\n" (text s))
  (press-keys s "C-c ,")
  (check "C-c , sets priority #A" "* TODO [#A] Alpha [0/2]\n- [ ] first\n- [ ] second\n" (text s))
  (press-keys s "C-n C-c C-c")
  (check "C-c C-c toggles checkbox and updates cookie"
         "* TODO [#A] Alpha [1/2]\n- [X] first\n- [ ] second\n"
         (text s))
  (press-keys s "C-/")
  (check "undo restores checkbox and cookie in one transaction"
         "* TODO [#A] Alpha [0/2]\n- [ ] first\n- [ ] second\n"
         (text s)))

;; 5. Promote/demote & move subtree (and modal profile keybindings)
(let ((s (editing "modal" "struct.org" "* First\n** Sub\n* Second\n")))
  (press-keys s "M-<down>")
  (check "M-<down> swaps First and Second" "* Second\n* First\n** Sub\n" (text s))
  (press-keys s "M-S-<right>")
  (check "M-S-<right> demotes First subtree" "* Second\n** First\n*** Sub\n" (text s))
  (press-keys s "M-S-<left>")
  (check "M-S-<left> promotes First subtree" "* Second\n* First\n** Sub\n" (text s))
  (press-keys s "SPC m p")
  (check "modal SPC m p sets priority" "* Second\n* [#A] First\n** Sub\n" (text s)))

;; 6. Heading link following
(let ((s (editing "emacs" "links.org" "* Intro\nSee [[*Target][jump]].\n* Target\nDone.\n")))
  (let ((pos (string-contains (text s) "[[*Target]")))
    (view-set-ranges! (session-view s) (list (list pos pos)) 0)
    (press-keys s "C-c C-o")
    (check "C-c C-o jumps to *Target heading" (string-contains (text s) "* Target") (view-point (session-view s)))))

;; 7. Minibuffer-driven metadata commands (schedule, deadline, tags, property, effort)
(let ((s (editing "emacs" "meta.org" "* TODO Plan\n")))
  (press-keys s "C-c C-q")
  (type-text s "work:urgent")
  (press-keys s "RET")
  (check "C-c C-q sets tags via completing-read" "* TODO Plan :work:urgent:\n" (text s))
  (press-keys s "C-c C-x p")
  (type-text s "OWNER=arthur")
  (press-keys s "RET")
  (check "C-c C-x p sets property via completing-read"
         "* TODO Plan :work:urgent:\n:PROPERTIES:\n:OWNER: arthur\n:END:\n"
         (text s))
  (press-keys s "C-c C-x e")
  (type-text s "1:30")
  (press-keys s "RET")
  (check "C-c C-x e sets EFFORT property"
         "* TODO Plan :work:urgent:\n:PROPERTIES:\n:OWNER: arthur\n:EFFORT: 1:30\n:END:\n"
         (text s)))

;; 8. Per-view folding (TAB, S-TAB, default drawer folding, caret-never-hidden, independent views)
(let* ((sample (string-append
                "* One\n"
                ":PROPERTIES:\n"
                ":ID: 1\n"
                ":END:\n"
                "Body one\n"
                "** Child\n"
                "Child body\n"
                "* Two\n"
                "Body two\n"))
       (prop-fold (list (list (string-contains sample ":ID: 1") (string-contains sample "Body one"))))
       (s (editing "emacs" "fold.org" sample))
       (v1 (session-view s))
       (v2 (view-split v1)))
  ;; Drawers are folded by default on open (matching Emacs org-cycle-hide-drawer-startup)
  (check "v1 folds :PROPERTIES: by default" prop-fold (buffer-folds v1))
  ;; Fold * One in v1; v2 remains independently at default (only :PROPERTIES: folded)
  (press-keys s "TAB")
  (check "TAB folds * One in v1"
         (list (list (string-contains sample ":PROPERTIES:") (string-contains sample "* Two")))
         (buffer-folds v1))
  (check "v2 keeps only default drawer fold (per-view isolation)" prop-fold (buffer-folds v2))
  ;; C-n from * One skips the entire folded subtree and lands on * Two!
  (press-keys s "C-n")
  (check "C-n skips folded subtree to * Two" (string-contains sample "* Two") (view-point v1))
  ;; C-p moves back to * One!
  (press-keys s "C-p")
  (check "C-p skips folded subtree back to * One" 0 (view-point v1))
  ;; Second TAB on * One enters CHILDREN (Body one visible, :PROPERTIES: and ** Child body folded)
  (press-keys s "TAB")
  (check "second TAB shows CHILDREN (drawer + child body folded)" 2 (length (buffer-folds v1)))
  (press-keys s "C-c C-n")
  (check "C-c C-n visits visible ** Child" (string-contains sample "** Child") (view-point v1))
  ;; Third TAB on * One unfolds subtree, keeping :PROPERTIES: folded (Emacs Org parity)
  (view-set-ranges! v1 '((0 0)) 0)
  (press-keys s "TAB")
  (check "third TAB unfolds subtree while keeping drawer folded" prop-fold (buffer-folds v1))
  ;; TAB on :PROPERTIES: toggles the drawer; C-c C-r reveals it
  (let ((prop-pos (string-contains sample ":PROPERTIES:")))
    (view-set-ranges! v1 (list (list prop-pos prop-pos)) 0)
    (press-keys s "TAB")
    (check "TAB unfolds default-folded :PROPERTIES: drawer" '() (buffer-folds v1))
    (press-keys s "TAB")
    (check "second TAB refolds :PROPERTIES: drawer" prop-fold (buffer-folds v1))
    (press-keys s "C-c C-r")
    (check "C-c C-r reveals folded drawer" '() (buffer-folds v1)))
  ;; S-TAB cycles OVERVIEW -> CONTENTS -> SHOW ALL (preserves drawer fold state)
  (press-keys s "S-TAB")
  (check "S-TAB OVERVIEW folds top-level headings" 2 (length (buffer-folds v1)))
  (press-keys s "S-TAB")
  (check "S-TAB CONTENTS shows all headlines" 3 (length (buffer-folds v1)))
  (press-keys s "S-TAB")
  (check "S-TAB SHOW ALL preserves manually unfolded drawer" '() (buffer-folds v1)))

;; 9. Default drawer folding (file-level PROPERTIES, heading PROPERTIES/LOGBOOK),
;;    delimiter-only TAB toggling, S-TAB/C-u TAB, and #+STARTUP: directives
(let* ((sample (string-append
                ":PROPERTIES:\n"
                ":ID: file-1\n"
                ":END:\n"
                "#+TITLE: Demo\n"
                "* Task\n"
                ":PROPERTIES:\n"
                ":ID: task-1\n"
                ":END:\n"
                ":LOGBOOK:\n"
                "- Note taken\n"
                ":END:\n"
                "#+begin_src scheme\n"
                "(+ 1 2)\n"
                "#+end_src\n"))
       (s (editing "emacs" "drawers.org" sample))
       (v (session-view s))
       (file-id (string-contains sample ":ID: file-1"))
       (task-id (string-contains sample ":ID: task-1"))
       (log-note (string-contains sample "- Note taken"))
       (src-body (string-contains sample "(+ 1 2)")))
  (define (hidden? pos)
    (and (any (lambda (r) (and (<= (car r) pos) (< pos (cadr r)))) (buffer-folds v)) #t))
  ;; All three drawers folded by default; src block unfolded by default
  (check "file-level :PROPERTIES: folded by default" #t (hidden? file-id))
  (check "heading :PROPERTIES: folded by default" #t (hidden? task-id))
  (check ":LOGBOOK: folded by default" #t (hidden? log-note))
  (check "src block unfolded by default" #f (hidden? src-body))
  ;; S-TAB OVERVIEW -> CONTENTS -> SHOW ALL keeps all drawers folded
  (press-keys s "S-TAB")
  (press-keys s "S-TAB")
  (press-keys s "S-TAB")
  (check "S-TAB SHOW ALL keeps file :PROPERTIES: folded" #t (hidden? file-id))
  (check "S-TAB SHOW ALL keeps heading :PROPERTIES: folded" #t (hidden? task-id))
  (check "S-TAB SHOW ALL keeps :LOGBOOK: folded" #t (hidden? log-note))
  ;; TAB on file-level :PROPERTIES: unfolds it; TAB inside drawer or on :END: does NOT fold it
  (view-set-ranges! v '((0 0)) 0)
  (press-keys s "TAB")
  (check "TAB unfolds file-level :PROPERTIES:" #f (hidden? file-id))
  (view-set-ranges! v (list (list file-id file-id)) 0)
  (press-keys s "TAB")
  (check "TAB inside drawer body does not fold drawer" #f (hidden? file-id))
  (let ((end-pos (string-contains sample ":END:")))
    (view-set-ranges! v (list (list end-pos end-pos)) 0)
    (press-keys s "TAB")
    (check "TAB on :END: does not fold drawer" #f (hidden? file-id)))
  ;; TAB inside src block body does not fold block; TAB on #+begin_src / #+end_src toggles it
  (let ((cur-src (string-contains (text s) "(+ 1 2)")))
    (view-set-ranges! v (list (list cur-src cur-src)) 0)
    (press-keys s "TAB")
    (check "TAB inside src block body does not fold block" #f (hidden? (string-contains (text s) "(+ 1 2)"))))
  (let* ((cur (text s))
         (beg-pos (string-contains cur "#+begin_src"))
         (end-pos (string-contains cur "#+end_src"))
         (cur-src (string-contains cur "(+ 1 2)")))
    (view-set-ranges! v (list (list beg-pos beg-pos)) 0)
    (press-keys s "TAB")
    (check "TAB on #+begin_src folds block" #t (hidden? cur-src))
    (press-keys s "TAB")
    (check "second TAB on #+begin_src unfolds block" #f (hidden? cur-src))
    (view-set-ranges! v (list (list end-pos end-pos)) 0)
    (press-keys s "TAB")
    (check "TAB on #+end_src folds block" #t (hidden? cur-src)))
  ;; C-u C-u C-u TAB unfolds everything including all drawers & blocks
  (press-keys s "C-u C-u C-u TAB")
  (check "C-u C-u C-u TAB unfolds everything including drawers" '() (buffer-folds v))
  ;; C-u C-u TAB resets to startup visibility (drawers folded again)
  (press-keys s "C-u C-u TAB")
  (let ((cur (text s)))
    (check "C-u C-u TAB resets drawers to folded"
           #t (and (hidden? (string-contains cur ":ID: file-1"))
                   (hidden? (string-contains cur ":ID: task-1"))
                   (hidden? (string-contains cur "- Note taken"))))))

;; 10. #+STARTUP: directives (overview, showeverything, nohidedrawers, hideblocks)
(let* ((s1 (editing "emacs" "s1.org" "#+STARTUP: overview\n* A\nBody A\n* B\nBody B\n"))
       (s2 (editing "emacs" "s2.org" "#+STARTUP: showeverything\n* A\n:PROPERTIES:\n:ID: 1\n:END:\n"))
       (s3 (editing "emacs" "s3.org" "#+STARTUP: hideblocks nohidedrawers\n* A\n:PROPERTIES:\n:ID: 1\n:END:\n#+begin_src scheme\n1\n#+end_src\n")))
  (check "#+STARTUP: overview folds top-level headings" 2 (length (buffer-folds (session-view s1))))
  (check "#+STARTUP: showeverything leaves drawers unfolded" '() (buffer-folds (session-view s2)))
  (let* ((t3 (text s3))
         (folds3 (buffer-folds (session-view s3)))
         (id-pos (string-contains t3 ":ID: 1"))
         (src-pos (string-contains t3 "scheme\n1")))
    (check "#+STARTUP: nohidedrawers leaves drawer unfolded"
           #f (any (lambda (r) (and (<= (car r) id-pos) (< id-pos (cadr r)))) folds3))
    (check "#+STARTUP: hideblocks folds src block"
           #t (and (any (lambda (r) (and (<= (car r) (+ src-pos 7)) (< (+ src-pos 7) (cadr r)))) folds3) #t))))

;; 11. Drawer identity stability: inserting :PROPERTIES: keeps unfolded :LOGBOOK: unfolded
(let* ((sample "* Item\n:LOGBOOK:\n- Note\n:END:\nBody\n")
       (s (editing "emacs" "stable.org" sample))
       (v (session-view s)))
  (let ((log-pos (string-contains sample ":LOGBOOK:")))
    (view-set-ranges! v (list (list log-pos log-pos)) 0)
    (press-keys s "TAB")
    (check "unfolded :LOGBOOK:" '() (buffer-folds v)))
  (view-set-ranges! v '((0 0)) 0)
  (press-keys s "C-c C-x p")
  (type-text s "OWNER=arthur")
  (press-keys s "RET")
  (let* ((t (text s))
         (folds (buffer-folds v))
         (owner-pos (string-contains t ":OWNER: arthur"))
         (note-pos (string-contains t "- Note")))
    (check "newly inserted :PROPERTIES: is folded by default"
           #t (and (any (lambda (r) (and (<= (car r) owner-pos) (< owner-pos (cadr r)))) folds) #t))
    (check "previously unfolded :LOGBOOK: stays unfolded"
           #f (any (lambda (r) (and (<= (car r) note-pos) (< note-pos (cadr r)))) folds))))

;; 12. Edge cases: UTF-8 multibyte before block, EOF closing delimiter without newline,
;;     skipped heading levels under show2levels, table immediately above drawer,
;;     and TAB indenting inside file-level drawer/block without unbound error
(let* ((utf8-src "* Café\n#+begin_src scheme\n1\n#+end_src")
       (s (editing "emacs" "utf8.org" utf8-src))
       (v (session-view s))
       (eof-pos (bytevector-length (string->utf8 utf8-src)))
       (body-pos (bytevector-length (string->utf8 "* Café\n#+begin_src scheme\n"))))
  ;; TAB at EOF on closing #+end_src without trailing newline folds the block (UTF-8 safe)
  (view-set-ranges! v (list (list eof-pos eof-pos)) 0)
  (press-keys s "TAB")
  (check "TAB at EOF on #+end_src folds block (UTF-8)"
         #t (and (any (lambda (r) (and (<= (car r) body-pos) (< body-pos (cadr r)))) (buffer-folds v)) #t)))

(let* ((skip-src "#+STARTUP: show2levels\n* Parent\n*** Too deep\nDeep body\n")
       (s (editing "emacs" "skip.org" skip-src))
       (v (session-view s))
       (deep-pos (string-contains skip-src "*** Too deep")))
  (check "show2levels hides skipped-level *** heading"
         #t (and (any (lambda (r) (and (<= (car r) deep-pos) (< deep-pos (cadr r)))) (buffer-folds v)) #t)))

(let* ((tbl-src "|a|b|\n:LOGBOOK:\n- note\n:END:\n")
       (s (editing "emacs" "tbl.org" tbl-src))
       (v (session-view s))
       (log-pos (string-contains tbl-src ":LOGBOOK:"))
       (note-pos (string-contains tbl-src "- note")))
  (view-set-ranges! v (list (list log-pos log-pos)) 0)
  (press-keys s "TAB")
  (check "TAB on :LOGBOOK: right after table unfolds drawer instead of aligning table"
         #f (any (lambda (r) (and (<= (car r) note-pos) (< note-pos (cadr r)))) (buffer-folds v))))

(let* ((fl-src ":PROPERTIES:\n:ID: 1\n:END:\n* Head\n")
       (s (editing "emacs" "fl.org" fl-src))
       (v (session-view s))
       (id-pos (string-contains fl-src ":ID: 1")))
  (view-set-ranges! v '((0 0)) 0)
  (press-keys s "TAB")
  (view-set-ranges! v (list (list id-pos id-pos)) 0)
  (press-keys s "TAB")
  (check "TAB inside file-level drawer does not fold or error" '() (buffer-folds v))
  (check "TAB inside file-level drawer does not show S-TAB hint" #f (sget s 'message)))

;; 7. S-TAB CONTENTS keeps grandchildren (*** C) visible while folding bodies
(let* ((sample "* A\nBody A\n** B\nBody B\n*** C\nBody C\n")
       (s (editing "emacs" "deep.org" sample))
       (v (session-view s))
       (c-pos (string-contains sample "*** C")))
  (press-keys s "S-TAB") ; OVERVIEW
  (press-keys s "S-TAB") ; CONTENTS
  (let ((folds (buffer-folds v)))
    (check "CONTENTS hides 3 bodies" 3 (length folds))
    (check "CONTENTS leaves *** C visible (not inside any fold)"
           #f
           (any (lambda (r) (and (> c-pos (car r)) (< c-pos (cadr r)))) folds))))


