;;; syncworthy-workspace-live.el --- Tests against a real Syncworthy server  -*- lexical-binding: t; -*-

;; Needs a running Syncworthy server on a SCRATCH COPY of a project, and the
;; built syncworthy_bridge:
;;
;;   SWW_LIVE_URL=127.0.0.1:PORT        the server
;;   SWW_LIVE_DIR=/scratch/copy         the directory the server serves
;;   SWW_LIVE_BRIDGE=.../syncworthy_bridge
;;   SWW_LIVE_TMPDIR=/scratch           where mirrors and state go
;;   SWW_LIVE_FILE=README.md            a text file of the project (project-relative)
;;
;; Without them the tests are skipped.  They write to the served project.

(require 'ert)
(require 'cl-lib)
(require 'syncworthy-workspace)

(defun sww-live--env (name) (getenv name))

(defun sww-live--wait (pred &optional timeout)
  (let ((deadline (+ (float-time) (or timeout 20))) r)
    (while (and (not (setq r (funcall pred))) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    r))

(defun sww-live--file-text (file)
  (and (file-exists-p file)
       (with-temp-buffer (insert-file-contents file) (buffer-string))))

(ert-deftest sww-live-connect-edit-quit ()
  (skip-unless (and (sww-live--env "SWW_LIVE_URL") (sww-live--env "SWW_LIVE_DIR")
                    (sww-live--env "SWW_LIVE_BRIDGE") (sww-live--env "SWW_LIVE_FILE")))
  (let* ((tmp (sww-live--env "SWW_LIVE_TMPDIR"))
         (syncworthy-workspace-bridge-command (list (sww-live--env "SWW_LIVE_BRIDGE")))
         (syncworthy-workspace-mirror-directory
          (file-name-as-directory (make-temp-file (expand-file-name "mirror-" tmp) t)))
         (emacs-collab-layout-state-file (expand-file-name "state.eld" tmp))
         (emacs-collab-mirror-state-file (make-temp-name (expand-file-name "mirrors-" tmp)))
         (emacs-collab-mirror--table 'unloaded)
         (emacs-collab-layout--sizes nil)
         (emacs-collab-layout--sizes-loaded nil)
         (emacs-collab-layout--projects nil)
         (emacs-collab--connections nil)
         (syncworthy-workspace--sessions nil)
         (unrelated (generate-new-buffer "*unrelated*"))
         (served (file-name-as-directory (sww-live--env "SWW_LIVE_DIR")))
         (rel (sww-live--env "SWW_LIVE_FILE"))
         (mirror nil)
         (conn (cl-letf (((symbol-function 'read-directory-name)
                          (lambda (_p &optional dir &rest _) dir)))
                 (syncworthy-connect (sww-live--env "SWW_LIVE_URL")))))
    (save-window-excursion
      (unwind-protect
          (progn
            (should (sww-live--wait (lambda () (emacs-collab-conn-ready conn))))
            (should (sww-live--wait (lambda () (emacs-collab-layout-window 'editor))))
            (setq mirror (emacs-collab-conn-root conn))
            (should (file-in-directory-p mirror syncworthy-workspace-mirror-directory))
            (let ((roles (delq nil (mapcar (lambda (w) (window-parameter w 'emacs-collab-role))
                                           (window-list nil 'no-minibuf)))))
              (dolist (r '(editor terminal)) (should (memq r roles)))
              (should-not (memq 'preview roles)))
            ;; Open a file: attached, and an edit reaches the server.
            (let ((buf (find-file-noselect (expand-file-name rel mirror)))
                  (marker (format "sww-live-marker-%d" (random 1000000))))
              (should (sww-live--wait
                       (lambda () (with-current-buffer buf
                                    (and emacs-collab-mode
                                         (let ((d (emacs-collab--doc)))
                                           (and d (emacs-collab-doc-synced d))))))))
              (with-current-buffer buf
                (goto-char (point-max))
                (insert "\n" marker "\n"))
              (should (sww-live--wait
                       (lambda () (string-match-p marker (or (sww-live--file-text
                                                              (expand-file-name rel served)) "")))
                       30))
              (with-current-buffer buf (save-buffer)))
            ;; Writing through the workspace reaches the server too.
            (let ((new (expand-file-name "sww-live-new.txt" mirror)))
              (syncworthy-workspace-write-file new "fresh\n")
              (should (sww-live--wait
                       (lambda () (equal (sww-live--file-text (expand-file-name "sww-live-new.txt" served))
                                         "fresh\n"))
                       30)))
            (let ((proc (emacs-collab-conn-process conn)))
              (syncworthy-quit)
              (should (sww-live--wait (lambda () (not (process-live-p proc))) 5))
              (should-not (memq conn emacs-collab--connections))
              (should-not syncworthy-workspace--sessions)
              (should (buffer-live-p unrelated))
              (should (= 1 (length (window-list nil 'no-minibuf))))))
        (ignore-errors (syncworthy-quit))
        (when (memq conn emacs-collab--connections) (emacs-collab-disconnect conn))
        (kill-buffer unrelated)
        (syncworthy-workspace--uninstall)
        (ignore-errors (delete-directory syncworthy-workspace-mirror-directory t))))))

(ert-deftest sww-live-bad-bridge-is-a-user-error ()
  (let ((syncworthy-workspace-bridge-command '("/no/such/bridge"))
        (syncworthy-workspace--sessions nil))
    (should-error (syncworthy-connect "127.0.0.1:1") :type 'user-error)
    (should-not syncworthy-workspace--sessions)))

(provide 'syncworthy-workspace-live)
;;; syncworthy-workspace-live.el ends here
