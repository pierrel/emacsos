;;; test-assist-web-observation.el --- Whole-thread view tests -*- lexical-binding: t -*-
(require 'ert)
(require 'assist-web)

(defun test-observation--snapshot (answer &optional run)
  "Return bounded canonical history with ANSWER and optional active RUN."
  `((thread . ((id . "observed-thread") (description . "Observed")
               (status . ,(if run "processing" "ready"))
               (revision . "same-revision")
               (active_run . ,(when run `((id . ,run) (work_id . ,run) (status . "running"))))
               (workspace . ((repo_label . "Synthetic")))))
    (messages . (((id . "a-first") (role . "assistant") (text . ,answer) (state . "final"))))
    (has_older_messages . nil) (next_before . nil)))

(defmacro test-observation--with-thread (&rest body)
  "Run BODY in one visible thread with private temporary draft storage."
  `(let ((emacsos-assist-web-cache-directory (make-temp-file "observation-" t))
         (emacsos-assist-web--thread-safety (make-hash-table :test #'equal))
         (emacsos--assist-active-surface nil))
     (unwind-protect
         (save-window-excursion
           (with-temp-buffer
             (emacsos-assist-web-mode)
             (emacsos-assist-web--stop-thread-observation)
             (setq emacsos-assist-web--thread-id "observed-thread")
             (switch-to-buffer (current-buffer))
             (emacsos-assist-web--render (test-observation--snapshot "First answer"))
             (emacsos-assist-web--replace-input "unsent café 🐟\nsecond line")
             (cl-letf (((symbol-function 'emacsos-assist-web--git-note-safely) #'ignore)
                       ((symbol-function 'emacsos-assist-web--ack-rendered-thread) #'ignore))
               ,@body)))
       (delete-directory emacsos-assist-web-cache-directory t))))

(ert-deftest test-observation-running-status-retires-queued-placeholder ()
  "A status-only running observer must not keep claiming its answer is queued."
  (test-observation--with-thread
   (setq emacsos-assist-web--run-id "existing-run"
         emacsos-assist-web--pending-accepted-p t)
   (emacsos-assist-web--append-pending nil)
   (should (string-match-p (regexp-quote "[queued]") (buffer-string)))
   (emacsos-assist-web--dispatch-event
    (current-buffer) "status" "{\"status\":\"running\"}")
   (should-not (string-match-p (regexp-quote "[queued]") (buffer-string)))
   (should (string-match-p (regexp-quote "[working; live text unavailable]")
                           (buffer-string)))
   (should (equal emacsos-assist-web--run-id "existing-run"))
   (should emacsos-assist-web--pending-accepted-p)
   (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))
   ;; Actual text replaces the placeholder and survives later status events.
   (emacsos-assist-web--dispatch-event
    (current-buffer) "assistant-reset" "{\"attempt\":1}")
   (emacsos-assist-web--dispatch-event
    (current-buffer) "status" "{\"status\":\"running\"}")
   (should-not (string-match-p "live text unavailable" (buffer-string)))
   (emacsos-assist-web--dispatch-event
    (current-buffer) "assistant-delta"
    "{\"attempt\":1,\"index\":1,\"text\":\"Live answer\"}")
   (emacsos-assist-web--dispatch-event
    (current-buffer) "status" "{\"status\":\"running\"}")
   (should (string-match-p "Live answer" (buffer-string)))
   (should-not (string-match-p "live text unavailable" (buffer-string)))
   (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))))

(ert-deftest test-observation-notice-literals-remain-streamed-text ()
  "Status notices never replace received text, even when the text matches one."
  (dolist (text '("[queued]\n" "[working; live text unavailable]\n"))
    (test-observation--with-thread
     (setq emacsos-assist-web--run-id "existing-run"
           emacsos-assist-web--pending-accepted-p t)
     (emacsos-assist-web--append-pending nil)
     (emacsos-assist-web--dispatch-event
      (current-buffer) "assistant-reset" "{\"attempt\":1}")
     (emacsos-assist-web--dispatch-event
      (current-buffer) "assistant-delta"
      (json-serialize `((attempt . 1) (index . 1) (text . ,text))))
     (dolist (event '("status" "assistant-truncated" "error"))
       (emacsos-assist-web--dispatch-event
        (current-buffer) event "{\"status\":\"running\"}")
       (should (equal (buffer-substring-no-properties
                       emacsos-assist-web--assistant-start
                       emacsos-assist-web--assistant-end)
                      text)))
     (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))
     ;; A new pending region must not inherit the preceding Run's text index.
     (emacsos-assist-web--render (test-observation--snapshot "Final answer"))
     (emacsos-assist-web--append-pending nil)
     (emacsos-assist-web--dispatch-event
      (current-buffer) "status" "{\"status\":\"running\"}")
     (should (equal (buffer-substring-no-properties
                     emacsos-assist-web--assistant-start
                     emacsos-assist-web--assistant-end)
                    "[working; live text unavailable]\n")))))

