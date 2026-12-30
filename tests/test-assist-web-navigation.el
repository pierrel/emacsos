;;; test-assist-web-navigation.el --- Thread entry and return -*- lexical-binding: t; -*-
(require 'ert)
(require 'assist-web)

(defun test-navigation--snapshot (&optional changed)
  "Return a synthetic thread, with inserted history when CHANGED."
  `((thread . ((id . "navigation-thread") (description . "Navigation")
               (status . "ready") (repo_label . "Synthetic") (workspace . ((repo_label . "Synthetic")))))
    (messages . ,(append
                  (when changed
                    '(((id . "before") (role . "user") (text . "Earlier history")
                       (state . "final"))))
                  `(((id . "older") (role . "assistant")
                     (text . ,(mapconcat (lambda (n) (format "reading line %d" n))
                                        (number-sequence 1 60) "\n"))
                     (state . "final"))
                    ((id . "latest") (role . "assistant") (text . "Latest answer")
                     (state . "final")))
                  (when changed
                    '(((id . "new") (role . "assistant") (text . "New answer")
                       (state . "final"))))))))

(defmacro test-navigation--with-open (cached &rest body)
  "Run BODY through real thread opening with CACHED history and queued HTTP."
  (declare (indent 1))
  `(let ((emacsos-assist-web-cache-directory (make-temp-file "navigation-" t))
         (emacsos-assist-web--thread-safety (make-hash-table :test #'equal))
         (emacsos-assist-web--requests nil)
         (emacsos--assist-active-surface nil)
         (callbacks nil)
         (cached ,cached)
         buffer)
     (unwind-protect
         (save-window-excursion
           (cl-letf (((symbol-function 'emacsos-assist-web--read-cache)
                      (lambda (name)
                        (and cached (string-prefix-p "threads/" name)
                             (if (eq cached 'invalid) '((invalid . t))
                               (test-navigation--snapshot)))))
                     ((symbol-function 'emacsos-assist-web--request)
                      (lambda (method path _payload callback &rest _)
                        (should (equal method "GET"))
                        (should (equal path "threads/navigation-thread"))
                        (setq callbacks (append callbacks (list callback)))))
                     ((symbol-function 'emacsos-assist-web--try-write-cache)
                      (lambda (&rest _) t))
                     ((symbol-function 'emacsos-assist-web--save-draft)
                      (lambda (&rest _) t))
                     ((symbol-function 'emacsos-assist-web--start-thread-observation) #'ignore)
                     ((symbol-function 'emacsos-assist-web-git--gate-reason)
                      (lambda (&rest _) "synthetic checkout"))
                     ((symbol-function 'emacsos-assist-web--git-note-safely) #'ignore)
                     ((symbol-function 'emacsos-assist-web--ack-rendered-thread) #'ignore))
             (emacsos-assist-web--show-thread
              (alist-get 'thread (test-navigation--snapshot)))
             (set-buffer (window-buffer))
             (setq buffer (current-buffer))
             ,@body))
       (when-let ((owned (or buffer (emacsos-assist-web--thread-buffer "navigation-thread"))))
         (kill-buffer owned))
       (delete-directory emacsos-assist-web-cache-directory t))))

(ert-deftest test-navigation-first-open-selects-latest-cached-and-async-message ()
  (dolist (cache '(nil t invalid))
    (test-navigation--with-open cache
      (when (eq cache t)
        (should (equal (get-text-property (point) 'emacsos-assist-web-message-id)
                       "latest"))
        (should (equal (get-text-property (window-start) 'emacsos-assist-web-message-id)
                       "latest")))
      (funcall (pop callbacks) (test-navigation--snapshot t) nil)
      (should (equal (get-text-property (point) 'emacsos-assist-web-message-id)
                     "new"))
      (should (= (window-point) (point)))
      (should (equal (get-text-property (window-start) 'emacsos-assist-web-message-id)
                     "new")))))

(ert-deftest test-navigation-return-after-hidden-refresh-retains-reading-view ()
  (test-navigation--with-open nil
    (funcall (pop callbacks) (test-navigation--snapshot) nil)
    (goto-char (point-max))
    (insert "Unsent draft")
    (goto-char (point-min))
    (search-forward "reading line 20")
    (set-window-start (selected-window) (match-beginning 0) t)
    (search-forward "reading line 25")
    (goto-char (match-beginning 0))
    (push-mark (- (point) 10) t t)
    (emacsos-assist-web-refresh-thread)
    (switch-to-buffer (get-buffer-create " *navigation elsewhere*"))
    (unwind-protect
        (progn
          (funcall (pop callbacks) (test-navigation--snapshot t) nil)
          (emacsos-assist-web--show-thread
           (alist-get 'thread (test-navigation--snapshot)))
          (set-buffer (window-buffer))
          (should (looking-at "reading line 25"))
          (should (equal (buffer-substring-no-properties
                          (window-start) (+ (window-start) 15))
                         "reading line 20"))
          (should mark-active)
          (should (= (mark) (- (point) 10)))
          (should (equal (emacsos-assist-web--input) "Unsent draft")))
      (kill-buffer " *navigation elsewhere*"))))

(ert-deftest test-navigation-delayed-first-response-preserves-user-movement ()
  (test-navigation--with-open nil
    (goto-char (point-min))
    (funcall (pop callbacks) (test-navigation--snapshot) nil)
    (should (= (point) (point-min)))))

(ert-deftest test-navigation-refresh-keeps-explicit-touch-mark-ownership ()
  (skip-unless (fboundp 'emacsos-gesture-mode))
  (test-navigation--with-open nil
    (emacsos-gesture-mode 1)
    (unwind-protect
        (progn
          (funcall (pop callbacks) (test-navigation--snapshot) nil)
          (goto-char (point-min))
          (search-forward "reading line 25")
          (execute-kbd-macro (kbd "C-SPC"))
          (let ((anchor (emacsos-assist-web--anchor-at (mark))))
            (emacsos-assist-web-refresh-thread)
            (funcall (pop callbacks) (test-navigation--snapshot t) nil)
            (should emacsos-gesture--explicit-mark)
            (let ((target (- (point) 10)))
              (execute-kbd-macro
               (emacsos-test-gesture-translate
                (emacsos-test-gesture-position target)
                (emacsos-test-gesture-position target)))
              (should (= (point) target))
              (should mark-active)
              (should (= (mark) (emacsos-assist-web--resolve-anchor anchor))))))
      (emacsos-gesture-mode -1))))

(ert-deftest test-navigation-cached-response-retains-user-reading-and-input ()
  (dolist (observer '(nil t))
   (dolist (action (if observer '(reading selection typing)
                    '(reading selection typing return return-before-response)))
    (test-navigation--with-open t
      (when observer
        (emacsos-assist-web--observe-thread buffer)
        ;; The observer supersedes the initial refresh while the user acts.
        (pop callbacks))
      (pcase action
        ('typing
         (goto-char (point-max))
         (execute-kbd-macro "typed input"))
        (_
         (goto-char (point-min))
         (search-forward "reading line 25")
         (goto-char (match-beginning 0))
         (set-window-start (selected-window) (line-beginning-position) t)
         (execute-kbd-macro (kbd "C-f"))
         (when (eq action 'selection)
           (execute-kbd-macro (kbd "C-SPC C-f")))))
      (let ((anchor (emacsos-assist-web--anchor-at (point)))
            (view (emacsos-assist-web--anchor-at (window-start)))
            (selection mark-active)
            (mark-anchor (and (mark t) (emacsos-assist-web--anchor-at (mark t)))))
        (when (memq action '(return return-before-response))
          (local-set-key [f9] (lambda () (interactive) (switch-to-buffer "*scratch*")))
          (execute-kbd-macro [f9]))
        (when (eq action 'return-before-response)
          (emacsos-assist-web--show-thread (alist-get 'thread (test-navigation--snapshot)))
          (set-buffer (window-buffer)))
        (funcall (pop callbacks) (test-navigation--snapshot t) nil)
        (when (eq action 'return-before-response)
          ;; Reopening starts a newer refresh; the first callback is stale.
          (funcall (pop callbacks) (test-navigation--snapshot t) nil))
        (when (eq action 'return)
          (emacsos-assist-web--show-thread (alist-get 'thread (test-navigation--snapshot)))
          (set-buffer (window-buffer)))
        (should (= (point) (emacsos-assist-web--resolve-anchor anchor)))
        (should (= (window-start) (emacsos-assist-web--resolve-anchor view)))
        (should (eq mark-active selection))
        (when mark-anchor
          (should (= (mark) (emacsos-assist-web--resolve-anchor mark-anchor)))))))))

(ert-deftest test-navigation-cached-observation-follows-new-message ()
  (test-navigation--with-open t
    (let ((initial (pop callbacks))
          (before (point)))
      (should (text-property-any (point-min) (point-max)
                                 'emacsos-assist-web-cached t))
      (emacsos-assist-web--observe-thread buffer)
      (should (= (length callbacks) 1))
      ;; The real observer removes the cached label before it calls render.
      (funcall (pop callbacks) (test-navigation--snapshot t) nil)
      (should-not (text-property-any (point-min) (point-max)
                                     'emacsos-assist-web-cached t))
      (should-not (= (point) before))
      (should (equal (get-text-property (point) 'emacsos-assist-web-message-id) "new"))
      (should (equal (get-text-property (window-start) 'emacsos-assist-web-message-id)
                     "new"))
      ;; A delayed response from the superseded initial request cannot revert it.
      (funcall initial (test-navigation--snapshot) nil)
      (should (equal (get-text-property (point) 'emacsos-assist-web-message-id) "new")))))
