;;; The editor's interface for extensions, the library (techne editor):
;;;
;;;   (import (techne editor))
;;;
;;; Commands (define-command), keymaps, buffers, major modes (define-mode)
;;; and minor modes with highlight layers (define-minor-mode), options
;;; (define-option, set-option!), faces (define-face, set-face!), syntax
;;; languages and their trees (define-language, node-at), hooks (add-hook!), how forms indent
;;; (set-indent!), JSON-RPC peers (rpc-connect), language servers
;;; (define-lsp-server), sessions and what
;;; commands act on. It is the library the application (main.scm) is
;;; built with, not the application: importing it loads none of the
;;; editor's own features or key bindings.

(require "session.scm")
(require "keymaps.scm")
(require "dispatch.scm")
(require "modes.scm")
(require "faces.scm")
(require "commands.scm")
(require "emacs.scm")
(require "modal.scm")
(require "targets.scm")
(require "files.scm")
(require "minibuffer.scm")
(require "buffers.scm")
(require "desktop.scm")
(require "projects.scm")
(require "views.scm")
(require "windows.scm")
(require "listings.scm")
(require "lens.scm")
(require "live.scm")
(require "indent.scm")
(require "requests.scm")
(require "operations.scm")
(require "operation-views.scm")
(require "contracts.scm")
(require "forms.scm")
(require "staging.scm")
(require "shell.scm")
(require "remote.scm")
(require "direnv.scm")
(require "syntax.scm")
(require "rpc.scm")
(require "project-settings-bridge.scm")
(require "project-settings.scm")
(require "lsp.scm")
(require "rich.scm")
(require "markdown.scm")
(require "diff.scm")
(require "recovery.scm")
(require "capture.scm")