(ert-deftest test-observation-refreshed-placeholder-retires-old-stream-index ()
  "A refreshed incomplete turn creates a fresh placeholder before replay."
  (test-observation--with-thread
   (setq emacsos-assist-web--run-id "existing-run"
         emacsos-assist-web--pending-accepted-p t
         emacsos-assist-web--submitted-text "Accepted prompt")
   (emacsos-assist-web--append-pending nil)
   (emacsos-assist-web--dispatch-event
    (current-buffer) "assistant-reset" "{\"attempt\":1}")
   (emacsos-assist-web--dispatch-event
    (current-buffer) "assistant-delta"
    "{\"attempt\":1,\"index\":1,\"text\":\"Earlier live text\"}")
   (let ((snapshot (test-observation--snapshot "Earlier answer" "existing-run")))
     (setf (alist-get 'messages snapshot)
           (append (alist-get 'messages snapshot)
                   '(((id . "u-active") (role . "user")
                      (text . "Accepted prompt") (state . "incomplete")))))
     (emacsos-assist-web--render snapshot))
   (should emacsos-assist-web--pending-rendered-p)
   (emacsos-assist-web--dispatch-event
    (current-buffer) "status" "{\"status\":\"running\"}")
   (should (equal (buffer-substring-no-properties
                   emacsos-assist-web--assistant-start
                   emacsos-assist-web--assistant-end)
                  "[working; live text unavailable]\n"))
   (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))))

