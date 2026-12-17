;;; syncworthy-workspace.el --- Syncworthy projects in Emacs, on emacs-collab  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Joy H.J. Lee

;; Author: Joy H.J. Lee
;; Version: 0.1
;; Package-Requires: ((emacs "30.1") (emacs-collab "0.1"))
;; Keywords: tools, collaboration
;; URL: https://github.com/R0K0R/syncworthy-workspace

;; This file is free software: you can redistribute it and/or modify it
;; under the terms of the GNU General Public License as published by the
;; Free Software Foundation, either version 3 of the License, or (at your
;; option) any later version.  It is distributed WITHOUT ANY WARRANTY.

;;; Commentary:

;; A generic Syncworthy client on emacs-collab.  The `syncworthy_bridge'
;; program mirrors a project of a Syncworthy server into a local
;; directory and keeps open buffers in sync with the server's documents;
;; this package starts it, asks where the mirror lives, finds the access
;; token in auth-source and builds a window layout around the mirror:
;; file tree, editor, terminal, and optionally a PDF (or any file) pane.
;;
;;   M-x syncworthy-connect   open a server's project as a workspace
;;   M-x syncworthy-status    state of the workspace
;;   M-x syncworthy-quit      close it all
;;
;; A layer for a particular kind of project (a Typst or LaTeX frontend,
;; say) sits on top through the hooks documented in README.md:
;; `syncworthy-workspace-connect' takes a session `:kind' and `:extras',
;; and `syncworthy-workspace-layout-args-functions',
;; `syncworthy-workspace-main-file-functions',
;; `syncworthy-workspace-before-build-functions',
;; `syncworthy-workspace-after-build-functions' and
;; `syncworthy-workspace-quit-functions' adjust the layout and clean up.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-parse)
(require 'auth-source)
(require 'emacs-collab)
(require 'emacs-collab-layout)
(require 'emacs-collab-mirror)

(defgroup syncworthy-workspace nil
  "Syncworthy projects as workspaces on emacs-collab."
  :group 'tools
  :prefix "syncworthy-workspace-")

(defcustom syncworthy-workspace-terminal-shell nil
  "Command for the terminal pane: a string, an argv list, or nil.
Nil runs $SHELL."
  :type '(choice (const :tag "$SHELL" nil)
                 (string :tag "Shell")
                 (repeat :tag "Argv" string))
  :group 'syncworthy-workspace)

(defcustom syncworthy-workspace-layout-args '(:tree t)
  "Extra `emacs-collab-layout-build' arguments, over the defaults.
The defaults are :tree, :terminal and :pdf, as the options and the
arguments of the command give them; a key given here wins."
  :type 'plist
  :group 'syncworthy-workspace)

(defcustom syncworthy-workspace-bridge-command '("syncworthy_bridge")
  "The Syncworthy bridge: an argv list, or a string naming the executable."
  :type '(choice (repeat string) string)
  :group 'syncworthy-workspace)

(defcustom syncworthy-workspace-mirror-directory nil
  "Suggested location of mirrors, as HOST-PORT below this directory.
Only the suggestion shown when asking where to keep a project's local
copy (see `emacs-collab-read-mirror-dir'); nil suggests nothing, and
`emacs-collab-mirror-root' applies."
  :type '(choice (const nil) directory)
  :group 'syncworthy-workspace)

(defcustom syncworthy-workspace-display-name nil
  "Name other participants see; nil lets the bridge choose."
  :type '(choice (const nil) string)
  :group 'syncworthy-workspace)

(defcustom syncworthy-workspace-poll-secs nil
  "Seconds between the bridge's polls of the server's file tree; nil: default."
  :type '(choice (const nil) number)
  :group 'syncworthy-workspace)

(defcustom syncworthy-workspace-max-auth-attempts 3
  "How many times a rejected token is asked for again."
  :type 'integer
  :group 'syncworthy-workspace)

(defcustom syncworthy-workspace-unsynced-regexp
  (concat "\\(?:\\`\\|/\\)\\(?:\\.[^/]+\\|logs\\|output\\|build\\)/"
          "\\|\\.\\(?:pdf\\|png\\|jpe?g\\|gif\\|webp\\|ico\\|woff2?\\|[ot]tf\\|zip\\|gz\\|bin\\)\\'")
  "Project-relative paths that are never attached for live syncing.
Binary files and build output.  The bridge still mirrors them."
  :type 'regexp
  :group 'syncworthy-workspace)

(defvar syncworthy-workspace-server-history nil
  "History of servers entered, for completion.")

;;; Extension points

(defvar syncworthy-workspace-layout-args-functions nil
  "Functions adding `emacs-collab-layout-build' arguments.
Each is called with the session and returns a plist (or nil), for example
\(:preview FN) or (:terminal \"zsh\").  They are applied in order over the
defaults and `syncworthy-workspace-layout-args', so a later key wins.  A
function acting for one kind of project checks the session's kind
\(`syncworthy-workspace-session-kind').")

(defvar syncworthy-workspace-main-file-functions nil
  "Functions choosing the file the editor opens, called with the session.
The first to return a file name wins; with none, the default is a README
or the first text file of the project.")

(defvar syncworthy-workspace-before-build-functions nil
  "Functions called with the session before the layout is built.
For setting variables the editor buffer's mode hooks read.")

(defvar syncworthy-workspace-after-build-functions nil
  "Functions called with the session and the editor window after the layout.")

(defvar syncworthy-workspace-quit-functions nil
  "Functions called with the session at the end of the layout's quit.
The session is already forgotten (not in `syncworthy-workspace--sessions').")

(defvar syncworthy-workspace-attach-function #'syncworthy-workspace--attach-p
  "Function (CONN PATH) deciding whether a file of the mirror syncs live.
It is `emacs-collab-attach-predicate' while a session is open.")

;;; Sessions

(cl-defstruct (syncworthy-workspace-session
               (:constructor syncworthy-workspace--make-session)
               (:copier nil))
  "An open server project.
KIND and EXTRAS belong to a layer on top: KIND a symbol naming it, EXTRAS
a plist it may use.  SERVICE is the key the mirror is remembered under."
  root server conn main pdf service kind extras (attempts 0))

(defvar syncworthy-workspace--sessions nil
  "Open sessions, newest first.")

(defun syncworthy-workspace--canon (dir)
  (file-name-as-directory (file-truename (expand-file-name dir))))

(defun syncworthy-workspace--session-for-conn (conn)
  (cl-find conn syncworthy-workspace--sessions :key #'syncworthy-workspace-session-conn))

(defun syncworthy-workspace-session-for-file (&optional file)
  "The session whose root holds FILE (default: the buffer's file or directory)."
  (let ((file (or file buffer-file-name default-directory)))
    (and file (not (file-remote-p file))
         (cl-find-if (lambda (s)
                       (and (syncworthy-workspace-session-root s)
                            (file-in-directory-p (file-truename file)
                                                 (syncworthy-workspace-session-root s))))
                     syncworthy-workspace--sessions))))

(defun syncworthy-workspace--current-session ()
  (or (syncworthy-workspace-session-for-file)
      (car syncworthy-workspace--sessions)
      (user-error "No Syncworthy workspace is open")))

;;; Hooks

(defvar syncworthy-workspace--previous-need-auth nil
  "The `emacs-collab-need-auth-function' we replaced.")

(defun syncworthy-workspace--attach-p (_conn path)
  (not (string-match-p syncworthy-workspace-unsynced-regexp path)))

(defun syncworthy-workspace--attach (conn path)
  (funcall syncworthy-workspace-attach-function conn path))

(defun syncworthy-workspace--install ()
  (setq emacs-collab-attach-predicate #'syncworthy-workspace--attach)
  (add-hook 'emacs-collab-ready-functions #'syncworthy-workspace--on-ready)
  (unless (eq emacs-collab-need-auth-function #'syncworthy-workspace--need-auth)
    (setq syncworthy-workspace--previous-need-auth emacs-collab-need-auth-function
          emacs-collab-need-auth-function #'syncworthy-workspace--need-auth)))

(defun syncworthy-workspace--uninstall ()
  (when (eq emacs-collab-attach-predicate #'syncworthy-workspace--attach)
    (setq emacs-collab-attach-predicate nil))
  (remove-hook 'emacs-collab-ready-functions #'syncworthy-workspace--on-ready)
  (when (eq emacs-collab-need-auth-function #'syncworthy-workspace--need-auth)
    (setq emacs-collab-need-auth-function syncworthy-workspace--previous-need-auth
          syncworthy-workspace--previous-need-auth nil)))

;;; Layout

(defun syncworthy-workspace--clean-pdf (pdf)
  (and (stringp pdf) (not (string-empty-p pdf)) (not (file-directory-p pdf)) pdf))

(defun syncworthy-workspace--default-main-file (s)
  "A README of session S's root, else its first text file, else nil."
  (let* ((root (syncworthy-workspace-session-root s))
         (ok (lambda (f)
               (and (file-regular-p f)
                    (not (string-prefix-p "." (file-name-nondirectory f)))
                    (not (string-match-p syncworthy-workspace-unsynced-regexp
                                         (file-relative-name f root)))))))
    (or (cl-find-if ok (directory-files root t "\\`README" nil))
        (cl-find-if ok (directory-files root t directory-files-no-dot-files-regexp))
        (cl-find-if ok (directory-files-recursively root "." nil
                                                    (lambda (d) (not (string-match-p "/\\." d))))))))

(defun syncworthy-workspace--main-file (s)
  (or (run-hook-with-args-until-success 'syncworthy-workspace-main-file-functions s)
      (syncworthy-workspace--default-main-file s)))

(defun syncworthy-workspace--layout-args (s)
  "The `emacs-collab-layout-build' arguments for session S."
  (let ((args (list :tree t
                    :terminal (or syncworthy-workspace-terminal-shell t)
                    :pdf (syncworthy-workspace-session-pdf s)))
        (layers (list syncworthy-workspace-layout-args)))
    (run-hook-wrapped 'syncworthy-workspace-layout-args-functions
                      (lambda (f) (push (funcall f s) layers) nil))
    (dolist (extra (nreverse layers))
      (cl-loop for (k v) on extra by #'cddr do (setq args (plist-put args k v))))
    (cl-loop for (k v) on args by #'cddr
             unless (memq k '(:root :main-file :connection :on-quit))
             append (list k v))))

(defun syncworthy-workspace--build (s)
  "Build the layout of session S and return the editor window."
  (let ((root (syncworthy-workspace-session-root s)))
    (setf (syncworthy-workspace-session-main s) (syncworthy-workspace--main-file s))
    (run-hook-with-args 'syncworthy-workspace-before-build-functions s)
    (let ((editor (apply #'emacs-collab-layout-build
                         :root root :main-file (syncworthy-workspace-session-main s)
                         :connection (syncworthy-workspace-session-conn s)
                         :on-quit (lambda (_root) (syncworthy-workspace--on-quit s))
                         (syncworthy-workspace--layout-args s))))
      (run-hook-with-args 'syncworthy-workspace-after-build-functions s editor)
      editor)))

;;; Servers

(defun syncworthy-workspace--normalize-url (server)
  "SERVER as a URL: a bare host:port means http."
  (let ((s (string-trim server)))
    (when (string-empty-p s) (user-error "No server given"))
    (if (string-match-p "\\`[a-z][a-z0-9+.-]*://" s) s (concat "http://" s))))

(defun syncworthy-workspace--host+port (url)
  "(HOST . PORT) of URL; PORT a string, or nil when implicit."
  (let* ((u (url-generic-parse-url url)) (port (url-portspec u)))
    (cons (url-host u) (and port (number-to-string port)))))

(defun syncworthy-workspace--slug (s)
  (string-trim (replace-regexp-in-string "[^[:alnum:]._-]+" "-" s) "-+" "-+"))

(defun syncworthy-workspace--mirror-dir (url)
  "Suggested mirror of the server at URL from the defcustom, or nil."
  (when syncworthy-workspace-mirror-directory
    (let ((hp (syncworthy-workspace--host+port url)))
      (file-name-as-directory
       (expand-file-name (syncworthy-workspace--slug
                          (concat (car hp) (and (cdr hp) (concat "-" (cdr hp)))))
                         syncworthy-workspace-mirror-directory)))))

(defun syncworthy-workspace--secret (found)
  (let ((s (plist-get found :secret)))
    (if (functionp s) (funcall s) s)))

(defun syncworthy-workspace--lookup-token (url)
  "The access token for the server at URL from auth-source, or nil.
The entry's host is the server's host name (and its port, if the URL has
one); the user is ignored."
  (let* ((hp (syncworthy-workspace--host+port url))
         (found (or (and (cdr hp)
                         (car (auth-source-search :host (car hp) :port (cdr hp)
                                                  :max 1 :require '(:secret))))
                    (car (auth-source-search :host (car hp) :max 1 :require '(:secret))))))
    (and found (syncworthy-workspace--secret found))))

(defun syncworthy-workspace--bridge-argv ()
  (let* ((c syncworthy-workspace-bridge-command)
         (argv (if (stringp c) (list c) c))
         (exe (car argv)))
    (unless (or (executable-find exe)
                (and (file-name-absolute-p exe) (file-executable-p exe)))
      (user-error "Syncworthy bridge not found: %s (see README.md)" exe))
    (cons (or (executable-find exe) exe) (cdr argv))))

(defun syncworthy-workspace--need-auth (conn fields reason)
  "`emacs-collab-need-auth-function' for our connections: ask for a token."
  (if-let* ((s (syncworthy-workspace--session-for-conn conn)))
      (if (>= (cl-incf (syncworthy-workspace-session-attempts s))
              syncworthy-workspace-max-auth-attempts)
          (progn (message "syncworthy-workspace: giving up after %d rejected tokens"
                          syncworthy-workspace-max-auth-attempts)
                 nil)
        (let* ((url (syncworthy-workspace-session-server s))
               (hp (syncworthy-workspace--host+port url))
               (token (read-passwd (format "Access token for %s (%s): " url
                                           (or reason "needed")))))
          (unless (string-empty-p token)
            (when (y-or-n-p "Save it in auth-source? ")
              (ignore-errors
                (let ((found (car (apply #'auth-source-search
                                         :host (car hp) :user "token" :secret token
                                         :max 1 :create t :require '(:user :secret)
                                         (and (cdr hp) (list :port (cdr hp)))))))
                  (when-let* ((fn (plist-get found :save-function))) (funcall fn)))))
            `((token . ,token)))))
    (when syncworthy-workspace--previous-need-auth
      (funcall syncworthy-workspace--previous-need-auth conn fields reason))))

(cl-defun syncworthy-workspace-connect (server &key token force-select pdf service kind extras ignore)
  "Open the project of the Syncworthy SERVER as a workspace; return its connection.
SERVER is a URL or host:port.  TOKEN, if the server wants one, is found in
auth-source when not given.  FORCE-SELECT asks again where to mirror.  PDF
is shown in a pane of its own.

This is the entry point for a layer: SERVICE is the key the chosen mirror
is remembered under (default \"syncworthy\"), KIND names the layer (a
symbol, readable as `syncworthy-workspace-session-kind') and EXTRAS is a
plist the layer's hooks may keep in the session.  IGNORE is a function
\(CONN PATH) for paths the mirror sync must not touch (a directory has a
trailing slash), on top of dotfiles, `.git', lock and backup files and
conflict copies, which are never synced; it is set on this connection only,
so each session has its own."
  (let* ((url (syncworthy-workspace--normalize-url server))
         (argv (syncworthy-workspace--bridge-argv)) ; before asking anything
         (mirror (emacs-collab-read-mirror-dir
                  (or service "syncworthy") url (syncworthy-workspace--mirror-dir url)
                  force-select))
         (token (or token (syncworthy-workspace--lookup-token url)))
         (params `((server . ,url)
                   (mirror_dir . ,(directory-file-name mirror))
                   ,@(and syncworthy-workspace-display-name
                          `((name . ,syncworthy-workspace-display-name)))
                   ,@(and syncworthy-workspace-poll-secs
                          `((poll_secs . ,syncworthy-workspace-poll-secs)))))
         (creds (and token `((token . ,token)))))
    (when (cl-find (syncworthy-workspace--canon mirror) syncworthy-workspace--sessions
                   :key #'syncworthy-workspace-session-root :test #'equal)
      (user-error "Already open: %s" url))
    (add-to-list 'syncworthy-workspace-server-history server)
    (let ((s (syncworthy-workspace--make-session
              :root (syncworthy-workspace--canon mirror) :server url
              :pdf (syncworthy-workspace--clean-pdf pdf)
              :service (or service "syncworthy") :kind kind :extras extras)))
      (push s syncworthy-workspace--sessions)
      (syncworthy-workspace--install)
      (let ((conn (emacs-collab-connect argv params creds)))
        (when (and ignore (emacs-collab-conn-p conn))
          (setf (emacs-collab-conn-sync-ignore conn) ignore))
        (setf (syncworthy-workspace-session-conn s) conn)))))

;;;###autoload
(defun syncworthy-connect (server &optional token force-select pdf)
  "Open the project of the Syncworthy SERVER as a workspace.
SERVER is a URL or host:port.  TOKEN, if the server wants one, is found in
auth-source (an entry whose host is the server's) when not given.  The
bridge (`syncworthy-workspace-bridge-command') mirrors the project into a
local directory, asked for with `emacs-collab-read-mirror-dir' the first
time and remembered per server; with a prefix argument (FORCE-SELECT)
choose again.  PDF (or anything Emacs can show) gets a pane of its own.
The layout is built once the bridge reports `ready'.  Return the
emacs-collab connection."
  (interactive
   (list (completing-read "Syncworthy server: " syncworthy-workspace-server-history
                          nil nil nil 'syncworthy-workspace-server-history)
         nil current-prefix-arg))
  (syncworthy-workspace-connect server :token token :force-select force-select :pdf pdf))

(defun syncworthy-workspace--on-ready (conn)
  "`emacs-collab-ready-functions': the mirror is complete, build the layout."
  (when-let* ((s (syncworthy-workspace--session-for-conn conn)))
    (setf (syncworthy-workspace-session-root s)
          (syncworthy-workspace--canon (emacs-collab-conn-root conn)))
    (condition-case err (syncworthy-workspace--build s)
      (error (message "syncworthy-workspace: layout failed: %s" (error-message-string err))))))

;;; Writing files of a mirror

(defun syncworthy-workspace--await-synced (buf &optional timeout)
  "Wait until BUF's document has its first text from the bridge."
  (let ((deadline (+ (float-time) (or timeout 5))))
    (while (and (buffer-live-p buf)
                (< (float-time) deadline)
                (not (with-current-buffer buf
                       (and (bound-and-true-p emacs-collab-mode)
                            (let ((d (emacs-collab--doc)))
                              (and d (emacs-collab-doc-synced d)))))))
      (accept-process-output nil 0.05))
    (and (buffer-live-p buf)
         (with-current-buffer buf
           (and (bound-and-true-p emacs-collab-mode)
                (let ((d (emacs-collab--doc))) (and d (emacs-collab-doc-synced d))))))))

(defun syncworthy-workspace-plain-write (file text)
  "Write TEXT to FILE, and refresh a buffer visiting it."
  (make-directory (file-name-directory file) t)
  (write-region text nil file nil 'silent)
  (when-let* ((buf (find-buffer-visiting file)))
    (with-current-buffer buf (revert-buffer t t t))))

(defun syncworthy-workspace-write-file (file text &optional plain-write)
  "Write FILE with TEXT, and tell the server if it is one of the server's.
A file the server has goes through its attached buffer, so the edit is a
live one.  A new file is written to the mirror and announced with a `file
create'.  Outside a server project, or while the connection is not ready,
PLAIN-WRITE (default `syncworthy-workspace-plain-write'), called with FILE
and TEXT, does the writing."
  (let* ((plain (or plain-write #'syncworthy-workspace-plain-write))
         (s (syncworthy-workspace-session-for-file file))
         (conn (and s (syncworthy-workspace-session-conn s))))
    (if (not (and conn (memq conn emacs-collab--connections)
                  (emacs-collab-conn-ready conn)))
        (funcall plain file text)
      (let ((rel (file-relative-name (file-truename (file-name-directory file))
                                     (emacs-collab-conn-root-true conn))))
        (setq rel (concat (if (equal rel "./") "" rel) (file-name-nondirectory file)))
        (if (not (file-exists-p file))
            (progn (funcall plain file text)
                   (emacs-collab-file-create conn rel text))
          (let ((buf (find-file-noselect file)))
            (if (not (syncworthy-workspace--await-synced buf))
                (funcall plain file text)
              (with-current-buffer buf
                (let ((src (generate-new-buffer " *sww-src*")))
                  (unwind-protect
                      (progn (with-current-buffer src (insert text))
                             (replace-region-contents (point-min) (point-max)
                                                      (lambda () src) 1.0))
                    (kill-buffer src)))
                (save-buffer)))))))))

;;; Quit and status

(defun syncworthy-workspace--on-quit (s)
  "What quitting adds to `emacs-collab-layout-quit': forget S, run the hooks."
  (setq syncworthy-workspace--sessions (delq s syncworthy-workspace--sessions))
  (unless syncworthy-workspace--sessions (syncworthy-workspace--uninstall))
  (run-hook-with-args 'syncworthy-workspace-quit-functions s))

(defun syncworthy-workspace-quit-session (s)
  "Close session S: its layout, its bridge, then the quit hooks."
  (emacs-collab-layout-quit (syncworthy-workspace-session-root s))
  ;; A session whose layout never came up (the bridge failed) has no on-quit.
  (when (memq s syncworthy-workspace--sessions)
    (when-let* ((c (syncworthy-workspace-session-conn s)))
      (when (memq c emacs-collab--connections) (emacs-collab-disconnect c)))
    (syncworthy-workspace--on-quit s)))

;;;###autoload
(defun syncworthy-quit ()
  "Close the Syncworthy workspace and everything it started.
`emacs-collab-layout-quit': save offer, language server, bridge, buffers,
PDF, terminal, tree."
  (interactive)
  (syncworthy-workspace-quit-session (syncworthy-workspace--current-session)))

(defun syncworthy-workspace-describe (s &optional prefix)
  "A one-line description of session S, starting with PREFIX."
  (let ((conn (syncworthy-workspace-session-conn s)))
    (format "%s: %s%s" (or prefix "syncworthy")
            (abbreviate-file-name (syncworthy-workspace-session-root s))
            (if conn
                (format " -- %s%s, %s; %d document(s), %d peer(s)"
                        (emacs-collab-conn-status conn)
                        (if-let* ((x (emacs-collab-conn-status-detail conn))) (format " (%s)" x) "")
                        (syncworthy-workspace-session-server s)
                        (hash-table-count (emacs-collab-conn-docs conn))
                        (hash-table-count (emacs-collab-conn-peers conn)))
              ""))))

;;;###autoload
(defun syncworthy-status ()
  "Show the state of the current Syncworthy workspace."
  (interactive)
  (message "%s" (syncworthy-workspace-describe (syncworthy-workspace--current-session))))

(provide 'syncworthy-workspace)
;;; syncworthy-workspace.el ends here
