;;; Keys, keymaps and input profiles. Keys are strings in Emacs notation:
;;; "a", "C-x", "M-f", "C-M-_", and the named keys "RET", "ESC", "DEL",
;;; "SPC", "TAB". A keymap maps a key to a command's name or to a keymap (a
;;; prefix). A profile decides what a key means (dispatch.scm hands it the
;;; keys): the Emacs profile's chords, the modal one's states.

(provide kbd make-keymap keymap? define-key! lookup-key keymap-keys keymap-sequences keymap-sequences-to keymap-name name-prefix! prefix-bindings
         printable-key? key-char key-for-char
         make-profile profile? profile-name profile-init profile-key profile-click profile-keymap)

(define-record-type profile
  (make-profile name init key click keymaps)
  profile?
  (name profile-name)
  ;; (session) -> sets up the profile's state
  (init profile-init)
  ;; (session key) -> handles one key
  (key profile-key)
  ;; (session position extend?) -> handles a click the frontend resolved
  (click profile-click)
  ;; Its own keymap for each input state it has: an alist of (state .
  ;; keymap), the states `chord` and `normal`.
  (keymaps profile-keymaps))

(define (profile-keymap p state)
  "Return the keymap of the profile P for the input STATE, or #f.
STATE is `chord` or `normal`."
  (let ((km (assq state (profile-keymaps p)))) (and km (cdr km))))

(define (kbd keys)
  "Return the keys of KEYS, a key description such as `\"C-x C-s\"`."
  (string-split keys " "))