(ert-deftest test-observation-follows-a-separate-run-and-renders-its-final-answer ()
  (test-observation--with-thread
   (let ((snapshot (test-observation--snapshot "First answer" "second-run"))
         (status "running") observed requests)
     (setf (alist-get 'messages snapshot)
           (append (alist-get 'messages snapshot)
                   '(((id . "u-second") (role . "user")
                      (text . "Follow-up request") (state . "incomplete")))))
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (method path _payload callback &rest _)
                  (push (list method path) requests)
                  (should (equal method "GET"))
                  (funcall callback
                           (if (equal path "threads/observed-thread") (copy-tree snapshot)
                             `((id . ,(car (last (split-string path "/"))))
                               (thread_id . "observed-thread") (status . ,status))) nil)))
               ((symbol-function 'emacsos-assist-web--observe-run)
                (lambda (_buffer) (push emacsos-assist-web--run-id observed))))
       (emacsos-assist-web--observe-thread (current-buffer))
       (should (equal observed '("second-run")))
       (should-not emacsos-assist-web--http-draft)
       (should-not emacsos-assist-web--pending-key)
       (should-not emacsos-assist-web--submitted-text)
       ;; Discovery adds no fabricated user message or acceptance announcement.
       (should (= (how-many "you>" (point-min) (point-max)) 1))
       (should (= (how-many "Follow-up request" (point-min) (point-max)) 1))
       (emacsos-assist-web--dispatch-event
        (current-buffer) "assistant-reset" "{\"attempt\":1}")
       (emacsos-assist-web--dispatch-event
        (current-buffer) "assistant-delta" "{\"attempt\":1,\"index\":1,\"text\":\"Live second answer\"}")
       (should (string-match-p "Live second answer" (buffer-string)))
       (setq snapshot (test-observation--snapshot "First answer")
             status "success")
       (setf (alist-get 'messages snapshot)
             (append (alist-get 'messages snapshot)
                     '(((id . "u-second") (role . "user")
                        (text . "Follow-up request") (state . "final"))
                       ((id . "a-second") (role . "assistant")
                        (text . "Canonical second answer") (state . "final")))))
       (emacsos-assist-web--dispatch-event
        (current-buffer) "terminal" "{\"status\":\"success\"}")
       (should (string-match-p "Canonical second answer" (buffer-string)))
       (should-not (string-match-p "Live second answer" (buffer-string)))
       (should-not emacsos-assist-web--in-flight)
       (should-not emacsos-assist-web--run-id)
       (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))
       (should (equal (mapcar (lambda (message) (alist-get 'id message))
                              (alist-get 'messages emacsos-assist-web--snapshot))
                      '("a-first" "u-second" "a-second")))
       (should (< (string-match "First answer" (buffer-string))
                  (string-match "Follow-up request" (buffer-string))
                  (string-match "Canonical second answer" (buffer-string))))
       (should (= (length requests) 5))
       ;; A later server-selected work is discovered without a client FIFO.
       (setf (alist-get 'active_run (alist-get 'thread snapshot))
             '((id . "third-run") (work_id . "third-run") (status . "running"))
             (alist-get 'status (alist-get 'thread snapshot)) "processing")
       (setq status "running")
       (emacsos-assist-web--observe-thread (current-buffer))
       (should (equal observed '("third-run" "second-run")))
       (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))))))

(ert-deftest test-observation-discovery-keeps-history-out-of-the-editable-draft ()
  "Discovering a Run while reading history must append above the real prompt."
  (test-observation--with-thread
   (let ((snapshot (test-observation--snapshot "First answer" "separate-run"))
         (status "running") observed)
     ;; A visible reader can be in old output when the canonical GET returns.
     (goto-char (point-min))
     (search-forward "First")
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method path _payload callback &rest _)
                  (funcall callback
                           (if (equal path "threads/observed-thread") snapshot
                             `((id . "separate-run") (thread_id . "observed-thread")
                               (status . ,status))) nil)))
               ((symbol-function 'emacsos-assist-web--observe-run)
                (lambda (_buffer) (setq observed emacsos-assist-web--run-id))))
       (emacsos-assist-web--observe-thread (current-buffer))
       (should (equal observed "separate-run"))
       (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))
       (should (<= (marker-position emacsos-assist-web--assistant-end)
                  (marker-position emacsos-assist-web--prompt-marker)))
       (emacsos-assist-web--dispatch-event
        (current-buffer) "assistant-reset" "{\"attempt\":1}")
       (emacsos-assist-web--dispatch-event
        (current-buffer) "assistant-delta"
        "{\"attempt\":1,\"index\":1,\"text\":\"Live output\"}")
       (should (string-match-p "First answer" (buffer-string)))
       (should (string-match-p "Live output" (buffer-string)))
       (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))
       (should (emacsos-assist-web--save-draft))
       (should (equal (alist-get 'text (emacsos-assist-web--read-cache
                                       "drafts/observed-thread.json"))
                      "unsent café 🐟\nsecond line"))
       (setq status "success" snapshot (test-observation--snapshot "Canonical answer"))
       (emacsos-assist-web--dispatch-event
        (current-buffer) "terminal" "{\"status\":\"success\"}")
       (should (string-match-p "Canonical answer" (buffer-string)))
       (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))))))

(ert-deftest test-observation-live-stream-keeps-midturn-send-and-server-admission ()
  (test-observation--with-thread
   (setq emacsos-assist-web--run-id "current-run"
         emacsos-assist-web--pending-accepted-p t
         emacsos-assist-web--in-flight t)
   (let (requests)
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (method path _payload callback &rest _)
                  (push (list method path) requests)
                  (should (equal method "POST"))
                  (funcall callback '((thread_id . "observed-thread")
                                      (run_id . "followup-run") (status . "pending")) nil))))
       (emacsos-assist-web--observe-thread (current-buffer))
       (should-not requests)
       (emacsos-assist-web-send)
       (should (= (length requests) 1))
       (should (equal emacsos-assist-web--run-id "current-run"))
       (should emacsos-assist-web--in-flight)
       (should-not emacsos-assist-web--http-draft)))))