(provide screenshot! recording-start! recording-stop!
         define-command register-command! register-command-package! advertise-package!
         command command-names run-command message!
         define-mode register-mode! define-minor-mode register-minor-mode! find-mode mode-names mode-map mode-on? toggle-mode!
         mode-name mode-doc mode-parent mode-files mode-visit mode-core? mode-chain derived-mode? mode-for-file text-mode-for-file register-mode-line-segment!
         define-option register-option! find-option option-user-only? option-directory-safe option-merge
         set-option! unset-option! option option-json-overlay explain-option
         add-option-changed-hook! remove-option-changed-hook!
         define-face register-face! find-face face-names face-doc set-face! unset-face! explain-face face-attributes
         set-palette! palette-color load-theme unload-theme
         define-language register-language! find-language language-names language-generation buffer-language path-language
         node-at node-kind node-start node-end node-named? node-parent node-children syntax-captures syntax-highlights
         define-hook add-hook! remove-hook! run-hook!
         make-buffer remember-buffer! buffer? buffer-document buffer-name buffer-mode buffer-state document-buffer current-buffer
         make-keymap keymap? keymap-name define-key! name-prefix! lookup-key keymap-sequences kbd emacs-map modal-map package-emacs-map package-modal-map minibuffer-map file-name-map desktop-map
         sget sset! session-view session-document session-panes current-session document=?
         doc ranges point move! check-editable! edit! insert-text! search! region-text replace-region! search-all goto-next!
         set-indent! indent-lines! line-starts indentation lisp-indent
         kill-ring kill-save! yank-text current-prefix
         file-document show-document! show-buffer! visit! file-visit! cancel-file-visit! file-visit-pending? save-document-in-session! buffer-list add-buffer! eval-region!
         completing-read read-multiple-choice async-source candidate candidate-text candidate-annotation candidate-target take-target candidate-table minibuffer-history
         target target? target-kind target-value target-at define-action actions-for registered-actions-for action-name action-default? act-on!
         location file-location location? location-document location-position line-candidate
         default-directory file-name show-lens! row excerpt define-view show-view! present! row-at row-target
         error-text make-generated-buffer! buffer-named set-buffer-state! session-buffer display-buffer!
         make-request-slot request! request-pending? cancel-request! append-bounded-output! log-history
         current-operation start-operation! operation? operation-serial operation-runtime operation-parent-serial operation-command
         operation-committed? operation-staged? operation-proposals operation-phase operation-outcome operation-procedure call-in-operation without-operation
         operation-failed! operation-cancelled! operation-hold! operation-release! command-joins! cancelled-condition?
         operation-record? record-operation record-command record-code code-id record-document record-revision record-prefix
         record-runs record-condition record-pending? operation-record-of find-operation-record
         undo-operation! forget-operation!
         make-choice recovery-choice? choice-label choice-doc choice-command choice-arguments choice-settles?
         condition-choices with-choices error-with-choices record-choices record-settled
         revert-document! file-text changed-on-disk? line-diff unified-diff text-lines
         pending-decisions choice-applicable choose-recovery! dismiss-decision!
         record-arguments record-unavailable-arguments record-principal record-effects record-contract record-violation take-violations!
         kept-operation-records pending-operation-records traced-operation-records operation-logs-bytes
         operation-trace-max operation-trace-bytes operations-kept-max operations-kept-bytes
         invoke make-contract command-contract contract? contract-params contract-entries contract-effects contract-expose contract-stageable
         command-schema exposed-command-schemas define-reader! command-available current-principal note-effect!
         open-command-form! argument-form? form-command form-arguments form-problems form-set-argument! form-clear-argument! form-invoke!
         review-operation-proposals accept-operation-proposals!
         text-range text-range? text-range-document text-range-from text-range-to text-range-text
         keymap-sources explain-key
         read-file-name read-directory-name normal-directory abbreviate-path absolute-path project-root
         set-buffer-name! set-buffer-mode! drop-buffer! show-in-other-pane! pop-to-buffer! move-path! delete-path-and-buffers!
         session-focus set-session-panes! session-tree set-session-tree! request-view!
         make-listing-buffer! listing-redisplay! listing-row listing-mark listing-marked listing-targets
         listing-key-at listing-goto! listing-get listing-set! listing?
         save-document! reload-document! directory-entries path-exists?
         document-codec document-codec-envelope document-private? document-logical-path document-save-description
         codec? codec-name codec-doc codec-private? codec-priority
         codec-result? make-codec-result codec-result-text codec-result-envelope
         register-codec! define-codec find-codec codec-names
         codec-for-path codecs-for-path path-private-by-codec? codec-logical-path codec-init-envelope
         codec-decode codec-encode codec-save-description
         default-codec-max-bytes default-codec-timeout default-gzip-program
         default-gpg-program default-gpg-homedir default-gpg-recipients default-gpg-id-roots
         default-gpg-trust-file-recipients default-gpg-armor default-gpg-batch default-gpg-timeout
         default-age-program default-age-identities default-age-recipients default-age-recipients-file
         default-age-recipient-roots default-age-armor default-age-timeout
         remote-path? location-route location-path location-prefix location-at define-method method-names
         hop? hop-method hop-user hop-host hop-port
         location-endpoint remote-endpoints call-with-process-at
         execution-site? execution-site-for
         execution-site-route execution-site-directory
         env-snapshot-status
         execution-site-env-snapshot execution-site-cached-snapshot
         execution-site-resolved-environment execution-site-find-program
         execution-site-needs-eval? execution-site-watched-path?
         execution-site-invalidate!
         spawn-at-site call-with-process-at-site
         rpc-connect rpc? rpc-request! rpc-notify! rpc-reply! rpc-close! rpc-closed? rpc-process rpc-waiting rpc-unsupported rpc-timeout
         define-lsp-server register-lsp-server! lsp-server-names lsp-server-doc lsp-attach! lsp-buffer-sessions
         lsp-session-env-id lsp-effective-settings lsp-refresh-configuration!
         make-settings-context settings-context? json-unset json-unset? json-object-overlay json-object-compose-overlays
         project-settings-load! project-settings-cached-snapshot project-settings-invalidate! project-settings-invalidate-ancestors!
         default-trust-store-path project-trust-verdict project-trust-entries project-trust-clear-memory!
         project-settings-approve! project-settings-deny! project-settings-revoke!
         add-project-settings-changed-hook! remove-project-settings-changed-hook!
         buffer-project-settings-pending buffer-project-settings-diagnostics
         rich-present! rich-splice! rich-units make-rich-buffer! rich-code-language markdown->rich markdown-render! markdown-escape buffer-projections)

(%name-library '(techne editor))
