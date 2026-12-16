;;; Run a command in a headless Wayland session (sway), never the
;;; desktop's:
;;;
;;;   target/debug/techne run crates/techne-window/headless.scm COMMAND...
;;;
;;; Inside, WAYLAND_DISPLAY is the headless sway and DISPLAY is unset, so
;;; a window cannot land on the real desktop. `grim FILE.png` takes a
;;; screenshot and `wtype` types. Each wtype is a new virtual keyboard,
;;; and the keys it sends before the window has its keymap are lost: one,
;;; or several while a debug build is busy drawing. So start each with a
;;; key and a pause, `wtype -k Shift_L -s 300 ...`, and check what
;;; arrived by saving the file, not only by looking. With a GPU render
;;; node, sway composites the client's GPU buffers; without one it falls
;;; back to software rendering. Needs `nix develop .#window`. It exits as
;;; COMMAND does.

(import (techne) (techne crypto) (srfi 115))

(define command (cdr (command-line)))
(when (null? command)
  (display "usage: techne run headless.scm COMMAND...\n" (current-error-port))
  (exit 2))

;; A render node Mesa drives: sway is pointed at Mesa's EGL below, and on
;; NVIDIA's node the client's EGL initialization fails (wgpu then
;; crashes in its EGL debug callback).
(define render
  (let ((nodes (guard (e (#t '()))
                 (filter (lambda (n) (string-prefix? "renderD" n)) (directory-list "/dev/dri")))))
    (find (lambda (node)
            (let ((driver (guard (e (#t ""))
                            (file-truename (string-append "/sys/class/drm/" node "/device/driver")))))
              (not (regexp-search '(: "/nvidia" eos) driver))))
          nodes)))

;; Prefer the render node's Mesa on NixOS. On CI there is no system
;; vendor directory. Even with Sway on pixman, a nested compositor needs
;; the window shell's Mesa EGL vendor to create its host surface.
(define system-egl "/run/opengl-driver/share/glvnd/egl_vendor.d/50_mesa.json")
(define mesa-egl
  (if (file-exists? system-egl) system-egl (get-environment-variable "TECHNE_SOFTWARE_EGL_DRIVER")))
(define egl (if mesa-egl `(("__EGL_VENDOR_LIBRARY_FILENAMES" . ,mesa-egl)) '()))

;; Nothing from the desktop's session.
(define desktop '(("WAYLAND_DISPLAY" . #f) ("DISPLAY" . #f) ("SWAYSOCK" . #f)))

;; What COMMAND needs to draw here whatever the machine has. Without a
;; render node, Mesa's software Vulkan driver, which the window shell
;; names (as CI uses it); and the shell's fonts, monospace among them, so
;; that a screenshot's columns line up as on a desktop. Neither replaces
;; a choice already made in the environment, and this never runs on the
;; desktop, so neither overrides its driver or fonts.
(define (unless-set name value)
  (if (and value (not (get-environment-variable name))) `((,name . ,value)) '()))
(define drawing
  ;; VK_ICD_FILENAMES is the older name of VK_DRIVER_FILES, which the
  ;; Vulkan loader prefers, and which would hide drivers VK_ADD_DRIVER_FILES
  ;; adds: a choice made with any of them is kept.
  (append (if (or render (get-environment-variable "VK_ICD_FILENAMES") (get-environment-variable "VK_ADD_DRIVER_FILES")) '()
              (unless-set "VK_DRIVER_FILES" (get-environment-variable "TECHNE_SOFTWARE_VULKAN_DRIVER")))
          (unless-set "FONTCONFIG_FILE" (get-environment-variable "TECHNE_HEADLESS_FONTCONFIG"))))

;; Sway in DIR, until COMMAND ends: its status. Leaving, however it
;; leaves (an error, or this interrupted by Ctrl-C, SIGTERM or SIGHUP),
;; kills COMMAND's processes and sway's.
(define (session)
  (call-with-output-file (in-dir "sway.conf")
    (lambda (p)
      (display "xwayland disable\noutput HEADLESS-1 resolution 1600x1000 scale 1\ndefault_border none\n" p)))
  (call-with-process "sway" (list "-c" (in-dir "sway.conf"))
    (lambda (sway)
      (let wait ((tries 100))
        (unless (file-exists? (in-dir "wayland-1"))
          (when (or (zero? tries) (process-exited? sway))
            (for-each (lambda (log) (display (file->string (in-dir log)) (current-error-port)))
                      '("sway.log" "sway.err"))
            (error "headless: sway did not start"))
          (sleep 50)
          (wait (- tries 1))))
      (call-with-process (car command) (cdr command) process-wait
        #:stdin 'inherit #:stdout 'inherit #:stderr 'inherit
        #:environment (append desktop egl drawing
                              `(("XDG_RUNTIME_DIR" . ,dir) ("WAYLAND_DISPLAY" . "wayland-1")))))
    #:stdin 'null #:stdout (in-dir "sway.log") #:stderr (in-dir "sway.err")
    #:environment (append desktop egl
                          `(("XDG_RUNTIME_DIR" . ,dir) ("WLR_BACKENDS" . "headless")
                            ("WLR_LIBINPUT_NO_DEVICES" . "1"))
                          (if render
                              `(("WLR_RENDER_DRM_DEVICE" . ,(string-append "/dev/dri/" render)))
                              '()))))

;; A directory of its own for sway's socket, its owner's only, as
;; XDG_RUNTIME_DIR must be.
(define dir
  (let make ((tries 16))
    (let ((path (string-append (or (get-environment-variable "TMPDIR") "/tmp")
                               "/techne-headless." (hex-encode (random-bytes 6)))))
      (cond ((guard (e ((zero? tries) (raise e)) (#t #f)) (create-directory path #o700) #t) path)
            (else (make (- tries 1)))))))
(define (in-dir name) (string-append dir "/" name))

;; The directory goes whatever happens once it is made.
(define status
  (dynamic-wind (lambda () #f) session (lambda () (delete-path dir #t))))
;; A command killed by a signal exits as a shell says so.
(exit (if (pair? status) (+ 128 (cadr status)) status))