(ert-deftest test-observation-disconnect-rechecks-the-same-run-without-resend ()
  (test-observation--with-thread
   (setq emacsos-assist-web--run-id "existing-run"
         emacsos-assist-web--pending-accepted-p t
         emacsos-assist-web--in-flight t)
   (emacsos-assist-web--stream-interrupted (current-buffer) "test disconnect")
   (let (seen)
     (cl-letf (((symbol-function 'emacsos-assist-web--refresh-observed-run)
                (lambda (buffer)
                  (setq seen (list buffer emacsos-assist-web--run-id))))
               ((symbol-function 'emacsos-assist-web-send)
                (lambda () (ert-fail "Observation must not resend"))))
       (emacsos-assist-web--observe-thread (current-buffer))
       (should (equal seen (list (current-buffer) "existing-run")))
       (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))))))

(ert-deftest test-observation-unchanged-snapshot-does-not-rewrite-cache-or-draft ()
  (test-observation--with-thread
   (let ((writes 0) (renders 0))
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method _path _payload callback &rest _)
                  (funcall callback (copy-tree emacsos-assist-web--snapshot) nil)))
               ((symbol-function 'emacsos-assist-web--try-write-cache)
                (lambda (&rest _) (cl-incf writes)))
               ((symbol-function 'emacsos-assist-web--render)
                (lambda (&rest _) (cl-incf renders))))
       (emacsos-assist-web--observe-thread (current-buffer)))
     (should (= writes 0))
     (should (= renders 0))
     (should-not emacsos-assist-web--thread-observation-request))))

(ert-deftest test-observation-identical-read-clears-only-canonical-stale-presentation ()
  (test-observation--with-thread
   (let ((snapshot (copy-tree emacsos-assist-web--snapshot))
         (opened nil))
     (setf (alist-get 'browser_control_url (alist-get 'thread snapshot))
           "https://control.example/thread/observed-thread/browser")
     (emacsos-assist-web--render snapshot t)
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method _path _payload callback &rest _)
                  (funcall callback nil "offline"))))
       (emacsos-assist-web-refresh-thread))
     (should (string-match-p "refresh failed; cached" (buffer-string)))
     (should emacsos-assist-web--snapshot-stale-p)
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method _path _payload callback &rest _)
                  (funcall callback (copy-tree snapshot) nil))))
       (emacsos-assist-web--observe-thread (current-buffer)))
     (should-not emacsos-assist-web--stream-status)
     (should-not emacsos-assist-web--snapshot-stale-p)
     (should (string-match-p "Control the live browser" (buffer-string)))
     (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq opened url))))
       (emacsos-assist-web-browser-control))
     (should (equal opened "https://control.example/thread/observed-thread/browser"))
     (should-not (string-match-p "cached\\|refresh failed" (buffer-string)))
     (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line")))))

(ert-deftest test-observation-fresh-read-preserves-unrelated-presentation-warning ()
  (test-observation--with-thread
   (let ((snapshot (copy-tree emacsos-assist-web--snapshot)))
     (emacsos-assist-web--render snapshot t)
     (should (save-excursion
               (goto-char (point-min))
               (search-forward "[cached]" (line-end-position) t)))
     (emacsos-assist-web--set-status "Some files unavailable; complete cached copies retained")
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method _path _payload callback &rest _)
                  (funcall callback (copy-tree snapshot) nil))))
       (emacsos-assist-web--observe-thread (current-buffer)))
     (should (equal emacsos-assist-web--stream-status
                    "Some files unavailable; complete cached copies retained"))
     (should (string-match-p "Some files unavailable" (buffer-string)))
     (should-not (save-excursion
                   (goto-char (point-min))
                   (search-forward "[cached]" (line-end-position) t)))
     (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line")))))

(ert-deftest test-observation-freshness-keeps-copied-text-and-native-input-undo ()
  (test-observation--with-thread
   (let ((snapshot (copy-tree emacsos-assist-web--snapshot))
         (draft (emacsos-assist-web--input)))
     (setf (alist-get 'description (alist-get 'thread snapshot)) "Literal [cached]")
     (emacsos-assist-web--render snapshot t)
     (buffer-enable-undo)
     (setq buffer-undo-list nil)
     (goto-char (point-max))
     (insert (propertize " [cached]" 'emacsos-assist-web-cached t))
     (undo-boundary)
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method _path _payload callback &rest _)
                  (funcall callback (copy-tree snapshot) nil))))
       (emacsos-assist-web--observe-thread (current-buffer)))
     (should (equal (emacsos-assist-web--input) (concat draft " [cached]")))
     (should (save-excursion
               (goto-char (point-min))
               (search-forward "Literal [cached]" (line-end-position) t)))
     (let ((inhibit-message t)) (undo-only 1))
     (should (equal (emacsos-assist-web--input) draft)))))