(define (key-for-char c)
  "Return the key that types the character C."
  (case c
    ((#\space) "SPC")
    ((#\newline) "RET")
    ((#\tab) "TAB")
    (else (string c))))

(define (printable-key? key)
  "Return #t if KEY types a character when it is not bound."
  (or (= (string-length key) 1) (member key '("SPC" "TAB"))))

(define (key-char key)
  "Return the character KEY types."
  (cond ((string=? key "SPC") #\space)
        ((string=? key "TAB") #\tab)
        (else (string-ref key 0))))

;;; Keymaps: key -> command name or keymap.

(define-record-type keymap
  (%make-keymap table name bindings prefix prefix-names)
  keymap?
  (table keymap-table)
  ;; What a prefix map is for, as which-key shows it ("+file").
  (name keymap-name set-keymap-name!)
  ;; Who bound what: a registry of key descriptions, whose entries in
  ;; effect `table` holds.
  (bindings keymap-bindings)
  ;; Made by %define-key! for the keys under a prefix, not bound by anyone.
  (prefix %keymap-prefix? %set-keymap-prefix!)
  ;; Scope-owned prefix labels, allocated on first `name-prefix!` call.
  (prefix-names %keymap-prefix-names %set-keymap-prefix-names!))

(define (make-keymap)
  "Return a new keymap, without bindings."
  (letrec ((km (%make-keymap (make-hash-table) #f
                             (make-registry 'bindings
                                            #:changed (lambda (keys binding)
                                                        (if binding
                                                            (%define-key! km keys binding)
                                                            (%undefine-key! km (kbd keys)))))
                             #f #f)))
    km))

(define (%ensure-prefix-names! km)
  (or (%keymap-prefix-names km)
      (let ((r (make-registry 'prefix-names
                              #:changed (lambda (keys name)
                                          (let ((m (lookup-key km (kbd keys))))
                                            (when (keymap? m) (set-keymap-name! m name)))))))
        (%set-keymap-prefix-names! km r)
        r)))

(define (%prefix-map? b) (and (keymap? b) (%keymap-prefix? b)))

(define (name-prefix! map keys name)
  "Call the prefix KEYS of MAP NAME, as which-key shows it.
KEYS is a key description; it is an error if it is no prefix."
  (unless (or (%scope-pending (current-scope)) (keymap? (lookup-key map (kbd keys))))
    (error "not a prefix" keys))
  (registry-add! (%ensure-prefix-names! map) keys name))

(define (prefix-bindings maps keys)
  "Return the bindings directly under the prefix KEYS in MAPS.
Each is (key . binding); the first map's binding of a key wins."
  (fold (lambda (map acc)
          (let ((m (lookup-key map keys)))
            (if (keymap? m)
                (append acc (filter-map (lambda (k)
                                          (and (not (assoc k acc))
                                               (cons k (hash-table-ref/default (keymap-table m) k #f))))
                                        (hash-table-keys (keymap-table m))))
                acc)))
        '()
        maps))

(define (define-key! map keys binding)
  "Bind KEYS, a key description, to BINDING in MAP.
A binding made in a scope other than the root is owned by it: shutting
the scope removes it, unless it has been rebound since. While a package
loads, the binding waits until the package is published. KEYS bound as
the prefix of longer bindings stays a prefix while they last."
  ;; kbd splits on a literal space and preserves empty fields, so joining
  ;; the pieces again would give KEYS back unchanged.
  (registry-add! (keymap-bindings map) keys binding))

;; The bindings registered in a keymap are materialized as a tree of
;; keymaps, one per prefix: a binding's own keymap, or a prefix map made
;; for the keys under it. A key that is the prefix of a longer binding is a
;; prefix map while that binding lasts, shadowing what is bound to the key
;; itself, whichever came first; when the last longer binding goes, that is
;; bound again.

(define (%define-key! km keys binding)
  (let loop ((map km) (keys (kbd keys)) (seen '()))
    (let* ((key (car keys))
           (next-seen (append seen (list key)))
           (here (hash-table-ref/default (keymap-table map) key #f)))
      (cond ((pair? (cdr keys))
             (if (keymap? here)
                 (loop here (cdr keys) next-seen)
                 (let ((m (make-keymap))
                       (names (%keymap-prefix-names km)))
                   (%set-keymap-prefix! m #t)
                   (when names
                     (let ((label (registry-ref names (string-join next-seen " "))))
                       (when label (set-keymap-name! m label))))
                   (hash-table-set! (keymap-table map) key m)
                   (loop m (cdr keys) next-seen))))
            ;; Still the prefix of longer bindings: this one waits for them.
            ((%prefix-map? here) #f)
            (else (hash-table-set! (keymap-table map) key binding))))))

;; KEYS, a list of keys, lost its binding in KM: a prefix map left empty
;; goes, uncovering what is registered for its own key.
(define (%undefine-key! km keys)
  (let walk ((map km) (keys keys) (seen '()))
    (let* ((key (car keys)) (seen (append seen (list key)))
           (here (hash-table-ref/default (keymap-table map) key #f)))
      (cond ((pair? (cdr keys))
             (when (keymap? here)
               (walk here (cdr keys) seen)
               (when (and (%prefix-map? here) (null? (keymap-keys here))) (%uncover! km map key seen))))
            ((not (%prefix-map? here)) (%uncover! km map key seen))))))

;; Bind KEY in MAP, at SEEN from KM, to what KM has registered for SEEN, or
;; to nothing.
(define (%uncover! km map key seen)
  (let ((binding (registry-ref (keymap-bindings km) (string-join seen " "))))
    (if binding
        (hash-table-set! (keymap-table map) key binding)
        (hash-table-delete! (keymap-table map) key))))

(define (keymap-keys km)
  "Return the keys bound directly in the keymap KM, unsorted."
  (hash-table-keys (keymap-table km)))

(define (keymap-sequences km)
  "Return every key sequence bound in the keymap KM.
Each is a string as `kbd` reads it."
  (append-map (lambda (key)
                (let ((b (hash-table-ref/default (keymap-table km) key #f)))
                  (if (keymap? b)
                      (map (lambda (rest) (string-append key " " rest)) (keymap-sequences b))
                      (list key))))
              (hash-table-keys (keymap-table km))))

(define (keymap-sequences-to km binding)
  "Return the key sequences the keymap KM binds to BINDING.
Each is a list of keys, as `lookup-key` takes them."
  (append-map (lambda (key)
                (let ((b (hash-table-ref/default (keymap-table km) key #f)))
                  (cond ((eq? b binding) (list (list key)))
                        ((keymap? b) (map (lambda (rest) (cons key rest)) (keymap-sequences-to b binding)))
                        (else '()))))
              (hash-table-keys (keymap-table km))))

(define (lookup-key map keys)
  "Return the binding of KEYS, a list of keys, in MAP.
That is a command's name, a keymap (KEYS is a prefix), or #f."
  (cond ((null? keys) map)
        ((not (keymap? map)) #f)
        (else (lookup-key (hash-table-ref/default (keymap-table map) (car keys) #f) (cdr keys)))))
