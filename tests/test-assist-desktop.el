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
  "C-c a m submits the prompt's message to the one dispatch endpoint.

The server owns thread resolution, so the client posts only the message and
an idempotency key; the 2xx receipt's thread and run id open the thread."
  (let ((emacsos-assist-web--dispatch-request nil)
        (emacsos-assist-web-cache-directory (make-temp-file "dispatch-cache-" t))
        (posted)
        (opened-thread))
    (unwind-protect
        (save-window-excursion
          (should (eq (key-binding (kbd "C-c a m"))
                      #'emacsos-assist-web-dispatch-message))
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (method path body callback &optional headers raw-response)
                       (setq posted (list method path body headers))
                       (funcall callback '((thread_id . "dispatch-abc123")
                                           (run_id . "run-abc")) nil)))
                    ((symbol-function 'emacsos-assist-web--show-thread)
                     (lambda (thread) (setq opened-thread thread)))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args) "Check the deploy logs")))
            (call-interactively #'emacsos-assist-web-dispatch-message))
          (should (equal (nth 0 posted) "POST"))
          (should (equal (nth 1 posted) "dispatch/message"))
          ;; The server owns thread resolution: the body is just the message.
          (should (equal (cdr (assq 'message (nth 2 posted))) "Check the deploy logs"))
          (should-not (assq 'assistant (nth 2 posted)))
          (should-not (assq 'harness (nth 2 posted)))
          ;; The outgoing request carries a valid Idempotency-Key.
          (should (string-match-p emacsos-assist-web--idempotency-regexp
                                  (cdr (assoc "Idempotency-Key" (nth 3 posted)))))
          ;; The opened thread is a flat catalog entry with a top-level label.
          (should (equal (alist-get 'repo_label opened-thread) "dispatch"))
          (should (equal (alist-get 'id opened-thread) "dispatch-abc123")))
      (delete-directory emacsos-assist-web-cache-directory t)
      (when-let ((buffer (get-buffer emacsos-assist-web--dispatch-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-dispatch-tab-opens-long-query ()
  "TAB at the dispatch prompt opens the editable query buffer; C-c C-c sends it."
  (let ((emacsos-assist-web--dispatch-request nil)
        (emacsos-assist-web-cache-directory (make-temp-file "dispatch-cache-" t))
        (posted)
        (opened))
    (unwind-protect
        (save-window-excursion
          (should (eq (lookup-key emacsos-assist-web--dispatch-minibuffer-map
                                  (kbd "TAB"))
                      #'emacsos-assist-web--dispatch-long))
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (method path body callback &optional _headers raw-response)
                       (setq posted (list method path body))
                       (funcall callback '((thread_id . "dispatch-def456")
                                           (run_id . "run-def")) nil)))
                    ((symbol-function 'emacsos-assist-web--show-thread)
                     (lambda (thread) (setq opened (alist-get 'id thread))))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args)
                       (setq emacsos-assist-web--dispatch-long-p t)
                       "")))
            (call-interactively #'emacsos-assist-web-dispatch-message)
            ;; TAB must not submit: the query buffer is open, nothing was posted.
            (should-not posted)
            (should (get-buffer emacsos-assist-web--dispatch-buffer-name))
            (with-current-buffer emacsos-assist-web--dispatch-buffer-name
              (should (derived-mode-p 'emacsos-assist-web--dispatch-query-mode))
              ;; The query buffer is an editable text buffer, not read-only.
              (should (derived-mode-p 'text-mode))
              (should-not buffer-read-only)
              (should (eq (key-binding (kbd "C-c C-c"))
                          #'emacsos-assist-web-dispatch-submit))
              (should-error (emacsos-assist-web-dispatch-submit) :type 'user-error)
              (insert "A much larger dispatch query.")
              (emacsos-assist-web-dispatch-submit)))
          (should (equal (cdr (assq 'message (nth 2 posted)))
                         "A much larger dispatch query."))
          (should (equal opened "dispatch-def456")))
      (delete-directory emacsos-assist-web-cache-directory t)
      (when-let ((buffer (get-buffer emacsos-assist-web--dispatch-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-dispatch-second-message-uses-same-endpoint ()
  "Two dispatch messages both go to the one dispatch endpoint.

The server resolves or appends, so the client never branches on a stored
thread id and never carries the dispatch assistant itself."
  (let ((emacsos-assist-web--dispatch-request nil)
        (emacsos-assist-web-cache-directory (make-temp-file "dispatch-cache-" t))
        (posts)
        (messages '("first dispatch" "second dispatch"))
        (opened))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (method path body callback &optional _headers raw-response)
                       (push (list method path body) posts)
                       (funcall callback '((thread_id . "dispatch-one1")
                                           (run_id . "run-one")) nil)))
                    ((symbol-function 'emacsos-assist-web--show-thread)
                     (lambda (thread) (setq opened (alist-get 'id thread))))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args) (pop messages))))
            (call-interactively #'emacsos-assist-web-dispatch-message)
            (call-interactively #'emacsos-assist-web-dispatch-message))
          (setq posts (nreverse posts))
          (should (equal (mapcar (lambda (post) (nth 1 post)) posts)
                         '("dispatch/message" "dispatch/message")))
          (should (equal (cdr (assq 'message (nth 2 (nth 0 posts)))) "first dispatch"))
          (should (equal (cdr (assq 'message (nth 2 (nth 1 posts)))) "second dispatch"))
          ;; The client never sets the assistant or a thread path: the server
          ;; owns thread resolution.
          (should-not (assq 'assistant (nth 2 (nth 0 posts))))
          (should-not (assq 'assistant (nth 2 (nth 1 posts))))
          (should (equal opened "dispatch-one1")))
      (delete-directory emacsos-assist-web-cache-directory t)
      (when-let ((buffer (get-buffer emacsos-assist-web--dispatch-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-dispatch-lost-response-reuses-key ()
  "A retry whose acceptance is unresolved reuses its idempotency key.

The first response is lost, so the server may or may not have accepted it;
the unchanged retry reuses the key so the server replays it instead of
dispatching twice."
  (let ((emacsos-assist-web--dispatch-request nil)
        (emacsos-assist-web-cache-directory (make-temp-file "dispatch-cache-" t))
        (keys)
        (lost t))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (_method _path _body callback &optional headers raw-response)
                       (push (cdr (assoc "Idempotency-Key" headers)) keys)
                       (if lost
                           (funcall callback nil "connection reset")
                         (funcall callback '((thread_id . "dispatch-r1")
                                             (run_id . "run-r1")) nil))))
                    ((symbol-function 'emacsos-assist-web--show-thread)
                     (lambda (_thread) nil))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args) "same text")))
            (call-interactively #'emacsos-assist-web-dispatch-message)
            (setq lost nil)
            (call-interactively #'emacsos-assist-web-dispatch-message))
          (setq keys (nreverse keys))
          (should (equal (length keys) 2))
          (should (equal (nth 0 keys) (nth 1 keys))))
      (delete-directory emacsos-assist-web-cache-directory t)
      (when-let ((buffer (get-buffer emacsos-assist-web--dispatch-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-dispatch-acknowledged-repeat-mints-key ()
  "A repeat after confirmed success is a fresh dispatch, not a replay.

The first send is accepted and retires its key; the identical second
message mints a new one, so the server dispatches it rather than replaying
the already-accepted run."
  (let ((emacsos-assist-web--dispatch-request nil)
        (emacsos-assist-web-cache-directory (make-temp-file "dispatch-cache-" t))
        (keys)
        (messages '("same text" "same text")))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (_method _path _body callback &optional headers raw-response)
                       (push (cdr (assoc "Idempotency-Key" headers)) keys)
                       (funcall callback '((thread_id . "dispatch-r1")
                                           (run_id . "run-r1")) nil)))
                    ((symbol-function 'emacsos-assist-web--show-thread)
                     (lambda (_thread) nil))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args) (pop messages))))
            (call-interactively #'emacsos-assist-web-dispatch-message)
            (call-interactively #'emacsos-assist-web-dispatch-message))
          (setq keys (nreverse keys))
          (should (equal (length keys) 2))
          (should-not (equal (nth 0 keys) (nth 1 keys))))
      (delete-directory emacsos-assist-web-cache-directory t)
      (when-let ((buffer (get-buffer emacsos-assist-web--dispatch-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-dispatch-opens-new-thread-snapshot ()
  "A dispatch POST opens the new thread and requests its snapshot.

Only the transport is stubbed: the real thread-opening path must accept the
flat dispatch catalog entry and GET the new thread's snapshot instead of
failing on a nil repo_label."
  (let ((emacsos-assist-web--dispatch-request nil)
        (emacsos-assist-web-cache-directory (make-temp-file "dispatch-cache-" t))
        (requested)
        (posted))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (method path body callback &optional _headers raw-response)
                       (if (equal path "dispatch/message")
                           (setq posted (list method path body)))
                       (cond
                        ((equal path "dispatch/message")
                         (funcall callback '((thread_id . "dispatch-new1")
                                             (run_id . "run-new")) nil))
                        ((equal method "POST")
                         (funcall callback nil nil))
                        (t
                         (push (list method path) requested)
                         (funcall callback
                                  '((thread . ((id . "dispatch-new1")
                                               (description . "Dispatch")
                                               (status . "ready")
                                               (workspace . ((repo_label . "dispatch")))))
                                    (messages . nil))
                                  nil)))))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args) "Open the new thread")))
            (call-interactively #'emacsos-assist-web-dispatch-message))
          (should (equal (nth 1 posted) "dispatch/message"))
          (should (emacsos-assist-web--thread-buffer "dispatch-new1"))
          (should (member '("GET" "threads/dispatch-new1") (nreverse requested))))
      (delete-directory emacsos-assist-web-cache-directory t)
      (when-let ((buffer (emacsos-assist-web--thread-buffer "dispatch-new1")))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-dispatch-rejected-retains-text ()
  "A rejected receipt neither opens a thread nor claims success.

The server answers 429 (an http_status receipt with no thread or run id);
the client keeps the text for an explicit retry and does not open a thread."
  (let ((emacsos-assist-web--dispatch-request nil)
        (emacsos-assist-web-cache-directory (make-temp-file "dispatch-cache-" t))
        (opened))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (_method _path _body callback &optional _headers raw-response)
                       (funcall callback '((http_status . 429)) nil)))
                    ((symbol-function 'emacsos-assist-web--show-thread)
                     (lambda (thread) (setq opened thread)))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args) "busy query")))
            (call-interactively #'emacsos-assist-web-dispatch-message)
            (with-current-buffer emacsos-assist-web--dispatch-buffer-name
              (should (equal (string-trim
                              (buffer-substring-no-properties (point-min) (point-max)))
                             "busy query"))))
          (should-not opened)
          (should (null (plist-get emacsos-assist-web--dispatch-request :posting))))
      (delete-directory emacsos-assist-web-cache-directory t)
      (when-let ((buffer (get-buffer emacsos-assist-web--dispatch-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-dispatch-mismatched-receipt-retains-text ()
  "A 2xx receipt with no valid run id is not accepted.

The thread id is valid but the run id is missing, so acceptance is
unconfirmed: no success, no open, and the text is retained."
  (let ((emacsos-assist-web--dispatch-request nil)
        (emacsos-assist-web-cache-directory (make-temp-file "dispatch-cache-" t))
        (opened))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (_method _path _body callback &optional _headers raw-response)
                       (funcall callback '((thread_id . "dispatch-bad")) nil)))
                    ((symbol-function 'emacsos-assist-web--show-thread)
                     (lambda (thread) (setq opened thread)))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args) "Open the new thread")))
            (call-interactively #'emacsos-assist-web-dispatch-message)
            (with-current-buffer emacsos-assist-web--dispatch-buffer-name
              (should (equal (string-trim
                              (buffer-substring-no-properties (point-min) (point-max)))
                             "Open the new thread"))))
          (should-not opened)
          (should (null (plist-get emacsos-assist-web--dispatch-request :posting))))
      (delete-directory emacsos-assist-web-cache-directory t)
      (when-let ((buffer (get-buffer emacsos-assist-web--dispatch-buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest test-assist-desktop-dispatch-draft-preserved-on-reopen ()
  "Reopening the editor never erases an unsent draft.

A draft left in the dispatch buffer survives a second TAB; the editor opens
in a fresh uniquely-named buffer and nothing is posted."
  (let ((emacsos-assist-web--dispatch-long-p nil)
        (posted))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (method path body callback &optional _headers raw-response)
                       (push (list method path) posted)
                       (funcall callback '((thread_id . "dispatch-x")
                                           (run_id . "run-x")) nil)))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args)
                       (setq emacsos-assist-web--dispatch-long-p t)
                       "")))
            ;; First TAB: open the editor and type a draft.
            (call-interactively #'emacsos-assist-web-dispatch-message)
            (with-current-buffer emacsos-assist-web--dispatch-buffer-name
              (insert "an unsent draft"))
            ;; Reopen the editor: the draft must survive.
            (call-interactively #'emacsos-assist-web-dispatch-message)
            (with-current-buffer emacsos-assist-web--dispatch-buffer-name
              (should (equal (string-trim
                              (buffer-substring-no-properties (point-min) (point-max)))
                             "an unsent draft")))
            ;; The reopened editor is a different, blank buffer.
            (should (not (eq (current-buffer)
                             (get-buffer emacsos-assist-web--dispatch-buffer-name))))
            (should-not posted)))
      (dolist (buffer (list (get-buffer emacsos-assist-web--dispatch-buffer-name)
                            (get-buffer (concat emacsos-assist-web--dispatch-buffer-name "<2>"))))
        (when buffer (kill-buffer buffer))))))

(ert-deftest test-assist-desktop-dispatch-in-flight-retains-text ()
  "A second submit while one is in flight is refused, not doubled.

Holding the first callback open and submitting again reports the in-flight
submission and posts nothing a second time."
  (let ((emacsos-assist-web--dispatch-request nil)
        (emacsos-assist-web-cache-directory (make-temp-file "dispatch-cache-" t))
        (posted)
        (held-callback)
        (messages '("first query" "second query")))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (method path body callback &optional _headers raw-response)
                       (push (list method path) posted)
                       ;; Hold the first callback; the second submit is refused.
                       (if (not held-callback)
                           (setq held-callback callback)
                         (funcall callback '((thread_id . "dispatch-x")
                                             (run_id . "run-x")) nil))))
                    ((symbol-function 'emacsos-assist-web--show-thread)
                     (lambda (_thread) nil))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &rest _args) (pop messages))))
            (call-interactively #'emacsos-assist-web-dispatch-message)
            ;; The first is still in flight; a second submit is refused.
            (call-interactively #'emacsos-assist-web-dispatch-message)
            (should (equal (length posted) 1))
            ;; Release the first; acceptance does not double it.
            (funcall held-callback '((thread_id . "dispatch-x") (run_id . "run-x")) nil)
            (should (equal (length posted) 1))))
      (delete-directory emacsos-assist-web-cache-directory t)
      (when-let ((buffer (get-buffer emacsos-assist-web--dispatch-buffer-name)))
        (kill-buffer buffer)))))

(provide 'test-assist-desktop)
;;; test-assist-desktop.el ends here