(ert-deftest test-observation-real-http-recovery-clears-only-canonical-notice ()
  (test-observation--with-thread
   (let ((emacsos-assist-web--requests nil)
         (emacsos-assist-web-api-url "https://assist.invalid/api/v1/phone")
         (snapshot (copy-tree emacsos-assist-web--snapshot))
         response complete responses)
     (unwind-protect
         (cl-letf (((symbol-function 'emacsos-assist-web--read-token) (lambda () "synthetic-token"))
                   ((symbol-function 'emacsos-assist-web--trustfiles) (lambda () nil))
                   ((symbol-function 'url-retrieve)
                    (lambda (_url callback &rest _)
                      (setq response (generate-new-buffer " *canonical-recovery-response*")
                            complete callback)
                      (push response responses)
                      (make-pipe-process :name "canonical-recovery" :buffer response :noquery t)
                      response)))
           (emacsos-assist-web--observe-thread (current-buffer))
           (with-current-buffer response
             (setq-local url-http-response-status nil)
             (funcall complete '(:error (error synthetic-transport))))
           (should (equal emacsos-assist-web--lifecycle-notice
                          "canonical refresh unavailable; existing chat only; Retry"))
           ;; The real HTTP wrapper, decoder and authorization path recover.
           (emacsos-assist-web--observe-thread (current-buffer))
           (with-current-buffer response
             (set-buffer-multibyte nil)
             (insert (encode-coding-string (json-encode snapshot) 'utf-8-unix))
             (setq-local url-http-response-status 200
                         url-http-content-type "application/json"
                         url-http-end-of-headers (copy-marker (point-min)))
             (funcall complete nil))
           (should-not emacsos-assist-web--lifecycle-notice)
           (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))
           (emacsos-assist-web--lifecycle-warning "local recovery could not be saved; restart to recover")
           (emacsos-assist-web--observe-thread (current-buffer))
           (with-current-buffer response
             (set-buffer-multibyte nil)
             (insert (encode-coding-string (json-encode snapshot) 'utf-8-unix))
             (setq-local url-http-response-status 200
                         url-http-content-type "application/json"
                         url-http-end-of-headers (copy-marker (point-min)))
             (funcall complete nil))
           (should (equal emacsos-assist-web--lifecycle-notice
                          "local recovery could not be saved; restart to recover")))
       (dolist (buffer responses)
         (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest test-observation-compares-visible-text-not-only-revision ()
  (test-observation--with-thread
   (cl-letf (((symbol-function 'emacsos-assist-web--request)
              (lambda (_method _path _payload callback &rest _)
                (funcall callback (test-observation--snapshot "Changed text, same revision") nil))))
     (emacsos-assist-web--observe-thread (current-buffer))
     (should (string-match-p "Changed text, same revision" (buffer-string)))
     (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line")))))

(ert-deftest test-observation-does-not-overlap-and-rejects-a-stale-send-response ()
  (test-observation--with-thread
   (let (callback (requests 0))
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method _path _payload response &rest _)
                  (cl-incf requests) (setq callback response))))
       (emacsos-assist-web--observe-thread (current-buffer))
       (emacsos-assist-web--observe-thread (current-buffer))
       (should (= requests 1))
       (cl-incf emacsos-assist-web--send-generation)
       (funcall callback (test-observation--snapshot "Stale text") nil)
       (should-not (string-match-p "Stale text" (buffer-string)))
       (should-not emacsos-assist-web--thread-observation-request)))))

(ert-deftest test-observation-hidden-denied-and-invalidated-views-stop-automatic-work ()
  (test-observation--with-thread
   (let (callback)
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method _path _payload response &rest _)
                  (setq callback response))))
       (setq emacsos-assist-web--denied t)
       (emacsos-assist-web--observe-thread (current-buffer))
       (should-not callback)
       (setq emacsos-assist-web--denied nil)
       (emacsos-assist-web--observe-thread (current-buffer))
       (should callback)
       (emacsos-assist-web--stop-thread-observation)
       (funcall callback (test-observation--snapshot "Invalidated text") nil)
       (should-not (string-match-p "Invalidated text" (buffer-string))))
     (let ((buffer (current-buffer)))
       (switch-to-buffer (get-buffer-create " *observation-hidden*"))
       (unwind-protect
           (cl-letf (((symbol-function 'emacsos-assist-web--request)
                      (lambda (&rest _) (ert-fail "Hidden view must not poll"))))
             (emacsos-assist-web--observe-thread buffer))
         (kill-buffer (current-buffer)))))))

(ert-deftest test-observation-timer-is-single-and-buffer-owned ()
  (with-temp-buffer
    (emacsos-assist-web-mode)
    (let ((timer emacsos-assist-web--thread-observation-timer))
      (should (timerp timer))
      (emacsos-assist-web--start-thread-observation)
      (should (eq timer emacsos-assist-web--thread-observation-timer))
      (emacsos-assist-web--stop-thread-observation)
      (should-not (memq timer timer-list))
      (should-not emacsos-assist-web--thread-observation-timer))))

(ert-deftest test-observation-reopen-restores-draft-and-discovers-server-work ()
  (test-observation--with-thread
   (setq emacsos-assist-web--http-draft
         '(:key "emacsos-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" :text "unsent café 🐟\nsecond line"
           :target "observed-thread"))
   (emacsos-assist-web--save-draft)
   (with-temp-buffer
     (emacsos-assist-web-mode)
     (emacsos-assist-web--stop-thread-observation)
     (setq emacsos-assist-web--thread-id "observed-thread")
     (switch-to-buffer (current-buffer))
     (emacsos-assist-web--render (test-observation--snapshot "First answer"))
     (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))
     (let ((draft emacsos-assist-web--http-draft) observed)
       (cl-letf (((symbol-function 'emacsos-assist-web--request)
                  (lambda (method path _payload callback &rest _)
                    (should (equal method "GET"))
                    (funcall callback
                             (if (equal path "threads/observed-thread")
                                 (test-observation--snapshot "First answer" "reopened-run")
                               '((id . "reopened-run") (thread_id . "observed-thread")
                                 (status . "running"))) nil)))
                 ((symbol-function 'emacsos-assist-web--observe-run)
                  (lambda (_buffer) (setq observed t))))
         (emacsos-assist-web--observe-thread (current-buffer))
         (should observed)
         (should (eq draft emacsos-assist-web--http-draft))
         (should (equal (plist-get emacsos-assist-web--http-draft :key)
                        "emacsos-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
         (should-not emacsos-assist-web--submitted-text)
         (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line")))))))

(ert-deftest test-observation-approval-stop-does-not-open-a-terminal-stream ()
  (test-observation--with-thread
   (let ((snapshot (test-observation--snapshot "Review required")) (observed 0))
     (setf (alist-get 'status (alist-get 'thread snapshot)) "awaiting_approval"
           (alist-get 'approval_count (alist-get 'thread snapshot)) 1)
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method _path _payload callback &rest _)
                  (funcall callback (copy-tree snapshot) nil)))
               ((symbol-function 'emacsos-assist-web--observe-run)
                (lambda (&rest _) (cl-incf observed))))
       (emacsos-assist-web--observe-thread (current-buffer))
       (emacsos-assist-web--observe-thread (current-buffer))
       (should (string-match-p "Review pending action" (buffer-string)))
       (should (= observed 0))
       (should-not emacsos-assist-web--run-id)))))

(ert-deftest test-observation-live-approval-stop-keeps-identical-history-idle ()
  (test-observation--with-thread
   (let ((snapshot (test-observation--snapshot "Review required"))
         (render (symbol-function 'emacsos-assist-web--render))
         (cache (symbol-function 'emacsos-assist-web--try-write-cache))
         (renders 0) (writes 0) (observed 0) (status "awaiting_approval")
         (draft '(:key "emacsos-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                  :text "unsent café 🐟\nsecond line" :target "observed-thread")))
     (setf (alist-get 'status (alist-get 'thread snapshot)) "awaiting_approval"
           (alist-get 'approval_count (alist-get 'thread snapshot)) 1)
     (setq emacsos-assist-web--run-id "approval-run"
           emacsos-assist-web--pending-accepted-p t
           emacsos-assist-web--in-flight t
           emacsos-assist-web--http-draft draft)
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method path _payload callback &rest _)
                  (funcall callback
                           (if (equal path "threads/observed-thread")
                               (copy-tree snapshot)
                             `((id . "approval-run") (thread_id . "observed-thread")
                               (status . ,status))) nil)))
               ((symbol-function 'emacsos-assist-web--observe-run)
                (lambda (&rest _) (cl-incf observed)))
               ((symbol-function 'emacsos-assist-web--render)
                (lambda (&rest args) (cl-incf renders) (apply render args)))
               ((symbol-function 'emacsos-assist-web--try-write-cache)
                (lambda (&rest args) (cl-incf writes) (apply cache args))))
       ;; Follow the real terminal SSE -> exact Run -> canonical approval path.
       (emacsos-assist-web--dispatch-event
        (current-buffer) "terminal" "{\"status\":\"awaiting_approval\"}")
       (should (string-match-p "Review pending action" (buffer-string)))
       (setq renders 0 writes 0)
       (emacsos-assist-web--observe-thread (current-buffer))
       (emacsos-assist-web--observe-thread (current-buffer))
       (should (= renders 0))
       (should (= writes 0))
       (should-not emacsos-assist-web--run-id)
       (should (equal emacsos-assist-web--http-draft draft))
       ;; An approval resume is rediscovered through canonical server truth.
       (setq status "running")
       (setf (alist-get 'status (alist-get 'thread snapshot)) "processing"
             (alist-get 'active_run (alist-get 'thread snapshot))
             '((id . "approval-run") (work_id . "approval-run") (status . "running")))
       (emacsos-assist-web--observe-thread (current-buffer)))
     (should (= observed 1))
     (should (equal emacsos-assist-web--run-id "approval-run"))
     (should (equal emacsos-assist-web--http-draft draft))
     (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line")))))

(ert-deftest test-observation-identical-settled-read-retries-the-failed-receipt ()
  (let ((acknowledge (symbol-function 'emacsos-assist-web--ack-rendered-thread)))
    (test-observation--with-thread
     (let ((snapshot (copy-tree emacsos-assist-web--snapshot)) receipts)
       (cl-letf (((symbol-function 'emacsos-assist-web--ack-rendered-thread) acknowledge)
                 ((symbol-function 'emacsos-assist-web--request)
                  (lambda (method path payload callback &rest _)
                    (if (equal method "POST")
                        (progn (push (list path payload) receipts)
                               (funcall callback nil "offline"))
                      (funcall callback (copy-tree snapshot) nil)))))
         (emacsos-assist-web--ack-rendered-thread snapshot)
         (should (= (length receipts) 1))
         (emacsos-assist-web--observe-thread (current-buffer)))
       (should (= (length receipts) 2))
       (should (equal (car receipts)
                      '("threads/observed-thread/open" ((revision . "same-revision")))))
       (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))))))

(ert-deftest test-observation-failed-display-retries-before-acknowledging ()
  (let ((acknowledge (symbol-function 'emacsos-assist-web--ack-rendered-thread))
        (flush (symbol-function 'emacsos-conversation--flush-images)))
    (test-observation--with-thread
     (let ((snapshot (test-observation--snapshot "New unseen answer"))
           (fail t) (receipts 0))
       (cl-letf (((symbol-function 'emacsos-assist-web--ack-rendered-thread) acknowledge)
                 ((symbol-function 'emacsos-conversation--flush-images)
                  (lambda () (if fail (error "synthetic display failure") (funcall flush))))
                 ((symbol-function 'emacsos-assist-web--request)
                  (lambda (method _path _payload callback &rest _)
                    (if (equal method "POST") (cl-incf receipts)
                      (funcall callback (copy-tree snapshot) nil)))))
         (emacsos-assist-web--observe-thread (current-buffer))
         (should emacsos-assist-web--display-recovery)
         (should-not (string-match-p "New unseen answer" (buffer-string)))
         (should (= receipts 0))
         (setq fail nil)
         (emacsos-assist-web--observe-thread (current-buffer)))
       (should-not emacsos-assist-web--display-recovery)
       (should (string-match-p "New unseen answer" (buffer-string)))
       (should (= receipts 1))
       (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))))))

(ert-deftest test-observation-auth-denial-invalidates-an-earlier-thread-read ()
  (test-observation--with-thread
   (let (callback)
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method _path _payload response &rest _)
                  (setq callback response))))
       (emacsos-assist-web--observe-thread (current-buffer))
       (emacsos-assist-web--canonical-denied-local 401)
       (funcall callback (test-observation--snapshot "Untrusted late text" "later-run") nil)
       (should-not (string-match-p "Untrusted late text" (buffer-string)))
       (should emacsos-assist-web--denied)
       (should-not emacsos-assist-web--run-id)
       (setq callback nil)
       (emacsos-assist-web--observe-thread (current-buffer))
       (should-not callback)))))


(ert-deftest test-observation-reconnect-recovers-after-a-transient-exact-run-read-failure ()
  (test-observation--with-thread
   (setq emacsos-assist-web--run-id "disconnected-run"
         emacsos-assist-web--pending-accepted-p t)
   (let ((offline t) observed requests)
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (method path _payload callback &rest _)
                  (push (list method path) requests)
                  (should (equal method "GET"))
                  (cond
                   ((equal path "threads/observed-thread")
                    (funcall callback (test-observation--snapshot "First answer" "disconnected-run") nil))
                   (offline (funcall callback nil "synthetic transport failure"))
                   (t (funcall callback '((id . "disconnected-run")
                                          (thread_id . "observed-thread")
                                          (status . "running")) nil)))))
               ((symbol-function 'emacsos-assist-web--observe-run)
                (lambda (_buffer) (setq observed t))))
       (emacsos-assist-web--observe-thread (current-buffer))
       (should-not observed)
       (should emacsos-assist-web--run-outcome-uncertain)
       (setq offline nil)
       (emacsos-assist-web--observe-thread (current-buffer))
       (should observed)
       (should-not emacsos-assist-web--run-outcome-uncertain)
       (should (= (length requests) 3))
       (should (equal (emacsos-assist-web--input) "unsent café 🐟\nsecond line"))))))


(ert-deftest test-observation-another-threads-stream-does-not-block-the-visible-view ()
  (test-observation--with-thread
   (let ((other (generate-new-buffer " *other-thread-stream*")) requests)
     (unwind-protect
         (let ((emacsos-assist-web--requests (list other)))
           (cl-letf (((symbol-function 'emacsos-assist-web--request)
                      (lambda (_method _path _payload callback &rest _)
                        (cl-incf requests)
                        (funcall callback (copy-tree emacsos-assist-web--snapshot) nil))))
             (setq requests 0)
             (emacsos-assist-web--observe-thread (current-buffer))
             (should (= requests 1))))
       (kill-buffer other)))))

(ert-deftest test-observation-unchanged-loaded-history-does-not-redraw ()
  (test-observation--with-thread
   (let ((fresh (copy-tree emacsos-assist-web--snapshot))
         (expanded (copy-tree emacsos-assist-web--snapshot))
         (renders 0) (writes 0))
     (push '((id . "older") (role . "user") (text . "Earlier request") (state . "final"))
           (alist-get 'messages expanded))
     (emacsos-assist-web--render expanded)
     (cl-letf (((symbol-function 'emacsos-assist-web--request)
                (lambda (_method _path _payload callback &rest _)
                  (funcall callback (copy-tree fresh) nil)))
               ((symbol-function 'emacsos-assist-web--render)
                (lambda (&rest _) (cl-incf renders)))
               ((symbol-function 'emacsos-assist-web--try-write-cache)
                (lambda (&rest _) (cl-incf writes))))
       (emacsos-assist-web--observe-thread (current-buffer)))
     (should (= renders 0))
     (should (= writes 0)))))

(ert-deftest test-observation-one-slow-exact-run-read-retains-its-buffer-owner ()
  (test-observation--with-thread
   (setq emacsos-assist-web--run-id "slow-run"
         emacsos-assist-web--pending-accepted-p t)
   (let ((emacsos-assist-web--requests nil)
         (emacsos-assist-web-api-url "https://assist.invalid/api/v1/phone")
         response callback (retrieved 0))
     (unwind-protect
         (cl-letf (((symbol-function 'emacsos-assist-web--read-token) (lambda () "synthetic-token"))
                   ((symbol-function 'emacsos-assist-web--trustfiles) (lambda () nil))
                   ((symbol-function 'url-retrieve)
                    (lambda (_url complete &rest _)
                      (cl-incf retrieved)
                      (setq response (generate-new-buffer " *slow-observation-response*")
                            callback complete)
                      (make-pipe-process :name "slow-observation" :buffer response :noquery t)
                      response)))
           (emacsos-assist-web--observe-thread (current-buffer))
           (should (= retrieved 1))
           (should (eq (buffer-local-value 'emacsos-assist-web--request-origin response)
                       (current-buffer)))
           (emacsos-assist-web--observe-thread (current-buffer))
           (should (= retrieved 1))
           (with-current-buffer response
             (setq-local url-http-response-status nil)
             (funcall callback '(:error (error synthetic-transport)))))
       (when (buffer-live-p response) (kill-buffer response))))))
