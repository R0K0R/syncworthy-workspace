;;; syncworthy-workspace-test.el --- Tests  -*- lexical-binding: t; -*-

;; Batch Emacs, no bridge.
;;
;;   emacs --batch -L ... -L . -l test/syncworthy-workspace-test.el \
;;         -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'syncworthy-workspace)

(defun sww-test--tmp ()
  (file-name-as-directory
   (file-truename (make-temp-file "sww-" t))))

(defun sww-test--roles ()
  (delq nil (mapcar (lambda (w) (window-parameter w 'emacs-collab-role))
                    (window-list nil 'no-minibuf))))

(defmacro sww-test--with-dir (spec &rest body)
  "SPEC is (DIR).  Run BODY with DIR a scratch project, with isolated state."
  (declare (indent 1))
  `(let* ((,(car spec) (sww-test--tmp))
          (emacs-collab-layout-state-file (expand-file-name "state.eld" ,(car spec)))
          (emacs-collab-layout--sizes nil)
          (emacs-collab-layout--sizes-loaded nil)
          (emacs-collab-layout--projects nil)
          (emacs-collab-layout-last-root nil)
          (emacs-collab--connections nil)
          (syncworthy-workspace--sessions nil)
          (syncworthy-workspace-terminal-shell nil))
     (with-temp-file (expand-file-name "README.md" ,(car spec)) (insert "# hi\n"))
     (with-temp-file (expand-file-name "b.txt" ,(car spec)) (insert "b\n"))
     (save-window-excursion
       (unwind-protect (progn ,@body)
         (ignore-errors (emacs-collab-layout-quit ,(car spec)))
         (dolist (b (buffer-list))
           (when-let* ((f (buffer-file-name b)))
             (when (string-prefix-p ,(car spec) (file-truename f))
               (with-current-buffer b (set-buffer-modified-p nil))
               (kill-buffer b))))
         (setq syncworthy-workspace--sessions nil)
         (syncworthy-workspace--uninstall)
         (ignore-errors (delete-directory ,(car spec) t))))))

;;; Pure

(ert-deftest sww-test-normalize-url-and-mirror ()
  (should (equal (syncworthy-workspace--normalize-url "host:8011") "http://host:8011"))
  (should (equal (syncworthy-workspace--normalize-url " https://h.example/ ") "https://h.example/"))
  (should-error (syncworthy-workspace--normalize-url " ") :type 'user-error)
  (let ((syncworthy-workspace-mirror-directory "/m/"))
    (should (equal (syncworthy-workspace--mirror-dir "http://127.0.0.1:8011") "/m/127.0.0.1-8011/"))
    (should (equal (syncworthy-workspace--mirror-dir "https://sw.example") "/m/sw.example/")))
  (let ((syncworthy-workspace-mirror-directory nil))
    (should-not (syncworthy-workspace--mirror-dir "https://sw.example"))))

(ert-deftest sww-test-connect-passes-selected-mirror ()
  "`syncworthy-connect' asks for the mirror and hands it to the bridge."
  (let* ((base (sww-test--tmp))
         (emacs-collab-mirror-state-file (expand-file-name "mirrors.eld" base))
         (emacs-collab-mirror--table 'unloaded)
         (syncworthy-workspace-mirror-directory nil)
         (syncworthy-workspace--sessions nil)
         (syncworthy-workspace-server-history nil)
         (chosen (file-name-as-directory (expand-file-name "picked/here" base)))
         (other (file-name-as-directory (expand-file-name "second" base)))
         (answers (list chosen other)) (prompts nil) (seen nil))
    (unwind-protect
        (cl-letf (((symbol-function 'read-directory-name)
                   (lambda (_p &optional dir &rest _) (push dir prompts) (pop answers)))
                  ((symbol-function 'syncworthy-workspace--bridge-argv) (lambda () '("true")))
                  ((symbol-function 'syncworthy-workspace--lookup-token) (lambda (_) nil))
                  ((symbol-function 'emacs-collab-connect)
                   (lambda (_argv params &optional _creds) (push (alist-get 'mirror_dir params) seen) 'conn)))
          (should (eq (syncworthy-connect "h.example:1") 'conn))
          (should (equal (car seen) (directory-file-name chosen)))
          (should (= 1 (length prompts)))
          (should (equal (syncworthy-workspace-session-service (car syncworthy-workspace--sessions))
                         "syncworthy"))
          ;; remembered: no prompt
          (setq syncworthy-workspace--sessions nil)
          (syncworthy-connect "h.example:1")
          (should (= 1 (length prompts)))
          (should (equal (car seen) (directory-file-name chosen)))
          ;; forced: prompts again from the remembered directory
          (setq syncworthy-workspace--sessions nil)
          (syncworthy-connect "h.example:1" nil t)
          (should (equal (car prompts) chosen))
          (should (equal (car seen) (directory-file-name other)))
          (should (equal (emacs-collab-mirror-remembered "syncworthy" "http://h.example:1") other))
          ;; Already open.
          (should-error (syncworthy-connect "h.example:1") :type 'user-error))
      (setq syncworthy-workspace--sessions nil)
      (syncworthy-workspace--uninstall)
      (delete-directory base t))))

(ert-deftest sww-test-connect-service-key-kind-extras ()
  "A layer's service key, kind and extras reach the session; the mirror is remembered under the key."
  (let* ((base (sww-test--tmp))
         (emacs-collab-mirror-state-file (expand-file-name "mirrors.eld" base))
         (emacs-collab-mirror--table 'unloaded)
         (syncworthy-workspace--sessions nil)
         (dir (file-name-as-directory (expand-file-name "m" base))))
    (unwind-protect
        (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) dir))
                  ((symbol-function 'syncworthy-workspace--bridge-argv) (lambda () '("true")))
                  ((symbol-function 'syncworthy-workspace--lookup-token) (lambda (_) nil))
                  ((symbol-function 'emacs-collab-connect) (lambda (&rest _) 'conn)))
          (syncworthy-workspace-connect "h.example:2" :service "layer" :kind 'layer
                                        :extras '(:a 1))
          (let ((s (car syncworthy-workspace--sessions)))
            (should (eq (syncworthy-workspace-session-kind s) 'layer))
            (should (equal (syncworthy-workspace-session-extras s) '(:a 1))))
          (should (equal (emacs-collab-mirror-remembered "layer" "http://h.example:2") dir))
          (should-not (emacs-collab-mirror-remembered "syncworthy" "http://h.example:2")))
      (setq syncworthy-workspace--sessions nil)
      (syncworthy-workspace--uninstall)
      (delete-directory base t))))

(ert-deftest sww-test-bridge-argv ()
  (let ((syncworthy-workspace-bridge-command "/definitely/not/here"))
    (should-error (syncworthy-workspace--bridge-argv) :type 'user-error))
  (let ((syncworthy-workspace-bridge-command '("sh" "-c")))
    (should (equal (cdr (syncworthy-workspace--bridge-argv)) '("-c"))))
  (let ((syncworthy-workspace-bridge-command "sh"))
    (should (syncworthy-workspace--bridge-argv))))

(ert-deftest sww-test-token-from-auth-source ()
  (let* ((dir (sww-test--tmp))
         (file (expand-file-name "authinfo" dir))
         (auth-sources (list file))
         (auth-source-cache-expiry nil))
    (unwind-protect
        (progn
          (auth-source-forget-all-cached)
          (with-temp-file file
            (insert "machine sw.example port 8011 login token password s3cret\n"
                    "machine other.example login token password nope\n"))
          (set-file-modes file #o600)
          (should (equal (syncworthy-workspace--lookup-token "http://sw.example:8011") "s3cret"))
          (should-not (syncworthy-workspace--lookup-token "http://nobody.example:8011")))
      (auth-source-forget-all-cached)
      (delete-directory dir t))))

(ert-deftest sww-test-unsynced-regexp ()
  (should (syncworthy-workspace--attach-p nil "content/7/5.typ"))
  (should (syncworthy-workspace--attach-p nil "notes/a.md"))
  (should-not (syncworthy-workspace--attach-p nil "images/a.png"))
  (should-not (syncworthy-workspace--attach-p nil "output.pdf"))
  (should-not (syncworthy-workspace--attach-p nil ".crdt/x.txt"))
  (should-not (syncworthy-workspace--attach-p nil "logs/x.log")))

(ert-deftest sww-test-attach-function-is-replaceable ()
  (let ((syncworthy-workspace-attach-function (lambda (_c p) (string-suffix-p ".md" p))))
    (should (syncworthy-workspace--attach nil "a.md"))
    (should-not (syncworthy-workspace--attach nil "a.txt"))))

(ert-deftest sww-test-install-uninstall ()
  (let ((emacs-collab-attach-predicate nil)
        (emacs-collab-need-auth-function #'ignore)
        (emacs-collab-ready-functions nil))
    (syncworthy-workspace--install)
    (should (eq emacs-collab-attach-predicate #'syncworthy-workspace--attach))
    (should (eq emacs-collab-need-auth-function #'syncworthy-workspace--need-auth))
    (syncworthy-workspace--uninstall)
    (should-not emacs-collab-attach-predicate)
    (should (eq emacs-collab-need-auth-function #'ignore))
    (should-not emacs-collab-ready-functions)))

;;; Layout

(ert-deftest sww-test-layout-args-and-hooks ()
  (let* ((s (syncworthy-workspace--make-session :root "/x/" :pdf "/x/a.pdf" :kind 'k))
         (syncworthy-workspace-terminal-shell '("/bin/sh"))
         (syncworthy-workspace-layout-args '(:tree nil))
         (syncworthy-workspace-layout-args-functions
          (list (lambda (s) (and (eq (syncworthy-workspace-session-kind s) 'k)
                                 (list :preview #'ignore :connection 'no)))
                (lambda (_s) (list :terminal "zsh")))))
    (let ((args (syncworthy-workspace--layout-args s)))
      (should (eq (plist-get args :preview) #'ignore))
      (should (equal (plist-get args :terminal) "zsh"))
      (should (null (plist-get args :tree)))
      (should (plist-member args :tree))
      (should (equal (plist-get args :pdf) "/x/a.pdf"))
      (should-not (plist-member args :connection)))
    ;; Without a layer: no preview at all.
    (let ((syncworthy-workspace-layout-args-functions nil))
      (should-not (plist-member (syncworthy-workspace--layout-args s) :preview)))))

(ert-deftest sww-test-default-main-file ()
  (sww-test--with-dir (dir)
    (let ((s (syncworthy-workspace--make-session :root dir)))
      (should (equal (syncworthy-workspace--main-file s) (expand-file-name "README.md" dir)))
      (delete-file (expand-file-name "README.md" dir))
      (should (equal (syncworthy-workspace--main-file s) (expand-file-name "b.txt" dir)))
      (let ((syncworthy-workspace-main-file-functions (list (lambda (_) "/chosen"))))
        (should (equal (syncworthy-workspace--main-file s) "/chosen"))))))

(ert-deftest sww-test-plain-layout-has-no-preview-and-quits-clean ()
  (sww-test--with-dir (dir)
    (let* ((s (syncworthy-workspace--make-session :root dir :server "http://x:1"))
           (events nil)
           (syncworthy-workspace-before-build-functions
            (list (lambda (s) (push (list 'before (syncworthy-workspace-session-main s)) events))))
           (syncworthy-workspace-after-build-functions
            (list (lambda (_s w) (push (list 'after (windowp w)) events))))
           (syncworthy-workspace-quit-functions
            (list (lambda (s) (push (list 'quit (memq s syncworthy-workspace--sessions)) events))))
           (outside (generate-new-buffer "*outside*")))
      (push s syncworthy-workspace--sessions)
      (syncworthy-workspace--install)
      (let ((editor (syncworthy-workspace--build s)))
        (should (windowp editor))
        (let ((roles (sww-test--roles)))
          (should (memq 'editor roles))
          (should (memq 'terminal roles))
          (should-not (memq 'preview roles)))
        (should (equal (buffer-file-name (window-buffer editor))
                       (expand-file-name "README.md" dir))))
      (should (equal (reverse events)
                     `((before ,(expand-file-name "README.md" dir)) (after t))))
      (should (eq (syncworthy-workspace-session-for-file (expand-file-name "b.txt" dir)) s))
      (syncworthy-quit)
      (should (equal (car events) '(quit nil)))
      (should-not syncworthy-workspace--sessions)
      (should-not (sww-test--roles))
      (should (buffer-live-p outside))
      (kill-buffer outside)
      (should-not emacs-collab-attach-predicate))))

(ert-deftest sww-test-quit-without-workspace ()
  (let ((syncworthy-workspace--sessions nil))
    (should-error (syncworthy-quit) :type 'user-error)
    (should-error (syncworthy-status) :type 'user-error)))

(ert-deftest sww-test-status-message ()
  (let* ((s (syncworthy-workspace--make-session :root "/x/" :server "http://x:1"))
         (syncworthy-workspace--sessions (list s)))
    (should (string-prefix-p "syncworthy: /x/" (syncworthy-workspace-describe s)))
    (should (string-prefix-p "layer: " (syncworthy-workspace-describe s "layer")))))

;;; Writing

(ert-deftest sww-test-write-file-plain-outside-a-session ()
  (sww-test--with-dir (dir)
    (let ((f (expand-file-name "sub/new.txt" dir)) (calls nil))
      (syncworthy-workspace-write-file f "hello")
      (should (equal (with-temp-buffer (insert-file-contents f) (buffer-string)) "hello"))
      (syncworthy-workspace-write-file f "again" (lambda (file text) (push (list file text) calls)))
      (should (equal calls (list (list f "again")))))))

(provide 'syncworthy-workspace-test)
;;; syncworthy-workspace-test.el ends here
