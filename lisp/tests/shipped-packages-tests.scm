;;; The packages Techne ships, in packages/ beside its Lisp, and a package
;;; of this repository that depends on one of them without the editor.
(import (techne) (techne package) (techne path))
(import (techne test))
(test-file #:script #t)

;; Each manifest is one, named as its directory, and depends on nothing:
;; the editor relies on that to advertise them at start without
;; `(techne package)` (lisp/editor/builtins.scm).
(define (here) #t)
(define tests (path-directory (car (procedure-location here))))
(define shipped (path-join tests "../../packages"))
(define shipped-names
  (map (lambda (entry) (substring entry 0 (- (string-length entry) 1)))
       (filter (lambda (entry) (string-suffix? "/" entry)) (directory-list shipped))))
(check "packages are shipped" #t (pair? shipped-names))
(define shipped-manifests
  (map (lambda (name)
         (let ((m (read-package-manifest (path-join shipped name))))
           (check (string-append name ": named as (techne " name ")") (list 'techne (string->symbol name)) (manifest-name m))
           (check (string-append name ": depends on nothing") '() (manifest-dependencies m))
           m))
       shipped-names))
;; Shipped packages must be mutually disjoint in commands, options, modes,
;; suffixes, actions, defaults, global keys, and prefix labels.
(let ((unique? (lambda (xs) (= (length xs) (length (delete-duplicates xs))))))
  (check "shipped commands disjoint" #t
         (unique? (append-map (lambda (m)
                                (let ((ed (manifest-editor m)))
                                  (append (map car (editor-commands ed)) (map car (editor-modes ed)))))
                              shipped-manifests)))
  (check "shipped options disjoint" #t
         (unique? (append-map (lambda (m) (map car (editor-options (manifest-editor m)))) shipped-manifests)))
  (check "shipped mode suffixes disjoint" #t
         (unique? (append-map (lambda (m)
                                (append-map (lambda (md)
                                              (let loop ((r (cddr md)))
                                                (cond ((null? r) '()) ((eq? (car r) #:files) (cadr r)) (else (loop (cddr r))))))
                                            (editor-modes (manifest-editor m))))
                              shipped-manifests)))
  (for-each (lambda (profile)
              (let ((bs (append-map (lambda (m)
                                      (let ((blk (assq profile (editor-keys (manifest-editor m)))))
                                        (if blk (filter-map (lambda (e) (and (string? (car e)) (car e))) (cdr blk)) '())))
                                    shipped-manifests)))
                (check (string-append "shipped " (symbol->string profile) " keys disjoint") #t (unique? bs))))
            '(emacs modal)))

;; A package without the editor depending on mail, which has it too: mail's
;; libraries are found through the manifests, and nothing of the editor is
;; loaded.
(use-package-directory! (path-join tests "fixtures/digest"))
(import (techne-test digest subjects))
(check "mail's MIME library, from a package depending on mail" '("Hello" "✓ café")
       (subjects '("Subject: Hello\r\n\r\nbody" "Subject: =?UTF-8?B?4pyTIGNhZsOp?=\r\n\r\nbody")))
(check "without the editor" #f (and (member "(techne editor)" (loaded-modules)) #t))
(test-summary)
