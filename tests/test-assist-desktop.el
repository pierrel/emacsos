;;; test-assist-desktop.el --- Clean desktop entry checks -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)

(defconst test-assist-desktop--global-map (copy-keymap global-map))
(defconst test-assist-desktop--themes custom-enabled-themes)
(defconst test-assist-desktop--processes (process-list))

;; No -L or phone bootstrap: exercise the same standalone file users load.
(load (expand-file-name "../assist-desktop.el"
                        (file-name-directory (or load-file-name buffer-file-name)))
      nil t)

(ert-deftest test-assist-desktop-load-is-client-only ()
  (dolist (feature '(assist-desktop assist-web assist-web-git chat))
    (should (featurep feature)))
  (dolist (feature '(os emacsos-assist network phone-call phone-sms phone-sms-chat))
    (should-not (featurep feature)))
  (should (equal global-map test-assist-desktop--global-map))
  (should (equal custom-enabled-themes test-assist-desktop--themes))
  (should (equal (process-list) test-assist-desktop--processes))
  (should (file-regular-p emacsos-assist-web-git-helper)))

(ert-deftest test-assist-desktop-prefix-opens-list-from-ordinary-buffer ()
  "The phone's canonical Assist shortcuts also work outside desktop chat buffers."
  (let ((emacsos-assist-web--catalog nil)
        (emacsos-assist-web--catalog-state nil)
        (emacsos-assist-web--catalog-refreshing-p nil)
        requested)
    (unwind-protect
        (save-window-excursion
          (with-temp-buffer
            (dolist (binding '(("l" . emacsos-assist-web-show-thread-list)
                               ("t" . emacsos-assist-web-open-thread)
                               ("n" . emacsos-assist-web-new-thread)
                               ("h" . emacsos-assist-web-git-status)
                               ("M" . emacsos-assist-web-git-merge)
                               ("m" . emacsos-assist-web-dispatch-message)
                               ("r" . emacsos-assist-web-refresh-threads)))
              (should (eq (key-binding (kbd (concat "C-c a " (car binding))))
                          (cdr binding))))
            (cl-letf (((symbol-function 'emacsos-assist-web--request)
                       (lambda (method path _body callback &rest _args)
                         (setq requested (list method path))
                         (funcall callback nil "Offline shortcut test"))))
              (call-interactively (key-binding (kbd "C-c a l")))
              (should (derived-mode-p 'emacsos-assist-web-thread-list-mode))
              (should (equal requested '("GET" "threads"))))))
      (when-let ((buffer (get-buffer emacsos-assist-web--thread-list-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-prefix-preserves-unrelated-user-keys ()
  "Desktop shortcuts leave user maps intact and can be disabled."
  (let* ((original (current-global-map))
         (user-map (copy-keymap original))
         (loader (locate-library "assist-desktop")))
    (unwind-protect
        (progn
          (define-key user-map (kbd "C-c a x") #'ignore)
          (define-key user-map (kbd "C-c z") #'forward-char)
          (define-key user-map (kbd "C-c a l") #'backward-char)
          (use-global-map user-map)
          (let ((before (copy-keymap user-map)))
            (load loader nil t)
            (should (equal user-map before)))
          (with-temp-buffer
            (should (eq (key-binding (kbd "C-c a l")) #'emacsos-assist-web-show-thread-list))
            (should (eq (key-binding (kbd "C-c a x")) #'ignore)))
          (emacsos-desktop-assist-mode -1)
          (should (eq (key-binding (kbd "C-c a l")) #'backward-char))
          (should (eq (key-binding (kbd "C-c z")) #'forward-char)))
      (use-global-map original)
      (when (fboundp 'emacsos-desktop-assist-mode)
        (emacsos-desktop-assist-mode 1)))))

(ert-deftest test-assist-desktop-load-reads-preconfigured-catalog ()
  (let ((cache (make-temp-file "assist-desktop-cache-" t))
        (loader (locate-library "assist-desktop")))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "threads.json" cache)
            (insert "{\"threads\":[],\"repositories\":[],\"harnesses\":[]}"))
          (set-file-modes (expand-file-name "threads.json" cache) #o600)
          (with-temp-buffer
            (should
             (= 0 (call-process
                   (expand-file-name invocation-name invocation-directory)
                   nil (current-buffer) nil "-Q" "--batch"
                   "--eval" (format "(setq emacsos-assist-web-cache-directory %S)" cache)
                   "--load" loader
                   "--eval"
                   "(unless (and (eq emacsos-assist-web--catalog-state 'cached) (assq 'threads emacsos-assist-web--catalog)) (kill-emacs 1))")))))
      (delete-directory cache t))))

(ert-deftest test-assist-desktop-entry-displays-refresh-failure ()
  (let ((emacsos-assist-web--catalog nil)
        (emacsos-assist-web--catalog-state nil)
        (emacsos-assist-web--catalog-refreshing-p nil)
        (emacsos-assist-web--new-thread-pending-p nil)
        requested)
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (method path _body callback &rest _args)
                       (setq requested (list method path))
                       (funcall callback nil "Offline test"))))
            (call-interactively #'emacsos-desktop-assist)
            (should (derived-mode-p 'emacsos-assist-web-thread-list-mode))
            (should (equal requested '("GET" "threads")))
            (should (eq emacsos-assist-web--catalog-state 'refresh-failed))
            (should (string-match-p "Retry" (buffer-string)))
            (should (eq (key-binding (kbd "g"))
                        #'emacsos-assist-web-refresh-threads))))
      (when-let ((buffer (get-buffer emacsos-assist-web--thread-list-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-empty-list-new-thread-shortcut ()
  (let ((emacsos-assist-web--catalog nil)
        (emacsos-assist-web--catalog-state nil)
        (emacsos-assist-web--catalog-refreshing-p nil)
        (emacsos-assist-web--new-thread-pending-p nil)
        (catalog (make-hash-table :test #'equal))
        started)
    (dolist (field '("threads" "repositories" "harnesses"))
      (puthash field [] catalog))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (_method _path _body callback &rest _args)
                       (funcall callback catalog nil)))
                    ((symbol-function 'emacsos-assist-web--try-write-cache)
                     (lambda (&rest _args) t))
                    ((symbol-function 'emacsos-assist-web-new-thread)
                     (lambda () (interactive) (setq started t))))
            (call-interactively #'emacsos-desktop-assist)
            (should (string-match-p "Use C-c a n" (buffer-string)))
            (should (eq (key-binding (kbd "C-c a n"))
                        #'emacsos-assist-web-new-thread))
            (call-interactively (key-binding (kbd "C-c a n")))
            (should started)))
      (when-let ((buffer (get-buffer emacsos-assist-web--thread-list-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-conversation-and-git-keys ()
  (with-temp-buffer
    (emacsos-assist-web-mode)
    (should (eq (key-binding (kbd "C-<return>")) #'emacsos-conversation-send))
    (should (eq (alist-get 'send emacsos-conversation-actions)
                #'emacsos-assist-web-send))
    (should (eq (key-binding (kbd "C-x C-f")) #'emacsos-assist-web-find-file))
    (setq-local emacsos-assist-web--thread-id (make-string 32 ?a))
    (emacsos-assist-web-git--sync-keys)
    (should (eq (key-binding (kbd "C-x C-f")) #'emacsos-assist-web-find-file))
    (should-not (eq (key-binding (kbd "C-c d")) #'emacsos-assist-web-git-diff))
    (should (eq (key-binding (kbd "C-c a d")) #'emacsos-assist-web-git-diff))
    (should (eq (key-binding (kbd "C-c g")) #'emacsos-assist-web-git-refresh))))

(ert-deftest test-assist-desktop-sms-does-not-block-other-approvals ()
  (let* ((sms `((kind . "send_sms") (state . "pending")
                (id . ,(concat "outbox_" (make-string 64 ?a)))
                (number . "+15555550100") (text . "Synthetic draft")
                (token . ,(make-string 64 ?b)) (decisions . ("approve" "reject"))))
         (egress '((kind . "egress") (token . "01234567890123456789012345678901")
                   (state . "pending") (host . "docs.example.test") (port . 443)
                   (task . "Read synthetic documentation") (main_task . "")
                   (lifetime . "") (decisions . ("hour" "always" "decline"))))
         (response `((thread_id . "thread-1") (proposals . (,sms ,egress)))))
    (let ((emacsos-desktop-assist-mode nil))
      (should (equal (emacsos-assist-web--approval-response response "thread-1")
                     (list egress)))
      (should (equal (emacsos-assist-web--approval-response
                      `((thread_id . "thread-1") (proposals . (,egress ,sms)))
                      "thread-1")
                     (list egress))))
    (should-not (emacsos-assist-web--approval-response
                 `((thread_id . "thread-1") (proposals . (,sms)))
                 "thread-1"))
    (should-error (emacsos-assist-web--approval-response
                   '((thread_id . "thread-1")
                     (proposals . (((kind . "unsupported") (state . "pending")))))
                   "thread-1"))
    (should-not (featurep 'phone-sms))))

(ert-deftest test-assist-desktop-dispatch-message-submits-and-opens ()
  "C-c a m submits the prompt's message to the dispatch agent and opens it."
  (let ((emacsos-assist-web--dispatch-long-p nil)
        (posted)
        (opened))
    (unwind-protect
        (save-window-excursion
          (should (eq (key-binding (kbd "C-c a m"))
                      #'emacsos-assist-web-dispatch-message))
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (method path body callback &rest _args)
                       (setq posted (list method path body))
                       (funcall callback '((thread_id . "dispatch-abc123")) nil)))
                    ((symbol-function 'emacsos-assist-web--show-thread)
                     (lambda (thread) (setq opened (alist-get 'id thread))))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args) "Check the deploy logs")))
            (call-interactively #'emacsos-assist-web-dispatch-message))
          (should (equal (nth 0 posted) "POST"))
          (should (equal (nth 1 posted) "threads"))
          (should (equal (cdr (assq 'assistant (nth 2 posted))) "dispatch-agent"))
          (should (equal (cdr (assq 'harness (nth 2 posted))) "deepagents"))
          (should (equal (cdr (assq 'message (nth 2 posted))) "Check the deploy logs"))
          (should (equal opened "dispatch-abc123")))
      (when-let ((buffer (get-buffer emacsos-assist-web--dispatch-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-dispatch-tab-opens-long-query ()
  "TAB at the dispatch prompt opens the full-screen query buffer; C-c C-c sends it."
  (let ((emacsos-assist-web--dispatch-long-p nil)
        (posted)
        (opened))
    (unwind-protect
        (save-window-excursion
          (should (eq (lookup-key emacsos-assist-web--dispatch-minibuffer-map
                                  (kbd "TAB"))
                      #'emacsos-assist-web--dispatch-long))
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (method path body callback &rest _args)
                       (setq posted (list method path body))
                       (funcall callback '((thread_id . "dispatch-def456")) nil)))
                    ((symbol-function 'emacsos-assist-web--show-thread)
                     (lambda (thread) (setq opened (alist-get 'id thread))))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args)
                       (setq emacsos-assist-web--dispatch-long-p t)
                       ""))
                    )
            (call-interactively #'emacsos-assist-web-dispatch-message)
            ;; TAB must not submit: the query buffer is open, nothing was posted.
            (should-not posted)
            (should (get-buffer emacsos-assist-web--dispatch-buffer-name))
            (with-current-buffer emacsos-assist-web--dispatch-buffer-name
              (should (derived-mode-p 'emacsos-assist-web--dispatch-query-mode))
              (should (eq (key-binding (kbd "C-c C-c"))
                          #'emacsos-assist-web-dispatch-submit))
              (should-error (emacsos-assist-web-dispatch-submit) :type 'user-error)
              (let ((inhibit-read-only t))
                (insert "A much larger dispatch query."))
              (emacsos-assist-web-dispatch-submit)))
          (should (equal (cdr (assq 'message (nth 2 posted)))
                         "A much larger dispatch query."))
          (should (equal opened "dispatch-def456")))
      (when-let ((buffer (get-buffer emacsos-assist-web--dispatch-buffer-name)))
        (kill-buffer buffer)))))

(provide 'test-assist-desktop)
;;; test-assist-desktop.el ends here
