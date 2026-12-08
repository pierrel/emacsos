;;; test-assist-web-git.el --- Ordinary thread checkout behavior -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'assist-web-git)
(require 'assist-web)

(defconst test-assist-web-git--metadata
  '(:tid "thread-1" :repo-key "aaaaaaaaaaaaaaaaaaaa"
    :branch "assist/thread" :status "ready"))

(ert-deftest test-assist-web-git-refresh-resolves-timed-out-merge ()
  "Either refresh proves the confirmed commit without submitting another POST."
  (dolist (refresh '(git thread))
    (let ((emacsos-assist-web-cache-directory (make-temp-file "merge-refresh-cache-" t))
          (emacsos-assist-web--thread-safety (make-hash-table :test #'equal))
          (source (generate-new-buffer " *merge-timeout-source*"))
          (view (get-buffer-create "*Assist Git thread-1*"))
          (oid (make-string 40 ?a)) (posts 0) post-callback read-callback)
      (unwind-protect
          (progn
            (with-current-buffer source
              (emacsos-assist-web-mode)
              (emacsos-assist-web--stop-thread-observation)
              (setq-local emacsos-assist-web--thread-id "thread-1"
                          emacsos-assist-web-git--metadata test-assist-web-git--metadata))
            (with-current-buffer view
              (special-mode)
              (setq-local emacsos-assist-web-git--status-source source
                          emacsos-assist-web-git--status-identity
                          '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                          emacsos-assist-web-git--status-fresh t
                          emacsos-assist-web-git--status-observation-source source
                          emacsos-assist-web-git--status-auth-epoch 0
                          emacsos-assist-web-git--status-server
                          `((thread_id . "thread-1") (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                            (branch . "assist/thread") (state . "available")
                            (published_revision . ,oid)))
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                        ((symbol-function 'emacsos-assist-web--request)
                         (lambda (_method _path _body callback &rest _)
                           (cl-incf posts) (setq post-callback callback))))
                (emacsos-assist-web-git--status-confirm))
              (funcall post-callback nil '(:kind timeout))
              (should (string-match-p "unknown" (buffer-string))))
            (when (eq refresh 'thread)
              (kill-buffer view)
              (setq view (get-buffer-create "*Assist Git thread-1*")))
            (cl-letf (((symbol-function 'emacsos-assist-web--request)
                       (lambda (method path _body callback &optional headers &rest _)
                         (should (equal method "GET"))
                         (if (equal path "threads/thread-1")
                             (funcall callback
                                      `((thread . ((id . "thread-1") (description . "Synthetic")
                                                   (status . "ready")
                                                   (workspace . ((repo_key . "aaaaaaaaaaaaaaaaaaaa")
                                                                 (repo_label . "Synthetic")
                                                                 (branch . "assist/thread")
                                                                 (revision . ,oid)))))
                                        (messages . nil)) nil)
                           (should (equal path "threads/thread-1/git"))
                           (should (equal (cdr (assoc "X-Assist-Expected-Commit" headers)) oid))
                           (setq read-callback callback))))
                      ((symbol-function 'emacsos-assist-web-git--status-inspect-local) #'ignore)
                      ((symbol-function 'emacsos-assist-web-git--enqueue) #'ignore)
                      ((symbol-function 'emacsos-assist-web-git--note) (lambda (&rest _) nil)))
              (with-current-buffer source
                (if (eq refresh 'git)
                    (emacsos-assist-web-git-refresh)
                  (emacsos-assist-web-refresh-thread)))
              (when (eq refresh 'thread)
                (should-not read-callback)
                (let ((deadline (+ (float-time) 1)))
                  (while (and (not read-callback) (< (float-time) deadline))
                    (accept-process-output nil 0.01))))
              (should read-callback)
              ;; An unavailable observation cannot erase the uncertain receipt.
              (funcall read-callback nil '(:kind timeout))
              (with-current-buffer view
                (should (string-match-p "outcome unknown" (buffer-string))))
              (with-current-buffer source
                (emacsos-assist-web-git--refresh-merge-result))
              (funcall read-callback
                       `((thread_id . "thread-1") (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                         (branch . "assist/thread") (state . "available")
                         (published_revision . ,(make-string 40 ?b))
                         (observed_at . "2026-12-07T20:00:00Z")
                         (merge_check . ((commit . ,oid) (main_revision . ,(make-string 40 ?c))
                                         (incorporated . t)))) nil))
            (with-current-buffer view
              (should (string-match-p "Merged in source main (verified)" (buffer-string)))
              (should-not (string-match-p "outcome unknown" (buffer-string)))
              ;; A late transport receipt cannot undo newer incorporation proof.
              (funcall post-callback nil '(:kind timeout))
              (should (string-match-p "Merged in source main (verified)" (buffer-string))))
            (with-current-buffer source
              (should (string-match-p "Merged in main" (emacsos-assist-web--thread-header))))
            (should (= posts 1)))
        (with-current-buffer view (setq emacsos-assist-web-git--status-pending nil))
        (kill-buffer view) (kill-buffer source)
        (delete-directory emacsos-assist-web-cache-directory t)))))

(ert-deftest test-assist-web-git-late-snapshot-preserves-checkout-warning ()
  "A late canonical response cannot steal post-merge checkout completion."
  (let ((source (generate-new-buffer " *merge-checkout-source*"))
        (view (get-buffer-create "*Assist Git thread-1*"))
        (emacsos-assist-web--thread-safety (make-hash-table :test #'equal))
        (oid (make-string 40 ?a)) callbacks deferred)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web-git--merge-intent
                        (list :identity '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                              :branch "assist/thread" :commit oid :auth 0
                              :verified t :message "Merged and pushed")))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")))
          (cl-letf (((symbol-function 'emacsos-assist-web--request)
                     (lambda (method path _body callback &rest _)
                       (should (equal method "GET"))
                       (should (equal path "threads/thread-1/git"))
                       (setq callbacks (append callbacks (list callback)))))
                    ((symbol-function 'emacsos-assist-web-git--status-inspect-local)
                     (lambda (_view _generation _metadata completed)
                       (funcall completed t)))
                    ((symbol-function 'emacsos-assist-web--canonical-authorized) #'ignore)
                    ((symbol-function 'emacsos-assist-web-git--note) (lambda (_) nil))
                    ((symbol-function 'run-at-time)
                     (lambda (_delay _repeat fn &rest _) (push fn deferred))))
            ;; The checkout fetch has already reported preserved local edits.
            (with-current-buffer view
              (emacsos-assist-web-git--finish-merge-refresh nil))
            ;; Its earlier canonical GET arrives while Git facts are pending.
            (with-current-buffer source
              (emacsos-assist-web-git--note-snapshot
               '((thread . ((id . "thread-1") (status . "ready")
                            (workspace . ((repo_key . "aaaaaaaaaaaaaaaaaaaa")
                                          (branch . "assist/thread"))))))))
            (dolist (fn deferred) (funcall fn))
            (dolist (callback callbacks)
              (funcall callback
                       `((thread_id . "thread-1") (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                         (branch . "assist/thread") (published_revision . ,oid)
                         (state . "available") (observed_at . "2026-12-08T08:00:00Z")
                         (merge_check . ((commit . ,oid)
                                         (main_revision . ,(make-string 40 ?c))
                                         (incorporated . t)))) nil))
            (with-current-buffer view
              (should (string-match-p "checkout update incomplete" (buffer-string))))
            (should (= (length callbacks) 1))))
      (kill-buffer view) (kill-buffer source))))

(ert-deftest test-assist-web-git-deferred-proof-rechecks-verified-intent ()
  "A queued proof becomes redundant when its intent is verified before dispatch."
  (with-temp-buffer
    (let ((view (get-buffer-create "*Assist Git thread-1*")) deferred)
      (unwind-protect
          (progn
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web-git--merge-intent
                        (list :identity '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                              :auth 0 :verified nil))
            (cl-letf (((symbol-function 'run-at-time)
                       (lambda (_delay _repeat fn &rest _) (setq deferred fn)))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (&rest _)
                         (ert-fail "Verified intent must not issue another proof read"))))
              (emacsos-assist-web-git--defer-merge-result)
              (should deferred)
              (setf (plist-get emacsos-assist-web-git--merge-intent :verified) t)
              (funcall deferred)))
        (kill-buffer view)))))

(ert-deftest test-assist-web-git-explicit-facts-preserves-checkout-warning ()
  "A facts-only observation cannot repair an incomplete checkout."
  (let ((source (generate-new-buffer " *r2-source*"))
        (view (generate-new-buffer " *r2-status*"))
        (emacsos-assist-web--thread-safety (make-hash-table :test #'equal))
        (oid (make-string 40 ?a)) (reads 0))
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata
                        '(:tid "thread-1" :repo-key "aaaaaaaaaaaaaaaaaaaa"
                          :branch "assist/thread" :status "ready")
                        emacsos-assist-web-git--merge-intent
                        (list :identity '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                              :branch "assist/thread" :commit oid :auth 0
                              :verified t :message "Merged and pushed")))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa"))
            (cl-letf (((symbol-function 'emacsos-assist-web-git--status-inspect-local)
                       (lambda (_view _generation _metadata completed)
                         (funcall completed t)))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (method path _body completed &rest _)
                         (should (equal method "GET"))
                         (should (equal path "threads/thread-1/git"))
                         (cl-incf reads)
                         (funcall completed
                                  `((thread_id . "thread-1")
                                    (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                                    (branch . "assist/thread")
                                    (published_revision . ,oid) (state . "available")
                                    (observed_at . "2026-12-08T09:00:00Z")
                                    (merge_check . ((commit . ,oid)
                                                    (main_revision . ,(make-string 40 ?c))
                                                    (incorporated . t)))) nil))))
              (emacsos-assist-web-git--finish-merge-refresh nil)
              (should (string-match-p "checkout update incomplete" (buffer-string)))
              (emacsos-assist-web-git--status-refresh)
              (should (= reads 2))
              (should emacsos-assist-web-git--status-fresh)
              (should (string-match-p "checkout update incomplete" (buffer-string))))))
      (kill-buffer view) (kill-buffer source))))
(ert-deftest test-assist-web-git-reopened-status-preserves-checkout-warning ()
  "Reopening Status must retain an incomplete-checkout completion outcome."
  (let ((source (generate-new-buffer " *r2-source*"))
        (view (get-buffer-create "*Assist Git thread-1*"))
        (emacsos-assist-web--thread-safety (make-hash-table :test #'equal))
        (oid (make-string 40 ?a)) (reads 0))
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata
                        '(:tid "thread-1" :repo-key "aaaaaaaaaaaaaaaaaaaa"
                          :branch "assist/thread" :status "ready")
                        emacsos-assist-web-git--merge-intent
                        (list :identity '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                              :branch "assist/thread" :commit oid :auth 0
                              :verified t :message "Merged and pushed")))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa"))
            (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                      ((symbol-function 'emacsos-assist-web-git--status-inspect-local)
                       (lambda (_view _generation _metadata completed)
                         (funcall completed t)))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (method path _body completed &rest _)
                         (should (equal method "GET"))
                         (should (equal path "threads/thread-1/git"))
                         (cl-incf reads)
                         (funcall completed
                                  `((thread_id . "thread-1")
                                    (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                                    (branch . "assist/thread")
                                    (published_revision . ,oid) (state . "available")
                                    (observed_at . "2026-12-08T09:00:00Z")
                                    (merge_check . ((commit . ,oid)
                                                    (main_revision . ,(make-string 40 ?c))
                                                    (incorporated . t)))) nil))))
              (emacsos-assist-web-git--finish-merge-refresh nil)
              (should (string-match-p "checkout update incomplete" (buffer-string)))
              (kill-buffer view)
              (with-current-buffer source (emacsos-assist-web-git-status))
              (setq view (get-buffer "*Assist Git thread-1*"))
              (with-current-buffer view
                (should (= reads 2))
                (should emacsos-assist-web-git--status-fresh)
                (should (string-match-p "checkout update incomplete" (buffer-string)))))))
      (kill-buffer view) (kill-buffer source))))
(ert-deftest test-assist-web-git-reopened-status-preserves-interruption-warning ()
  "A canonical sync error interrupting checkout refresh remains visible after reopening."
  (let ((source (generate-new-buffer " *r2-source*"))
        (view (get-buffer-create "*Assist Git thread-1*"))
        (emacsos-assist-web--thread-safety (make-hash-table :test #'equal))
        (oid (make-string 40 ?a)) (reads 0))
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata
                        '(:tid "thread-1" :repo-key "aaaaaaaaaaaaaaaaaaaa"
                          :branch "assist/thread" :status "ready")
                        emacsos-assist-web-git--merge-intent
                        (list :identity '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                              :branch "assist/thread" :commit oid :auth 0
                              :verified t :message "Merged and pushed")))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa"))
            (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                      ((symbol-function 'emacsos-assist-web-git--status-inspect-local)
                       (lambda (_view _generation _metadata completed)
                         (funcall completed nil)))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (method path _body completed &rest _)
                         (should (equal method "GET"))
                         (should (equal path "threads/thread-1/git"))
                         (cl-incf reads)
                         (funcall completed
                                  `((thread_id . "thread-1")
                                    (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                                    (branch . "assist/thread")
                                    (published_revision . ,oid) (state . "available")
                                    (observed_at . "2026-12-08T09:00:00Z")
                                    (merge_check . ((commit . ,oid)
                                                    (main_revision . ,(make-string 40 ?c))
                                                    (incorporated . t)))) nil))))
              (with-current-buffer source
                (setq-local emacsos-assist-web-git--post-merge-view view)
                (emacsos-assist-web-git--note
                 '(:tid "thread-1" :repo-key "aaaaaaaaaaaaaaaaaaaa"
                   :branch "assist/thread" :status "ready"
                   :sync-error "Synthetic temporary Git unavailability")))
              (should (string-match-p "refresh interrupted" (buffer-string)))
              (kill-buffer view)
              (with-current-buffer source (emacsos-assist-web-git-status))
              (setq view (get-buffer "*Assist Git thread-1*"))
              (with-current-buffer view
                (should (= reads 1))
                (should emacsos-assist-web-git--status-fresh)
                (should (string-match-p "refresh interrupted" (buffer-string)))))))
      (kill-buffer view) (kill-buffer source))))

(ert-deftest test-assist-web-git-completion-message-keeps-exact-owner ()
  "A late completion cannot rewrite another source, intent or authorization."
  (dolist (changed '(auth intent source unverified dead-source))
    (let* ((source (generate-new-buffer " *completion-owner-source*"))
           (other (generate-new-buffer " *completion-other-source*"))
           (view (generate-new-buffer " *completion-owner-view*"))
           (intent (list :identity '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                         :auth 0 :verified t :message "Original receipt"))
           (next (copy-tree intent)) callback)
      (unwind-protect
          (progn
            (setf (plist-get next :message) "Newer receipt")
            (with-current-buffer source
              (setq-local emacsos-assist-web--thread-id "thread-1"
                          emacsos-assist-web-git--metadata test-assist-web-git--metadata
                          emacsos-assist-web-git--merge-intent intent))
            (with-current-buffer view
              (special-mode)
              (setq-local emacsos-assist-web-git--status-source source)
              (cl-letf (((symbol-function 'emacsos-assist-web-git--status-refresh)
                         (lambda (completed) (setq callback completed))))
                (emacsos-assist-web-git--finish-merge-refresh nil)))
            (pcase changed
              ('auth (with-current-buffer source (cl-incf emacsos-assist-web--auth-epoch)))
              ('intent (with-current-buffer source
                         (setq emacsos-assist-web-git--merge-intent next)))
              ('source (with-current-buffer view
                         (setq emacsos-assist-web-git--status-source other)))
              ('unverified (setf (plist-get intent :verified) nil))
              ('dead-source (kill-buffer source)))
            (with-current-buffer view (funcall callback nil nil))
            (should (equal (plist-get intent :message) "Original receipt"))
            (should (equal (plist-get next :message) "Newer receipt")))
        (kill-buffer view) (when (buffer-live-p source) (kill-buffer source))
        (kill-buffer other)))))

(ert-deftest test-assist-web-git-interruption-message-keeps-current-owner ()
  "Interruption cannot retain a receipt outside its authorized source intent."
  (dolist (changed '(auth denied source unverified dead-view))
    (let* ((source (generate-new-buffer " *interruption-owner-source*"))
           (other (generate-new-buffer " *interruption-other-source*"))
           (view (generate-new-buffer " *interruption-owner-view*"))
           (intent (list :identity '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                         :auth 0 :verified t :message "Original receipt")))
      (unwind-protect
          (progn
            (with-current-buffer source
              (setq-local emacsos-assist-web--thread-id "thread-1"
                          emacsos-assist-web-git--metadata test-assist-web-git--metadata
                          emacsos-assist-web-git--merge-intent intent
                          emacsos-assist-web-git--post-merge-view view))
            (with-current-buffer view
              (special-mode)
              (setq-local emacsos-assist-web-git--status-source source))
            (pcase changed
              ('auth (with-current-buffer source (cl-incf emacsos-assist-web--auth-epoch)))
              ('denied (with-current-buffer source (setq emacsos-assist-web--denied t)))
              ('source (with-current-buffer view
                         (setq emacsos-assist-web-git--status-source other)))
              ('unverified (setf (plist-get intent :verified) nil))
              ('dead-view (kill-buffer view)))
            (with-current-buffer source
              (emacsos-assist-web-git--stop-merge-refresh)
              (should-not emacsos-assist-web-git--post-merge-view))
            (should (equal (plist-get intent :message) "Original receipt")))
        (when (buffer-live-p view) (kill-buffer view))
        (kill-buffer source) (kill-buffer other)))))

(ert-deftest test-assist-web-git-completion-error-retains-current-message ()
  "An owned refresh error remains in the existing intent used by reopened Status."
  (let ((source (generate-new-buffer " *completion-error-source*")))
    (unwind-protect
        (with-temp-buffer
          (special-mode)
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web-git--merge-intent
                        (list :identity '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                              :auth 0 :verified t :message "Merged and pushed")))
          (setq-local emacsos-assist-web-git--status-source source)
          (cl-letf (((symbol-function 'emacsos-assist-web-git--status-refresh)
                     (lambda (&rest _) (error "Synthetic refresh failure"))))
            (emacsos-assist-web-git--finish-merge-refresh nil))
          (with-current-buffer source
            (should (string-match-p
                     "refresh unavailable"
                     (plist-get emacsos-assist-web-git--merge-intent :message)))))
      (kill-buffer source))))

(defconst test-assist-web-git--browser-snapshot
  '((thread . ((id . "thread-1") (description . "Synthetic") (status . "ready")
               (workspace . ((repo_label . "Synthetic")))))
    (messages . nil) (has_older_messages . nil) (next_before . nil)))

(ert-deftest test-assist-web-git-terminal-merge-releases-owner-after-auth-change ()
  "A stale terminal receipt releases its pending slot without applying success."
  (let ((source (generate-new-buffer " *merge-auth-source*")) callback)
    (unwind-protect
        (with-temp-buffer
          (special-mode)
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata))
          (setq emacsos-assist-web-git--status-source source
                emacsos-assist-web-git--status-identity '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                emacsos-assist-web-git--status-fresh t
                emacsos-assist-web-git--status-server
                `((branch . "assist/thread") (state . "available")
                  (published_revision . ,(make-string 40 ?a))))
          (cl-letf (((symbol-function 'emacsos-assist-web-git--status-observation-current-p)
                     (lambda () t))
                    ((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                    ((symbol-function 'emacsos-assist-web--request)
                     (lambda (_method _path _body fn &rest _) (setq callback fn))))
            (emacsos-assist-web-git--status-confirm))
          (should emacsos-assist-web-git--status-pending)
          (with-current-buffer source (cl-incf emacsos-assist-web--auth-epoch))
          (funcall callback '((http_status . 200) (outcome . "merged")) nil)
          (should-not emacsos-assist-web-git--status-pending)
          (should (string-match-p "unconfirmed" (buffer-string)))
          (should-not (string-match-p "Merged and pushed" (buffer-string))))
      (kill-buffer source))))

(ert-deftest test-assist-web-git-deferred-proof-fences-newer-refresh ()
  "A canonical response schedules no inline read and cannot outlive its owner."
  (with-temp-buffer
    (let (callback requested)
      (setq-local emacsos-assist-web--thread-id "thread-1"
                  emacsos-assist-web-git--metadata test-assist-web-git--metadata
                  emacsos-assist-web-git--merge-intent
                  '(:identity ("thread-1" . "aaaaaaaaaaaaaaaaaaaa") :auth 0))
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_delay _repeat fn &rest _) (setq callback fn)))
                ((symbol-function 'emacsos-assist-web-git--refresh-merge-result)
                 (lambda () (setq requested t))))
        (emacsos-assist-web-git--defer-merge-result)
        (should callback)
        (should-not requested)
        (cl-incf emacsos-assist-web--refresh-generation)
        (funcall callback)
        (should-not requested)
        (emacsos-assist-web-git--defer-merge-result)
        (cl-incf emacsos-assist-web--auth-epoch)
        (funcall callback)
        (should-not requested)))))

(ert-deftest test-assist-web-git-snapshot-checkout-keeps-proof-after-callback ()
  "First checkout and successful Run paths enqueue once without inline proof."
  (dolist (trigger '(first-open successful-run))
    (with-temp-buffer
      (let (callback requested fetched)
        (setq-local emacsos-assist-web--thread-id "thread-1"
                    emacsos-assist-web-git--metadata test-assist-web-git--metadata
                    emacsos-assist-web-git--merge-intent
                    '(:identity ("thread-1" . "aaaaaaaaaaaaaaaaaaaa") :auth 0))
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (_delay _repeat fn &rest _) (setq callback fn)))
                  ((symbol-function 'emacsos-assist-web--canonical-authorized) #'ignore)
                  ((symbol-function 'emacsos-assist-web-git--note)
                   (lambda (_) (eq trigger 'first-open)))
                  ((symbol-function 'emacsos-assist-web-git--refresh-merge-result)
                   (lambda () (setq requested t)))
                  ((symbol-function 'emacsos-assist-web-git--enqueue)
                   (lambda (_metadata manual) (should manual) (setq fetched t))))
          (emacsos-assist-web-git--note-snapshot
           '((thread . ((id . "thread-1") (status . "ready")
                        (workspace . ((repo_key . "aaaaaaaaaaaaaaaaaaaa")
                                      (branch . "assist/thread"))))))
           (when (eq trigger 'successful-run) "run-1"))
          (should fetched)
          (should callback)
          (should-not requested)
          (funcall callback)
          (should requested))))))

(ert-deftest test-assist-web-status-browser-action-without-git-and-after-return ()
  "The existing Status entry opens only the current source's live offer."
  (let ((source (generate-new-buffer " *status-browser-source*")) view opened)
    (unwind-protect
        (progn
          (with-current-buffer source
            (emacsos-assist-web-mode)
            (setq-local emacsos-assist-web--thread-id "thread-browser"
                        emacsos-assist-web-git--metadata nil
                        emacsos-assist-web--snapshot
                        '((thread . ((id . "thread-browser") (description . "Synthetic")
                                     (status . "paused") (workspace . ((repo_label . "Synthetic")))
                                     (browser_control_url . "https://control.example/thread/thread-browser/browser")))
                          (messages . nil)))
            (cl-letf (((symbol-function 'emacsos-assist-web--request)
                       (lambda (&rest _) (ert-fail "Status must not issue a Git request"))))
              (emacsos-assist-web-git-status)))
          (setq view (get-buffer "*Assist Git thread-browser*"))
          (with-current-buffer view
            (goto-char (point-min))
            (should (search-forward "Control the live browser" nil t))
            (let ((button (button-at (1- (point)))))
              (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq opened url)))
                        ((symbol-function 'emacsos-assist-web--request)
                         (lambda (_method _path _payload callback &rest _)
                           (funcall callback (copy-tree emacsos-assist-web--snapshot) nil))))
                (button-activate button)
                (should (equal opened "https://control.example/thread/thread-browser/browser"))
                (with-current-buffer source
                  (setf (alist-get 'browser_control_url (alist-get 'thread emacsos-assist-web--snapshot)) nil))
                (setq opened nil)
                (button-activate button)
                (should-not opened)))
            (emacsos-assist-web-git--status-render)
            (should-not (string-match-p "Control the live browser" (buffer-string)))
            (should (string-match-p "No live browser control offer" (buffer-string)))
            (with-current-buffer source
              (setf (alist-get 'browser_control_url (alist-get 'thread emacsos-assist-web--snapshot))
                    "https://control.example/thread/thread-browser/browser")
              (setq emacsos-assist-web--snapshot-stale-p t)
              (should-error (emacsos-assist-web-browser-control) :type 'user-error))
            (emacsos-assist-web-git--status-render)
            (should-not (string-match-p "Control the live browser" (buffer-string)))
            (with-current-buffer source
              (setq emacsos-assist-web--snapshot-stale-p nil
                    emacsos-assist-web--thread-id "another-thread"))
            (should-error (emacsos-assist-web-git--status-browser-control nil) :type 'user-error))
          (with-current-buffer source
            (setq emacsos-assist-web--thread-id "thread-browser")
            (should-error (emacsos-assist-web-git-merge) :type 'user-error)))
      (when (buffer-live-p view) (kill-buffer view))
      (kill-buffer source))))

(ert-deftest test-assist-web-status-browser-checks-hidden-source-again-before-opening ()
  "A retired server offer cannot open from an unchanged hidden source snapshot."
  (let ((source (generate-new-buffer " *status-hidden-source*"))
        (view (generate-new-buffer " *status-hidden-view*"))
        (snapshot (copy-tree test-assist-web-git--browser-snapshot)) callback opened)
    (unwind-protect
        (progn
          (setf (alist-get 'browser_control_url (alist-get 'thread snapshot))
                "https://control.example/thread/thread-1/browser")
          (with-current-buffer source
            (emacsos-assist-web-mode)
            (emacsos-assist-web--stop-thread-observation)
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web--snapshot (copy-tree snapshot)))
          (with-current-buffer view
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity '("thread-1"))
            (cl-letf (((symbol-function 'emacsos-assist-web--request)
                       (lambda (method path _payload fn &rest _)
                         (should (equal method "GET"))
                         (should (equal path "threads/thread-1"))
                         (setq callback fn)))
                      ((symbol-function 'browse-url) (lambda (url &rest _) (setq opened url))))
              (emacsos-assist-web-git--status-browser-control nil)
              (should callback)
              (should-not opened)
              (setf (alist-get 'browser_control_url (alist-get 'thread snapshot)) nil)
              (funcall callback snapshot nil)
              (should-not opened)
              ;; A fresh offer opens exactly the validated host-issued URL.
              (setf (alist-get 'browser_control_url (alist-get 'thread snapshot))
                    "https://other.example/thread/thread-1/browser")
              (emacsos-assist-web-git--status-browser-control nil)
              (funcall callback snapshot nil)
              (should (equal opened "https://other.example/thread/thread-1/browser"))
              (setq opened nil)
              (emacsos-assist-web-git--status-browser-control nil)
              (let ((older callback) (retired (copy-tree snapshot)))
                (emacsos-assist-web-git--status-browser-control nil)
                (setf (alist-get 'browser_control_url (alist-get 'thread retired)) nil)
                (funcall callback retired nil)
                (funcall older snapshot nil)
                (should-not opened))
              (emacsos-assist-web-git--status-browser-control nil)
              (with-current-buffer source (cl-incf emacsos-assist-web--auth-epoch))
              (funcall callback snapshot nil)
              (should-not opened))))
      (kill-buffer source)
      (kill-buffer view))))

(ert-deftest test-assist-web-status-browser-read-supersedes-older-git-denial ()
  "A validated browser read keeps an older Git denial from disabling its thread."
  (let ((emacsos-assist-web--thread-safety (make-hash-table :test #'equal))
        (source (generate-new-buffer " *browser-auth-source*"))
        (view (generate-new-buffer " *browser-auth-status*"))
        (snapshot (copy-tree test-assist-web-git--browser-snapshot)) record opened)
    (unwind-protect
        (progn
          (setf (alist-get 'browser_control_url (alist-get 'thread snapshot))
                "https://control.example/thread/thread-1/browser")
          (with-current-buffer source
            (emacsos-assist-web-mode)
            (emacsos-assist-web--stop-thread-observation)
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web--snapshot snapshot)
            (setq record (emacsos-assist-web--thread-safety-record "thread-1" t)))
          (with-current-buffer view
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity '("thread-1"))
            (cl-letf (((symbol-function 'emacsos-assist-web--request)
                       (lambda (_method _path _payload callback &rest _)
                         (let ((emacsos-assist-web--current-canonical-get-owner
                                (cons record 2)))
                           (funcall callback snapshot nil))))
                      ((symbol-function 'browse-url) (lambda (url &rest _) (setq opened url))))
              (emacsos-assist-web-git--status-browser-control nil)))
          (should opened)
          (should-not (emacsos-assist-web--http-access-status
                       source "GET" "threads/thread-1/git" 403 nil nil
                       "thread-1" (cons record 1)))
          (with-current-buffer source (should-not emacsos-assist-web--denied)))
      (kill-buffer source)
      (kill-buffer view))))

(ert-deftest test-assist-web-status-browser-rejects-reply-after-source-refresh ()
  "A real newer thread refresh clearing the offer retires a pending Status read."
  (let ((emacsos-assist-web-cache-directory (make-temp-file "browser-read-order-" t))
        (emacsos-assist-web--thread-safety (make-hash-table :test #'equal))
        (source (generate-new-buffer " *browser-refresh-source*"))
        (view (generate-new-buffer " *browser-refresh-status*"))
        (offered (copy-tree test-assist-web-git--browser-snapshot)) pending opened)
    (unwind-protect
        (progn
          (setf (alist-get 'browser_control_url (alist-get 'thread offered))
                "https://control.example/thread/thread-1/browser")
          (with-current-buffer source
            (emacsos-assist-web-mode)
            (emacsos-assist-web--stop-thread-observation)
            (setq emacsos-assist-web--thread-id "thread-1")
            (emacsos-assist-web--render (copy-tree offered)))
          (with-current-buffer view
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity '("thread-1"))
            (cl-letf (((symbol-function 'emacsos-assist-web--request)
                       (lambda (_method _path _payload callback &rest _)
                         (setq pending callback)))
                      ((symbol-function 'browse-url) (lambda (url &rest _) (setq opened url))))
              (emacsos-assist-web-git--status-browser-control nil)
              (with-current-buffer source
                (cl-letf (((symbol-function 'emacsos-assist-web--request)
                           (lambda (_method _path _payload callback &rest _)
                             (let ((fresh (copy-tree offered)))
                               (setf (alist-get 'browser_control_url (alist-get 'thread fresh)) nil)
                               (funcall callback fresh nil)))))
                  (emacsos-assist-web-refresh-thread))
                (should-not (alist-get 'browser_control_url
                                       (alist-get 'thread emacsos-assist-web--snapshot))))
              (funcall pending offered nil)
              (should-not opened))))
      (kill-buffer source)
      (kill-buffer view)
      (delete-directory emacsos-assist-web-cache-directory t))))

(ert-deftest test-assist-web-git-phone-header-keeps-both-touch-actions-visible ()
  "Narrow phone headers preserve Status, Merge and a clickable Run action."
  (with-temp-buffer
    (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 40))
              ((symbol-function 'emacsos-assist-web-git--thread-header)
               (lambda () "Git branch and long published commit")))
      (dolist (run (list nil (concat (emacsos-assist-web--padded-action
                                      "Review" #'emacsos-assist-web-review-approval)
                                   (emacsos-assist-web--details-link))))
        (cl-letf (((symbol-function 'emacsos-assist-web--lifecycle-header)
                   (lambda () run)))
          (let* ((header (emacsos-assist-web--thread-header))
                 (merge (string-match "\\[Merge\\]" header)))
            (should (string-match "\\[Status\\]" header))
            (should merge)
            (should (<= (string-width header) 40))
            (should-not (string-match "\\[Git\\]" header))
            (when run
              (let* ((review (string-match "\\[Review\\]" header))
                     (map (and review (get-text-property review 'local-map header))))
                (should review)
                (should (eq (lookup-key map [header-line mouse-1])
                            #'emacsos-assist-web-review-approval))))))))))

(ert-deftest test-assist-web-git-phone-header-keeps-recovery-details-touchable ()
  "Narrow headers retain the original Run-details link in recovery states."
  (with-temp-buffer
    (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 40)))
      (let ((emacsos-assist-web--thread-id "thread-1")
            (emacsos-assist-web--run-outcome-uncertain '(unverified)))
          (let* ((header (emacsos-assist-web--thread-header))
                 (details (string-match (regexp-quote "[?]") header))
                 (map (and details
                           (get-text-property details 'local-map header))))
            (should (string-match-p "\\[Status\\]" header))
            (should (string-match-p "\\[Merge\\]" header))
            (should (<= (string-width header) 40))
            (should details)
            (should (eq (lookup-key map [header-line mouse-1])
                        #'emacsos-assist-web-status-details))
            (should (eq (get-text-property details 'mouse-face header)
                        'highlight))
            (should (get-text-property (1- details) 'display header)))))))

(ert-deftest test-assist-web-git-pending-merge-keeps-outcome-buffer ()
  "Do not lose the in-flight POST callback by killing its status buffer."
  (let ((view (generate-new-buffer " *assist-git-pending-view*")))
    (unwind-protect
        (with-current-buffer view
          (special-mode)
          (add-hook 'kill-buffer-query-functions
                    #'emacsos-assist-web-git--status-may-kill-p nil t)
          (setq-local emacsos-assist-web-git--status-pending t)
          (should-not (kill-buffer view))
          (should (buffer-live-p view))
          (setq emacsos-assist-web-git--status-pending nil)
          (should (kill-buffer view)))
      (when (buffer-live-p view) (kill-buffer view)))))

(ert-deftest test-assist-web-git-helper-uses-desktop-python-path ()
  "Find Python in Emacs exec-path, including a graphical desktop install."
  (with-temp-buffer
    (let (command)
      (cl-letf (((symbol-function 'executable-find)
                 (lambda (name) (and (equal name "python3") "/tools/python3")))
                ((symbol-function 'make-process)
                 (lambda (&rest options)
                   (setq command (plist-get options :command))
                   'test-process))
                ((symbol-function 'process-send-string) #'ignore)
                ((symbol-function 'process-send-eof) #'ignore))
        (setq emacsos-assist-web-git--epoch 1)
        (emacsos-assist-web-git--enqueue test-assist-web-git--metadata)
        (should (equal command (list "/tools/python3" emacsos-assist-web-git-helper)))))))

(ert-deftest test-assist-web-git-status-shows-factual-mismatch-and-stale-state ()
  (let ((source (generate-new-buffer " *assist-git-display-source*")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata))
          (with-temp-buffer
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                        emacsos-assist-web-git--status-observation-source source
                        emacsos-assist-web-git--status-auth-epoch 0
                        emacsos-assist-web-git--status-fresh t
                        emacsos-assist-web-git--status-server
                        '((branch . "assist/server")
                          (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
                          (state . "available") (observed_at . "2026-10-18T15:00:00+00:00"))
                        emacsos-assist-web-git--status-local
                        '((branch . "other")
                          (local_oid . "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
                          (observed_at . "2026-10-18T15:00:01+00:00")))
            (emacsos-assist-web-git--status-render)
            (should (string-match-p "different branch or commit" (buffer-string)))
            (should (string-match-p "Local observation: at .*may now be stale" (buffer-string)))
            (should (string-match-p "Unsaved, staged, uncommitted, untracked"
                                    (buffer-string)))
            (with-current-buffer source
              (cl-incf emacsos-assist-web--auth-epoch))
            (emacsos-assist-web-git--status-render)
            (should (string-match-p "stale/unavailable" (buffer-string)))
            (should-not (string-match-p "different branch or commit" (buffer-string)))
            (should-not (string-match-p "SERVER Merge & Push  " (buffer-string)))))
      (kill-buffer source))))

(ert-deftest test-assist-web-git-status-keeps-checkout-and-help-touch-controls ()
  "Compact headers lead to reachable checkout refresh and Git details."
  (let ((source (generate-new-buffer " *assist-git-controls-source*"))
        (view (generate-new-buffer " *assist-git-controls-view*"))
        actions)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa"))
            (emacsos-assist-web-git--status-render)
            (cl-letf (((symbol-function 'emacsos-assist-web-git-refresh)
                       (lambda () (push (cons 'refresh (current-buffer)) actions)))
                      ((symbol-function 'emacsos-assist-web-git-thread-details)
                       (lambda () (push (cons 'details (current-buffer)) actions))))
              (goto-char (point-min))
              (search-forward "Refresh checkout")
              (button-activate (button-at (1- (point))))
              (goto-char (point-min))
              (search-forward "Git details")
              (button-activate (button-at (1- (point)))))
            (should (equal actions (list (cons 'details source)
                                         (cons 'refresh source))))))
      (kill-buffer view)
      (kill-buffer source))))

(ert-deftest test-assist-web-git-local-probe-failure-still-observes-server ()
  (let ((source (generate-new-buffer " *assist-git-probe-source*"))
        (view (generate-new-buffer " *assist-git-probe-view*"))
        requested)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web--denied nil))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa"))
            (cl-letf (((symbol-function 'emacsos-assist-web-git--status-inspect-local)
                       (lambda (&rest _) (error "Python unavailable")))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (method path _body callback &rest options)
                         (setq requested (list method path options))
                         (funcall callback nil '(:kind transport)))))
              (emacsos-assist-web-git--status-refresh))
            (should (equal requested
                           '("GET" "threads/thread-1/git" (nil nil nil nil t))))
            (should (eq emacsos-assist-web-git--status-local-state 'unavailable))
            (should (string-match-p "Local observation: unavailable" (buffer-string)))))
      (kill-buffer view)
      (kill-buffer source))))

(ert-deftest test-assist-web-git-scrolled-view-prompts-for-exact-server-commit ()
  (let ((source (generate-new-buffer " *assist-git-arm-source*"))
        (view (generate-new-buffer " *assist-git-arm-view*"))
        prompt request)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web--denied nil))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                        emacsos-assist-web-git--status-fresh t
                        emacsos-assist-web-git--status-observation-source source
                        emacsos-assist-web-git--status-auth-epoch 0
                        emacsos-assist-web-git--status-server
                        '((branch . "assist/server") (state . "available")
                          (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")))
            (emacsos-assist-web-git--status-render)
            (goto-char (point-max))
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (text) (setq prompt text) t))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (method path _body _callback &rest _)
                         (setq request (list method path)))))
              (emacsos-assist-web-git--status-confirm))
            (should (equal request '("POST" "threads/thread-1/merge")))
            (should (string-match-p "assist/server" prompt))
            (should (string-match-p "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" prompt))
            (should (string-match-p "Local unsaved/staged/uncommitted/untracked/unpushed work excluded" prompt))
            (setq emacsos-assist-web-git--status-pending t)
            (should-error (emacsos-assist-web-git--status-refresh) :type 'user-error)))
      (kill-buffer view)
      (kill-buffer source))))

(ert-deftest test-assist-web-git-minibuffer-cancel-never-submits ()
  "Declining the minibuffer question leaves the server untouched."
  (let ((source (generate-new-buffer " *assist-git-shortcut-source*"))
        (view (generate-new-buffer " *assist-git-shortcut-view*"))
        submitted)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                        emacsos-assist-web-git--status-fresh t
                        emacsos-assist-web-git--status-observation-source source
                        emacsos-assist-web-git--status-auth-epoch 0
                        emacsos-assist-web-git--status-server
                        '((branch . "assist/server") (state . "available")
                          (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")))
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (&rest _) (setq submitted t))))
              (emacsos-assist-web-git--status-confirm))
            (should-not submitted)
            (should-not emacsos-assist-web-git--status-pending)
            (should (string-match-p "Merge cancelled" (buffer-string)))
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (&rest _) (signal 'quit nil)))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (&rest _) (setq submitted t))))
              (emacsos-assist-web-git--status-confirm))
            (should-not submitted)))
      (kill-buffer view)
      (kill-buffer source))))

(ert-deftest test-assist-web-git-merge-key-prompts-after-fresh-server-get ()
  "The shortcut waits for the exact fresh server observation before prompting."
  (let ((source (generate-new-buffer " *assist-git-fresh-source*"))
        (view (generate-new-buffer " *assist-git-fresh-view*"))
        callback prompted)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web--denied nil))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                        emacsos-assist-web-git--status-prompt-after-refresh t)
            (cl-letf (((symbol-function 'emacsos-assist-web-git--status-inspect-local)
                       #'ignore)
                      ((symbol-function 'emacsos-assist-web-git--status-confirm)
                       (lambda () (setq prompted t)))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (_method _path _body fn &rest _) (setq callback fn))))
              (emacsos-assist-web-git--status-refresh)
              (should-not prompted)
              (funcall callback
                       '((thread_id . "thread-1")
                         (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                         (branch . "assist/server")
                         (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
                         (state . "available")
                         (observed_at . "2026-10-20T12:00:00Z")) nil)
              (should prompted)
              (should-not emacsos-assist-web-git--status-prompt-after-refresh))))
      (when (buffer-live-p view) (kill-buffer view))
      (when (buffer-live-p source) (kill-buffer source)))))

(ert-deftest test-assist-web-git-open-status-binds-tab-navigation ()
  "Status TAB navigation does not alter unrelated special-mode buffers."
  (let ((source (generate-new-buffer " *assist-git-tab-source*"))
        (view nil)
        (ordinary (generate-new-buffer " *assist-git-ordinary-special*"))
        (original-tab (lookup-key special-mode-map (kbd "TAB")))
        (original-backtab (lookup-key special-mode-map (kbd "<backtab>"))))
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-tab"
                        emacsos-assist-web-git--metadata
                        '(:tid "thread-tab" :repo-key "aaaaaaaaaaaaaaaaaaaa"
                          :branch "assist/thread" :status "ready"))
            (cl-letf (((symbol-function 'emacsos-assist-web-git--status-refresh)
                       #'ignore)
                      ((symbol-function 'pop-to-buffer) #'ignore))
              (emacsos-assist-web-git--open-status)))
          (setq view (get-buffer "*Assist Git thread-tab*"))
          (should view)
          (with-current-buffer view
            (should (eq (key-binding (kbd "TAB")) #'forward-button))
            (should (eq (key-binding (kbd "<backtab>")) #'backward-button))
            (should-not (eq (current-local-map) special-mode-map)))
          (with-current-buffer ordinary
            (special-mode)
            (should (equal (lookup-key (current-local-map) (kbd "TAB"))
                           original-tab))
            (should (equal (lookup-key (current-local-map) (kbd "<backtab>"))
                           original-backtab))))
      (when (buffer-live-p view) (kill-buffer view))
      (kill-buffer ordinary)
      (kill-buffer source))))

(ert-deftest test-assist-web-git-facts-change-during-prompt-blocks-post ()
  "A server observation replaced while prompting cannot be merged."
  (let ((source (generate-new-buffer " *assist-git-target-source*"))
        (view (generate-new-buffer " *assist-git-target-view*"))
        submitted)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                        emacsos-assist-web-git--status-fresh t
                        emacsos-assist-web-git--status-observation-source source
                        emacsos-assist-web-git--status-auth-epoch 0
                        emacsos-assist-web-git--status-server
                        '((branch . "assist/server") (state . "available")
                          (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")))
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (&rest _)
                         (setq emacsos-assist-web-git--status-server
                               '((branch . "assist/new") (state . "available")
                                 (published_revision . "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")))
                         t))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (&rest _) (setq submitted t))))
              (should-error (emacsos-assist-web-git--status-confirm) :type 'user-error))
            (should-not submitted)))
      (kill-buffer view)
      (kill-buffer source))))

(ert-deftest test-assist-web-git-authorization-change-during-prompt-blocks-post ()
  "Reauthorization cannot reuse the Git observation from before the prompt."
  (let ((source (generate-new-buffer " *assist-git-auth-prompt-source*"))
        (view (generate-new-buffer " *assist-git-auth-prompt-view*"))
        submitted)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web--denied nil))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                        emacsos-assist-web-git--status-fresh t
                        emacsos-assist-web-git--status-observation-source source
                        emacsos-assist-web-git--status-auth-epoch 0
                        emacsos-assist-web-git--status-server
                        '((branch . "assist/server") (state . "available")
                          (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")))
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (&rest _)
                         (with-current-buffer source
                           (cl-incf emacsos-assist-web--auth-epoch))
                         t))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (&rest _) (setq submitted t))))
              (should-error (emacsos-assist-web-git--status-confirm) :type 'user-error))
            (should-not submitted)))
      (when (buffer-live-p view) (kill-buffer view))
      (when (buffer-live-p source) (kill-buffer source)))))

(ert-deftest test-assist-web-git-reauthorization-requires-new-facts-before-prompt ()
  "A later reauthorization does not revive facts from the old auth epoch."
  (let ((source (generate-new-buffer " *assist-git-reauth-source*"))
        (view (generate-new-buffer " *assist-git-reauth-view*"))
        prompted submitted)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web--denied nil))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                        emacsos-assist-web-git--status-fresh t
                        emacsos-assist-web-git--status-observation-source source
                        emacsos-assist-web-git--status-auth-epoch 0
                        emacsos-assist-web-git--status-server
                        '((branch . "assist/server") (state . "available")
                          (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")))
            (with-current-buffer source
              (setq emacsos-assist-web--denied t)
              (cl-incf emacsos-assist-web--auth-epoch)
              (setq emacsos-assist-web--denied nil))
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (&rest _) (setq prompted t) t))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (&rest _) (setq submitted t))))
              (should-error (emacsos-assist-web-git--status-confirm) :type 'user-error))
            (should-not prompted)
            (should-not submitted)
            (should-not emacsos-assist-web-git--status-fresh)
            (should (string-match-p "authorization changed" (buffer-string)))))
      (when (buffer-live-p view) (kill-buffer view))
      (when (buffer-live-p source) (kill-buffer source)))))

(ert-deftest test-assist-web-git-denial-survives-new-request-and-dead-origin ()
  "A newer request is not authority; a live peer still receives denial."
  (let ((emacsos-assist-web--thread-safety (make-hash-table :test 'equal))
        (origin (generate-new-buffer " *assist-git-dead-origin*"))
        (peer (generate-new-buffer " *assist-git-dead-peer*"))
        owner)
    (unwind-protect
        (progn
          (dolist (buffer (list origin peer))
            (with-current-buffer buffer
              (setq-local emacsos-assist-web--thread-id "thread-auth-dead")))
          (with-current-buffer origin
            (let ((record (emacsos-assist-web--thread-safety-record
                           "thread-auth-dead" t)))
              (setq owner (cons record 1))))
          ;; Starting another Git GET, even one that fails locally, does not
          ;; establish new authorization or discard the first denial.
          (with-current-buffer peer
            (emacsos-assist-web--thread-safety-record "thread-auth-dead" t))
          (kill-buffer origin)
          (should (emacsos-assist-web--http-access-status
                   origin "GET" "threads/thread-auth-dead/git"
                   403 nil nil "thread-auth-dead" owner))
          (should (eq (buffer-local-value 'emacsos-assist-web--denied peer) t)))
      (when (buffer-live-p origin) (kill-buffer origin))
      (when (buffer-live-p peer) (kill-buffer peer)))))

(ert-deftest test-assist-web-git-reauthorization-supersedes-old-denial ()
  "Only a validated canonical reauthorization retires the old Git GET."
  (let ((emacsos-assist-web--thread-safety (make-hash-table :test 'equal)))
    (with-temp-buffer
      (setq-local emacsos-assist-web--thread-id "thread-auth-renew")
      (let* ((record (emacsos-assist-web--thread-safety-record
                      "thread-auth-renew" t))
             (owner (cons record 1))
             (emacsos-assist-web--current-canonical-get-owner (cons record 2)))
        (setf (plist-get record :denial) 403)
        (setq emacsos-assist-web--denied t)
        (emacsos-assist-web--canonical-authorized emacsos-assist-web--auth-epoch)
        (should-not (plist-get record :denial))
        (should-not (emacsos-assist-web--http-access-status
                     (current-buffer) "GET" "threads/thread-auth-renew/git"
                     403 nil nil "thread-auth-renew" owner))
        (should-not emacsos-assist-web--denied)))))

(ert-deftest test-assist-web-git-new-canonical-success-supersedes-old-get ()
  "A validated canonical GET supersedes an old Git denial even if none landed."
  (let ((emacsos-assist-web--thread-safety (make-hash-table :test 'equal)))
    (with-temp-buffer
      (setq-local emacsos-assist-web--thread-id "thread-auth-rotate")
      (let* ((record (emacsos-assist-web--thread-safety-record
                      "thread-auth-rotate" t))
             (owner (cons record 1))
             (emacsos-assist-web--current-canonical-get-owner (cons record 2)))
        (emacsos-assist-web--canonical-authorized emacsos-assist-web--auth-epoch)
        (should-not (emacsos-assist-web--http-access-status
                     (current-buffer) "GET" "threads/thread-auth-rotate/git"
                     401 nil nil "thread-auth-rotate" owner))
        (should-not emacsos-assist-web--denied)))))

(ert-deftest test-assist-web-git-newer-denial-survives-older-canonical-success ()
  "A canonical GET started first cannot retire a later Git GET denial."
  (let ((emacsos-assist-web--thread-safety (make-hash-table :test 'equal)))
    (with-temp-buffer
      (setq-local emacsos-assist-web--thread-id "thread-auth-later-denial")
      (let* ((record (emacsos-assist-web--thread-safety-record
                      "thread-auth-later-denial" t))
             (emacsos-assist-web--current-canonical-get-owner (cons record 1))
             (git-owner (cons record 2)))
        (emacsos-assist-web--canonical-authorized emacsos-assist-web--auth-epoch)
        (should (emacsos-assist-web--http-access-status
                 (current-buffer) "GET" "threads/thread-auth-later-denial/git"
                 403 nil nil "thread-auth-later-denial" git-owner))
        (should (eq emacsos-assist-web--denied t))))))

(ert-deftest test-assist-web-git-denied-get-fences-late-status-callback ()
  "A Git GET denial fences same-thread peers before a late success arrives."
  (let ((emacsos-assist-web--thread-safety (make-hash-table :test 'equal))
        (source (generate-new-buffer " *assist-git-auth-source*"))
        (peer (generate-new-buffer " *assist-git-auth-peer*"))
        (view (generate-new-buffer " *assist-git-auth-view*"))
        callback)
    (unwind-protect
        (progn
          (dolist (buffer (list source peer))
            (with-current-buffer buffer
              (setq-local emacsos-assist-web--thread-id "thread-auth-1"
                          emacsos-assist-web-git--metadata
                          '(:tid "thread-auth-1" :repo-key "aaaaaaaaaaaaaaaaaaaa"
                            :branch "assist/thread" :status "ready"))))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-auth-1" . "aaaaaaaaaaaaaaaaaaaa"))
            (cl-letf (((symbol-function 'emacsos-assist-web-git--status-inspect-local)
                       #'ignore)
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (_method _path _body fn &rest _) (setq callback fn))))
              (emacsos-assist-web-git--status-refresh))
            (should callback)
            (should (with-current-buffer source
                      (emacsos-assist-web--http-access-status
                       source "GET" "threads/thread-auth-1/git" 403)))
            (should (eq (buffer-local-value 'emacsos-assist-web--denied peer) t))
            (funcall callback
                     '((thread_id . "thread-auth-1")
                       (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                       (branch . "assist/thread")
                       (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
                       (state . "available")
                       (observed_at . "2026-10-18T16:30:00+00:00")) nil)
            (should-not emacsos-assist-web-git--status-fresh)
            (should (string-match-p "authorization changed" (buffer-string)))))
      (dolist (buffer (list view peer source))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest test-assist-web-git-merge-uses-server-target-not-local-head ()
  (let ((source (generate-new-buffer " *assist-git-source*"))
        (view (generate-new-buffer " *assist-git-view*"))
        request prompt (refreshes 0)
        (remote-outcome "merged")
        (remote-status 200))
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web--denied nil))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")
                        emacsos-assist-web-git--status-fresh t
                        emacsos-assist-web-git--status-observation-source source
                        emacsos-assist-web-git--status-auth-epoch 0
                        emacsos-assist-web-git--status-server
                        '((thread_id . "thread-1")
                          (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                          (branch . "assist/server")
                          (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
                          (state . "available"))
                        emacsos-assist-web-git--status-local
                        '((branch . "other")
                          (local_oid . "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")))
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (text) (setq prompt text) t))
                      ((symbol-function 'emacsos-assist-web-git--refresh-after-merge)
                       (lambda (&rest _) (cl-incf refreshes)))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (method path body callback &optional headers &rest _)
                         (setq request (list method path body headers))
                         (funcall callback `((http_status . ,remote-status)
                                             (outcome . ,remote-outcome)) nil))))
              (emacsos-assist-web-git--status-confirm))
            (should (string-match-p "assist/server" prompt))
            (should (= refreshes 1))
            (should (equal request
                           '("POST" "threads/thread-1/merge" nil
                             (("X-Assist-Expected-Commit" . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")))))
            (should (string-match-p "Merged and pushed" (buffer-string)))
            (setq remote-outcome "stale"
                  remote-status 409
                  emacsos-assist-web-git--status-fresh t)
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (_method _path _body callback &rest _)
                         (funcall callback `((http_status . ,remote-status)
                                             (outcome . ,remote-outcome)) nil))))
              (emacsos-assist-web-git--status-confirm))
            (should (string-match-p "commit changed" (buffer-string)))
            (setq emacsos-assist-web-git--status-fresh t)
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                      ((symbol-function 'emacsos-assist-web--read-token)
                       (lambda () "token"))
                      ((symbol-function 'emacsos-assist-web--trustfiles)
                       (lambda () nil))
                      ((symbol-function 'run-at-time) (lambda (&rest _) nil))
                      ((symbol-function 'url-retrieve)
                       (lambda (_url callback &rest _)
                         (let ((response (generate-new-buffer " *git-merge-conflict*")))
                           (with-current-buffer response
                             (insert "HTTP/1.1 409 Conflict\r\nContent-Type: application/json\r\n\r\n")
                             (setq-local url-http-response-status 409
                                         url-http-content-type "application/json"
                                         url-http-end-of-headers (copy-marker (point)))
                             (insert "{\"outcome\":\"conflict\"}")
                             (funcall callback '(:error (error http 409))))
                           response))))
              (emacsos-assist-web-git--status-confirm))
            (should (string-match-p "Server merge conflicted" (buffer-string)))
            (setq remote-outcome "merged"
                  remote-status 500
                  emacsos-assist-web-git--status-fresh t)
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (_method _path _body callback &rest _)
                         (funcall callback `((http_status . ,remote-status)
                                             (outcome . ,remote-outcome)) nil))))
              (emacsos-assist-web-git--status-confirm))
            (should-not (string-match-p "Merged and pushed" (buffer-string)))
            (should (= refreshes 1))))
      (kill-buffer view)
      (kill-buffer source))))

(ert-deftest test-assist-web-git-verified-merge-refreshes-thread-checkout-and-facts ()
  "A successful merge drives one thread refresh, fetch and fresh Git observation."
  (let ((source (generate-new-buffer " *assist-git-merge-refresh-source*"))
        (view (generate-new-buffer " *assist-git-merge-refresh-view*"))
        (thread-refreshes 0) (fetches 0) (fact-refreshes 0))
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web--denied nil))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa")))
          (cl-letf (((symbol-function 'emacsos-assist-web-refresh-thread)
                     (lambda (&rest _) (cl-incf thread-refreshes)))
                    ((symbol-function 'emacsos-assist-web-git--enqueue)
                     (lambda (&rest _) (cl-incf fetches)))
                    ((symbol-function 'emacsos-assist-web-git--selected-path)
                     (lambda (&rest _) "/tmp/selected-checkout"))
                    ((symbol-function 'emacsos-assist-web-git--status-refresh)
                     (lambda (completed)
                       (cl-incf fact-refreshes)
                       (funcall completed t t))))
            (with-current-buffer view
              (emacsos-assist-web-git--refresh-after-merge source view))
            (should (= thread-refreshes 1))
            (should (= fetches 1))
            (with-current-buffer source
              (emacsos-assist-web-git--receive
               source test-assist-web-git--metadata emacsos-assist-web-git--epoch
               "{\"ok\":true,\"checkout_path\":\"/tmp/selected-checkout\"}" 0 nil))
            (should (= fact-refreshes 1))
            (with-current-buffer view
              (should (string-match-p "Git refresh complete" (buffer-string))))
            (with-current-buffer source
              (should-not emacsos-assist-web-git--post-merge-view))
            (with-current-buffer view
              (emacsos-assist-web-git--refresh-after-merge source view))
            (with-current-buffer source
              (emacsos-assist-web-git--receive
               source test-assist-web-git--metadata emacsos-assist-web-git--epoch
               "{\"ok\":true,\"checkout_path\":\"/tmp/selected-checkout\",\"pending\":\"Local edits\"}" 0 nil))
            (should (= fact-refreshes 2))
            (with-current-buffer view
              (should (string-match-p "checkout update incomplete" (buffer-string))))))
      (when (buffer-live-p view) (kill-buffer view))
      (when (buffer-live-p source) (kill-buffer source)))))

(ert-deftest test-assist-web-git-refresh-completion-waits-for-local-observation ()
  "Server facts alone cannot report a completed Git refresh."
  (let ((source (generate-new-buffer " *assist-git-wait-source*"))
        (view (generate-new-buffer " *assist-git-wait-view*"))
        local-callback result)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web--denied nil))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa"))
            (cl-letf (((symbol-function 'emacsos-assist-web-git--status-inspect-local)
                       (lambda (_view _generation _metadata completed)
                         (setq local-callback completed)))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (_method _path _body callback &rest _)
                         (funcall callback
                                  '((thread_id . "thread-1")
                                    (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                                    (branch . "assist/server")
                                    (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
                                    (state . "available")
                                    (observed_at . "2026-10-20T12:00:00Z")) nil))))
              (emacsos-assist-web-git--status-refresh
               (lambda (server local) (setq result (list server local))))
              (should-not result)
              (funcall local-callback nil)
              (should (equal result '(t nil))))))
      (when (buffer-live-p view) (kill-buffer view))
      (when (buffer-live-p source) (kill-buffer source)))))

(ert-deftest test-assist-web-git-post-merge-thread-refresh-never-reposts-message ()
  "Observing a merged thread cannot retry an unrelated rejected submission."
  (let ((source (generate-new-buffer " *assist-git-rejected-source*"))
        (view (generate-new-buffer " *assist-git-rejected-view*"))
        (posts 0) (observations 0))
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web--denied nil
                        emacsos-assist-web--http-draft '(:text "unsent" :key "old" :posting nil)
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata))
          (with-current-buffer view (special-mode))
          (cl-letf (((symbol-function 'emacsos-assist-web-send)
                     (lambda (&rest _) (cl-incf posts)))
                    ((symbol-function 'emacsos-assist-web-refresh-thread)
                     (lambda (&rest _) (cl-incf observations)))
                    ((symbol-function 'emacsos-assist-web-git--enqueue) #'ignore))
            (with-current-buffer view
              (emacsos-assist-web-git--refresh-after-merge source view)))
          (should (= posts 0))
          (should (= observations 1)))
      (when (buffer-live-p view) (kill-buffer view))
      (when (buffer-live-p source) (kill-buffer source)))))

(ert-deftest test-assist-web-git-late-local-probe-cannot-revive-denied-facts ()
  "Authorization changed after the server GET makes late local facts stale."
  (let ((source (generate-new-buffer " *assist-git-late-auth-source*"))
        (view (generate-new-buffer " *assist-git-late-auth-view*"))
        local-callback result)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id "thread-1"
                        emacsos-assist-web-git--metadata test-assist-web-git--metadata
                        emacsos-assist-web--denied nil))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity
                        '("thread-1" . "aaaaaaaaaaaaaaaaaaaa"))
            (cl-letf (((symbol-function 'emacsos-assist-web-git--status-inspect-local)
                       (lambda (_view _generation _metadata completed)
                         (setq local-callback completed)))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (_method _path _body callback &rest _)
                         (funcall callback
                                  '((thread_id . "thread-1")
                                    (repo_key . "aaaaaaaaaaaaaaaaaaaa")
                                    (branch . "assist/server")
                                    (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
                                    (state . "available")
                                    (observed_at . "2026-10-20T12:00:00Z")) nil))))
              (emacsos-assist-web-git--status-refresh
               (lambda (server local) (setq result (list server local))))
              (should emacsos-assist-web-git--status-fresh)
              (with-current-buffer source
                (cl-incf emacsos-assist-web--auth-epoch))
              (funcall local-callback t)
              (should (equal result '(nil nil)))
              (should-not emacsos-assist-web-git--status-fresh))))
      (when (buffer-live-p view) (kill-buffer view))
      (when (buffer-live-p source) (kill-buffer source)))))

(ert-deftest test-assist-web-git-completed-view-rerenders-on-later-denial ()
  "A later canonical denial removes fresh controls from an existing Git view."
  (let ((emacsos-assist-web--thread-safety (make-hash-table :test 'equal))
        (source (generate-new-buffer " *assist-git-denial-source*"))
        (view (generate-new-buffer " *assist-git-denial-view*"))
        (tid "thread-status-denial-r4")
        (repo "aaaaaaaaaaaaaaaaaaaa")
        completed)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local emacsos-assist-web--thread-id tid
                        emacsos-assist-web-git--metadata
                        `(:tid ,tid :repo-key ,repo :branch "assist/server" :status "ready")
                        emacsos-assist-web--denied nil))
          (with-current-buffer view
            (special-mode)
            (setq-local emacsos-assist-web-git--status-source source
                        emacsos-assist-web-git--status-identity (cons tid repo))
            (cl-letf (((symbol-function 'emacsos-assist-web-git--status-inspect-local)
                       (lambda (_view _generation _metadata callback)
                         (funcall callback t)))
                      ((symbol-function 'emacsos-assist-web--request)
                       (lambda (_method _path _body callback &rest _)
                         (funcall callback
                                  `((thread_id . ,tid) (repo_key . ,repo)
                                    (branch . "assist/server")
                                    (published_revision . "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
                                    (state . "available")
                                    (observed_at . "2026-10-20T14:00:00Z")) nil))))
              (emacsos-assist-web-git--status-refresh
               (lambda (server local) (setq completed (list server local)))))
            (should (equal completed '(t t)))
            (should (string-match-p "Server observation: fresh" (buffer-string)))
            (should (string-match-p "  SERVER Merge & Push  " (buffer-string))))
          (with-current-buffer source
            (emacsos-assist-web--canonical-denied 403))
          (with-current-buffer view
            (should-not emacsos-assist-web-git--status-fresh)
            (should (string-match-p "Server observation: stale/unavailable"
                                    (buffer-string)))
            (should-not (string-match-p "  SERVER Merge & Push  "
                                        (buffer-string)))))
      (when (buffer-live-p view) (kill-buffer view))
      (when (buffer-live-p source) (kill-buffer source)))))

(ert-deftest test-assist-web-git-denial-terminalizes-post-merge-refresh ()
  "An async access denial clears the refresh slot and reports interruption."
  (let ((source (generate-new-buffer " *assist-git-denied-refresh-source*"))
        (view (generate-new-buffer " *assist-git-denied-refresh-view*")))
    (unwind-protect
        (progn
          (with-current-buffer view (special-mode))
          (with-current-buffer source
            (setq-local emacsos-assist-web-git--post-merge-view view
                        emacsos-assist-web--denied t)
            (emacsos-assist-web-git--invalidate "access denied")
            (should-not emacsos-assist-web-git--post-merge-view)
            (setq emacsos-assist-web--denied nil
                  emacsos-assist-web-git--metadata test-assist-web-git--metadata
                  emacsos-assist-web-git--post-merge-view view)
            (emacsos-assist-web-git--note
             '(:tid "thread-1" :repo-key "aaaaaaaaaaaaaaaaaaaa" :status "ready"))
            (should-not emacsos-assist-web-git--post-merge-view))
          (with-current-buffer view
            (should (string-match-p "refresh interrupted" (buffer-string)))))
      (when (buffer-live-p view) (kill-buffer view))
      (when (buffer-live-p source) (kill-buffer source)))))

(ert-deftest test-assist-web-git-canonical-thread-keys-preserve-file-opener ()
  (with-temp-buffer
      (emacsos-assist-web-mode)
      ;; Isolate the fallback contract from an optional composed file opener.
      (use-local-map (copy-keymap (current-local-map)))
      (define-key (current-local-map) (kbd "C-x C-f") nil)
      (setq-local emacsos-assist-web-git--fallback-file-opener nil)
      (setq-local emacsos-assist-web--thread-id (make-string 32 ?a))
      (emacsos-assist-web-git--sync-keys)
      (should-not (lookup-key emacsos-assist-web-git-thread-mode-map
                              (kbd "C-c d")))
      (should-not (eq (key-binding (kbd "C-c d")) #'emacsos-assist-web-git-diff))
      (should (eq (key-binding (kbd "C-c g")) #'emacsos-assist-web-git-refresh))
      (should (eq (key-binding (kbd "C-x C-f")) #'emacsos-assist-web-git-find-file))
      (setq-local emacsos-assist-web--thread-id nil)
      (emacsos-assist-web-git--sync-keys)
      (should (eq (key-binding (kbd "C-x C-f")) #'find-file))
      (should-not emacsos-assist-web-git-thread-mode)))

(ert-deftest test-assist-web-git-draft-keeps-ordinary-file-opener ()
  (with-temp-buffer
    (emacsos-assist-web-mode)
    (use-local-map (copy-keymap (current-local-map)))
    (define-key (current-local-map) (kbd "C-x C-f") nil)
    (emacsos-assist-web-git--sync-keys)
    (should (eq (key-binding (kbd "C-x C-f")) #'find-file))
    (should-not emacsos-assist-web-git-thread-mode)))

(ert-deftest test-assist-web-git-composed-file-opener-takes-priority ()
  (with-temp-buffer
          (emacsos-assist-web-mode)
          (define-key (current-local-map) (kbd "C-x C-f")
                      #'emacsos-assist-web-find-file)
          (setq-local emacsos-assist-web--thread-id (make-string 32 ?a))
          (emacsos-assist-web-git--sync-keys)
          (should (eq (key-binding (kbd "C-x C-f")) #'emacsos-assist-web-find-file))
          (should-not (eq (key-binding (kbd "C-c d"))
                          #'emacsos-assist-web-git-diff))))

(ert-deftest test-assist-web-git-later-composed-opener-survives-id-loss ()
  (with-temp-buffer
    (emacsos-assist-web-mode)
    (setq-local emacsos-assist-web--thread-id (make-string 32 ?a))
    (emacsos-assist-web-git--sync-keys)
    (define-key (current-local-map) (kbd "C-x C-f")
                #'emacsos-assist-web-find-file)
    (setq-local emacsos-assist-web--thread-id nil)
    (emacsos-assist-web-git--sync-keys)
    (should (eq (key-binding (kbd "C-x C-f")) #'emacsos-assist-web-find-file))))

(ert-deftest test-assist-web-git-directory-is-a-query-not-a-sync ()
  (let* ((root (make-temp-file "assist-web-git-" t))
         (emacsos-assist-web-git-workspace-directory root)
         (thread (generate-new-buffer " *assist-git-directory*")))
    (unwind-protect
        (with-current-buffer thread
          (setq emacsos-assist-web-git--metadata test-assist-web-git--metadata)
          (let ((path (emacsos-assist-web-git--checkout-path
                       emacsos-assist-web-git--metadata)))
            (should-not (emacsos-assist-web-git-local-directory))
            (should-not (file-exists-p path))
            (make-directory (expand-file-name ".git" path) t)
            (should (equal (emacsos-assist-web-git-local-directory)
                           (file-name-as-directory path)))))
      (kill-buffer thread)
      (delete-directory root t))))

(ert-deftest test-assist-web-git-refresh-sends-only-selected-ref ()
  (with-temp-buffer
    (setq emacsos-assist-web-git--metadata test-assist-web-git--metadata)
    (let (selected manual)
      (cl-letf (((symbol-function 'emacsos-assist-web-git--enqueue)
                 (lambda (metadata &optional explicit)
                   (setq selected metadata manual explicit))))
        (emacsos-assist-web-git-refresh)
        (should (equal (plist-get selected :branch) "assist/thread"))
        (should manual)))))

(ert-deftest test-assist-web-git-diff-uses-actual-local-status ()
  (with-temp-buffer
    (let ((emacsos-assist-web-git--result '((dirty . nil)))
          (live-status "?? draft.txt")
          (status nil) (range nil))
      (cl-letf (((symbol-function 'emacsos-assist-web-git-local-directory)
                 (lambda () "/tmp/checkout/"))
                ((symbol-function 'magit-status-setup-buffer)
                 (lambda (directory) (setq status directory)))
                ((symbol-function 'magit-diff-range)
                 (lambda (revision) (setq range revision)))
                ((symbol-function 'process-file)
                 (lambda (&rest _)
                   (when live-status (insert live-status))
                   0))
                ((symbol-function 'require) (lambda (&rest _) t)))
        (emacsos-assist-web-git-diff)
        (should (equal status "/tmp/checkout/"))
        (should-not range)
        (setq emacsos-assist-web-git--result '((dirty . t))
              live-status nil status nil)
        (emacsos-assist-web-git-diff)
        (should (equal range "refs/remotes/origin/main...HEAD"))
        (should-not status)))))

(ert-deftest test-assist-web-git-diff-refuses-unknown-local-status ()
  (with-temp-buffer
    (cl-letf (((symbol-function 'emacsos-assist-web-git-local-directory)
               (lambda () "/tmp/checkout/"))
              ((symbol-function 'process-file) (lambda (&rest _) 1)))
      (should-error (emacsos-assist-web-git-diff) :type 'user-error))))

(ert-deftest test-assist-web-git-legacy-cache-setting-still-selects-request-root ()
  (with-temp-buffer
    (let ((emacsos-assist-web-git-cache-directory "/tmp/custom-legacy")
          request)
      (cl-letf (((symbol-function 'executable-find) (lambda (_) "/tools/python3"))
                ((symbol-function 'make-process) (lambda (&rest _) 'test-process))
                ((symbol-function 'process-send-string)
                 (lambda (_process payload) (setq request (json-parse-string payload))))
                ((symbol-function 'process-send-eof) #'ignore))
        (emacsos-assist-web-git--enqueue test-assist-web-git--metadata)
        (should (equal (gethash "legacy_root" request) "/tmp/custom-legacy"))))))

(ert-deftest test-assist-web-git-migration-sees-directory-and-symlink-buffers ()
  (let* ((root (make-temp-file "assist-web-git-buffer-" t))
         (checkout (expand-file-name "checkouts/old" root))
         (alias (expand-file-name "alias" root))
         (view (generate-new-buffer " *assist-git-magit-view*")))
    (unwind-protect
        (progn
          (make-directory checkout t)
          (make-symbolic-link checkout alias)
          (with-current-buffer view
            (setq default-directory (file-name-as-directory alias)))
          (should (emacsos-assist-web-git--open-checkout-buffer-p
                   (list (expand-file-name "checkouts" root)))))
      (kill-buffer view)
      (delete-directory root t))))

(ert-deftest test-assist-web-git-migration-ignores-caller-and-remote-buffer ()
  (let* ((root (make-temp-file "assist-web-git-buffer-" t))
         (remote (generate-new-buffer " *assist-git-remote-view*")))
    (unwind-protect
        (with-temp-buffer
          (setq default-directory (file-name-as-directory root))
          (with-current-buffer remote
            (setq default-directory "/ssh:example.test:/home/user/"))
          (should-not (emacsos-assist-web-git--open-checkout-buffer-p (list root))))
      (kill-buffer remote)
      (delete-directory root t))))

(ert-deftest test-assist-web-git-stale-helper-cannot-select-another-thread ()
  (with-temp-buffer
    (let ((old test-assist-web-git--metadata)
          (emacsos-assist-web-git--metadata
           '(:tid "thread-2" :repo-key "aaaaaaaaaaaaaaaaaaaa"
             :branch "assist/thread")))
      (emacsos-assist-web-git--receive
       (current-buffer) old 0
       "{\"ok\":true,\"checkout_path\":\"/tmp/other\"}" 0 nil)
      (should-not emacsos-assist-web-git--result)
      (should-not emacsos-assist-web-git--unavailable))))

(ert-deftest test-assist-web-git-bound-legacy-receipt-keeps-old-workspace ()
  (let* ((root (make-temp-file "assist-git-legacy-" t))
         (old (expand-file-name "life/old-thread" root))
         (emacsos-assist-web-git-workspace-directory root))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" old) t)
          (with-temp-buffer
            (setq emacsos-assist-web-git--metadata test-assist-web-git--metadata)
            (emacsos-assist-web-git--receive
             (current-buffer) test-assist-web-git--metadata 0
             (json-serialize `((ok . t) (legacy . t) (checkout_path . ,old))) 0 t)
            (should (equal (emacsos-assist-web-git-local-directory)
                           (file-name-as-directory old)))
            (should-not emacsos-assist-web-git--unavailable)))
      (delete-directory root t))))

(ert-deftest test-assist-web-git-legacy-receipt-outside-selected-roots-is-rejected ()
  (let* ((root (make-temp-file "assist-git-selected-" t))
         (outside (make-temp-file "assist-git-outside-" t))
         (emacsos-assist-web-git-workspace-directory root))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" outside))
          (with-temp-buffer
            (setq emacsos-assist-web-git--metadata test-assist-web-git--metadata)
            (emacsos-assist-web-git--receive
             (current-buffer) test-assist-web-git--metadata 0
             (json-serialize `((ok . t) (legacy . t) (checkout_path . ,outside))) 0 t)
            (should-not emacsos-assist-web-git--result)
            (should (equal emacsos-assist-web-git--unavailable
                           "checkout update unavailable; local work preserved"))))
      (delete-directory root t)
      (delete-directory outside t))))

(ert-deftest test-assist-web-git-manual-refusal-shows-bounded-reason ()
  (with-temp-buffer
    (setq emacsos-assist-web-git--metadata test-assist-web-git--metadata)
    (emacsos-assist-web-git--receive
     (current-buffer) test-assist-web-git--metadata 0
     "{\"ok\":false,\"error\":\"Bound legacy checkout is missing\"}" 0 t)
    (should (equal emacsos-assist-web-git--unavailable
                   "Bound legacy checkout is missing"))
    (should-not emacsos-assist-web-git--result)))

(ert-deftest test-assist-web-git-stale-epoch-cannot-clear-new-request ()
  (with-temp-buffer
    (setq emacsos-assist-web-git--metadata test-assist-web-git--metadata
          emacsos-assist-web-git--epoch 2
          emacsos-assist-web-git--process 'new-request)
    (emacsos-assist-web-git--receive
     (current-buffer) test-assist-web-git--metadata 1
     "{\"ok\":true}" 0 nil)
    (should (eq emacsos-assist-web-git--process 'new-request))
    (should-not emacsos-assist-web-git--result)))

(ert-deftest test-assist-web-git-denial-cancels-request-and-stale-receipt ()
  (with-temp-buffer
    (let ((emacsos-assist-web-git--metadata test-assist-web-git--metadata)
          (emacsos-assist-web-git--epoch 2)
          (emacsos-assist-web-git--process 'old-request)
          (emacsos-assist-web--denied t)
          cancelled)
      (cl-letf (((symbol-function 'process-live-p) (lambda (_) t))
                ((symbol-function 'signal-process)
                 (lambda (process signal)
                   (should (eq signal 'SIGTERM))
                   (setq cancelled process))))
        (emacsos-assist-web-git--invalidate "authentication denied"))
      (should (eq cancelled 'old-request))
      (should (eq emacsos-assist-web-git--process 'old-request))
      (should (= emacsos-assist-web-git--epoch 3))
      (emacsos-assist-web-git--receive
       (current-buffer) test-assist-web-git--metadata 2
       "{\"ok\":true}" 0 nil)
      (should (equal emacsos-assist-web-git--unavailable "authentication denied"))
      (should-not emacsos-assist-web-git--result))))

(ert-deftest test-assist-web-git-changed-thread-waits-for-old-helper-exit ()
  (with-temp-buffer
    (let ((emacsos-assist-web-git--metadata test-assist-web-git--metadata)
          (emacsos-assist-web-git--process 'old-request)
          (emacsos-assist-web--denied nil)
          (next '(:tid "thread-2" :repo-key "aaaaaaaaaaaaaaaaaaaa"
                   :branch "assist/thread-2"))
          stopped resumed)
      (cl-letf (((symbol-function 'process-live-p)
                 (lambda (process) (eq process 'old-request)))
                ((symbol-function 'signal-process)
                 (lambda (process signal)
                   (setq stopped (list process signal))))
                ((symbol-function 'emacsos-assist-web-git--enqueue)
                 (lambda (metadata &rest _) (setq resumed metadata))))
        (should (emacsos-assist-web-git--note next))
        (should (equal stopped '(old-request SIGTERM)))
        (should (eq emacsos-assist-web-git--process 'old-request))
        (emacsos-assist-web-git--receive
         (current-buffer) test-assist-web-git--metadata 0 "" 143 nil nil 'old-request)
        (should-not emacsos-assist-web-git--process)
        (should (equal resumed next))
        (should-not emacsos-assist-web-git--result)))))

(ert-deftest test-assist-web-git-denial-refuses-manual-refresh ()
  (with-temp-buffer
    (let ((emacsos-assist-web--denied t)
          (emacsos-assist-web-git--metadata test-assist-web-git--metadata))
      (should-error (emacsos-assist-web-git-refresh) :type 'user-error)
      (should-not emacsos-assist-web-git--process))))

(ert-deftest test-assist-web-git-server-hold-survives-helper-receipt ()
  (with-temp-buffer
    (let* ((emacsos-assist-web--denied nil)
           (metadata (append test-assist-web-git--metadata
                             '(:sync-error "Server Git needs reconciliation")))
           (emacsos-assist-web-git--metadata metadata)
           (emacsos-assist-web-git--epoch 1)
           (emacsos-assist-web-git-workspace-directory "/tmp"))
      (emacsos-assist-web-git--receive
       (current-buffer) metadata 1
       (json-serialize `((ok . t)
                         (checkout_path . ,(emacsos-assist-web-git--checkout-path metadata))))
       0 nil)
      (should (equal emacsos-assist-web-git--unavailable
                     "Server Git needs reconciliation")))))

(ert-deftest test-assist-web-git-first-open-and-success-fetch-once-each ()
  (with-temp-buffer
    (let ((snapshot '((thread . ((id . "thread-1") (status . "ready")
                                  (workspace . ((repo_key . "aaaaaaaaaaaaaaaaaaaa")
                                                (branch . "assist/thread")))))))
          (emacsos-assist-web--denied nil)
          (fetches 0))
      (cl-letf (((symbol-function 'emacsos-assist-web--canonical-authorized) #'ignore)
                ((symbol-function 'emacsos-assist-web-git--enqueue)
                 (lambda (_metadata manual) (should manual) (cl-incf fetches))))
        (emacsos-assist-web-git--note-snapshot snapshot)
        (emacsos-assist-web-git--note-snapshot snapshot)
        (emacsos-assist-web-git--note-snapshot snapshot "run-1")
        (should (= fetches 2))))))

(ert-deftest test-assist-web-git-reauthorization-retries-once-after-denial ()
  (with-temp-buffer
    (let ((snapshot '((thread . ((id . "thread-1") (status . "ready")
                                  (workspace . ((repo_key . "aaaaaaaaaaaaaaaaaaaa")
                                                (branch . "assist/thread")))))))
          (emacsos-assist-web--denied nil)
          (fetches 0))
      (cl-letf (((symbol-function 'emacsos-assist-web--canonical-authorized) #'ignore)
                ((symbol-function 'emacsos-assist-web-git--enqueue)
                 (lambda (_metadata manual) (should manual) (cl-incf fetches))))
        (emacsos-assist-web-git--note-snapshot snapshot)
        (setq emacsos-assist-web--denied t)
        (emacsos-assist-web-git--invalidate "authentication denied")
        (setq emacsos-assist-web--denied nil)
        (emacsos-assist-web-git--note-snapshot snapshot)
        (emacsos-assist-web-git--note-snapshot snapshot)
        (should (= fetches 2))))))

(provide 'test-assist-web-git)
;;; test-assist-web-git.el ends here

(ert-deftest test-assist-web-git-status-pending-approvals-open-existing-list ()
  "Status exposes pending independent approvals before Git facts on both clients."
  (dolist (pending '(("ready" 2) ("awaiting_approval" nil)))
      (let ((source (generate-new-buffer " *status-approval-source*"))
            (view (generate-new-buffer " *status-approval-view*"))
            (emacsos-assist-web--thread-safety (make-hash-table :test 'equal))
            requests)
        (unwind-protect
            (progn
              (with-current-buffer source
                (emacsos-assist-web-mode)
                (setq-local emacsos-assist-web--thread-id "thread-1"
                            emacsos-assist-web-git--metadata test-assist-web-git--metadata
                            emacsos-assist-web--snapshot
                            `((thread . ((id . "thread-1") (status . ,(car pending))
                                         (approval_count . ,(cadr pending))))))
                (insert "unsent Status draft"))
              (with-current-buffer view
                (special-mode)
                (setq-local emacsos-assist-web-git--status-source source
                            emacsos-assist-web-git--status-identity
                            '("thread-1" . "aaaaaaaaaaaaaaaaaaaa"))
                (emacsos-assist-web-git--status-render)
                (goto-char (point-min))
                (should (looking-at "Pending approvals"))
                (let ((button (button-at (point))))
                  (should button)
                  (should (memq 'bold (button-get button 'face)))
                  (cl-letf (((symbol-function 'emacsos-assist-web--request)
                             (lambda (method path body callback &rest _)
                               (push (list method path body (current-buffer)) requests)
                               (funcall callback
                                        '((thread_id . "thread-1")
                                          (proposals .
                                           (((kind . "egress") (token . "0123456789abcdef")
                                             (state . "pending") (host . "docs.example.test")
                                             (port . 443) (task . "Read documentation")
                                             (main_task . "Read documentation") (lifetime . "thread")
                                             (decisions . ("hour" "always" "decline")))
                                            ((kind . "geo_download") (token . "fedcba9876543210")
                                             (state . "pending") (slug . "test/region")
                                             (display_name . "Test region") (size_bytes . 1200)
                                             (warning . "Rebuild required")
                                             (decisions . ("approve" "reject")))))) nil))))
                    (button-activate button))))
              (should (equal requests
                             (list (list "GET" "threads/thread-1/approvals" nil source))))
              (with-current-buffer "*assist Approval thread-1*"
                (should (derived-mode-p 'emacsos-assist-web-approval-mode))
                (should (eq emacsos-assist-web--approval-source source))
                (should-not emacsos-assist-web--approval)
                (should (string-match-p "Approvals and results" (buffer-string)))
                (should (string-match-p "egress: docs.example.test" (buffer-string)))
                (should (string-match-p "geo_download: Test region" (buffer-string))))
              (with-current-buffer source
                (should (equal (buffer-string) "unsent Status draft")))
              (with-current-buffer source
                (setq emacsos-assist-web--snapshot
                      '((thread . ((id . "thread-1") (status . "ready")
                                   (approval_count . 0) (approval_results . t))))))
              (with-current-buffer view
                (emacsos-assist-web-git--status-render)
                (should-not (string-match-p "Pending approvals" (buffer-string)))
                (should (string-prefix-p "No live browser control offer" (buffer-string)))
                (should (string-match-p "Assist Git status" (buffer-string)))))
          (when-let ((preview (get-buffer "*assist Approval thread-1*")))
            (kill-buffer preview))
          (kill-buffer view)
          (kill-buffer source)))))

(ert-deftest test-assist-web-git-status-approval-link-rechecks-original-source ()
  "An old Status notice cannot issue a review read after source authority changes."
  (dolist (change '(denied thread repository killed))
    (let ((source (generate-new-buffer " *status-approval-old-source*"))
          (view (generate-new-buffer " *status-approval-old-view*"))
          requested)
      (unwind-protect
          (progn
            (with-current-buffer source
              (setq-local emacsos-assist-web--thread-id "thread-1"
                          emacsos-assist-web-git--metadata
                          (copy-tree test-assist-web-git--metadata)
                          emacsos-assist-web--snapshot
                          '((thread . ((id . "thread-1") (status . "ready")
                                       (approval_count . 1))))))
            (with-current-buffer view
              (special-mode)
              (setq-local emacsos-assist-web-git--status-source source
                          emacsos-assist-web-git--status-identity
                          '("thread-1" . "aaaaaaaaaaaaaaaaaaaa"))
              (emacsos-assist-web-git--status-render)
              (let ((button (button-at (point-min))))
                (should button)
                (if (eq change 'killed)
                    (kill-buffer source)
                  (with-current-buffer source
                    (pcase change
                      ('denied (setq emacsos-assist-web--denied t))
                      ('thread (setq emacsos-assist-web--thread-id "another-thread"))
                      ('repository
                       (setq emacsos-assist-web-git--metadata '(:repo-key "other"))))))
                (cl-letf (((symbol-function 'emacsos-assist-web--request)
                           (lambda (&rest _) (setq requested t))))
                  (should-error (button-activate button) :type 'user-error))
                (should-not requested)
                (emacsos-assist-web-git--status-render)
                (should-not (string-match-p "Pending approvals" (buffer-string))))))
        (kill-buffer view)
        (when (buffer-live-p source) (kill-buffer source))))))
