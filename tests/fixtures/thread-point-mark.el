;;; thread-point-mark.el --- Synthetic virtual-phone UI setup -*- lexical-binding: t; -*-

;; Load only in a disposable virtual-phone guest.  It replaces HTTP with
;; synthetic responses; it does not exercise the real Assist service.
(require 'assist-web)
(require 'os)
(require 'org)

(defvar emacsos-navigation-fixture-delay 1
  "Seconds before each synthetic HTTP response.")
(defvar emacsos-navigation-fixture-changed nil
  "Whether the next snapshot includes inserted history and a new answer.")

(defun emacsos-navigation-fixture--snapshot ()
  "Return a long synthetic thread for ordinary UI navigation."
  `((thread . ((id . "navigation-fixture") (description . "Navigation fixture")
               (status . "ready") (workspace . ((repo_label . "Synthetic")))))
    (messages . ,(append
                  (when emacsos-navigation-fixture-changed
                    '(((id . "earlier") (role . "user") (text . "Inserted earlier history")
                       (state . "final"))))
                  `(((id . "reading") (role . "assistant")
                     (text . ,(mapconcat (lambda (n) (format "Reading line %02d" n))
                                        (number-sequence 1 50) "\n"))
                     (state . "final"))
                    ((id . "last") (role . "assistant")
                     (text . "LAST ORIGINAL MESSAGE\nLatest answer for initial entry.")
                     (state . "final")))
                  (when emacsos-navigation-fixture-changed
                    '(((id . "new") (role . "assistant") (text . "NEW MESSAGE AFTER REFRESH")
                       (state . "final"))))))))

(defun emacsos-navigation-fixture--request (method path _payload callback &rest _)
  "Serve METHOD and PATH synthetically to CALLBACK after a delay."
  (run-at-time
   emacsos-navigation-fixture-delay nil
   (lambda ()
     (cond
      ((and (equal method "GET") (equal path "threads/navigation-fixture"))
       (funcall callback (emacsos-navigation-fixture--snapshot) nil))
      ((and (equal method "GET") (equal path "threads"))
       (let ((thread (make-hash-table :test #'equal))
             (catalog (make-hash-table :test #'equal)))
         (dolist (entry '(("id" . "navigation-fixture")
                          ("description" . "Navigation fixture")
                          ("search_description" . "Navigation fixture")
                          ("repo_label" . "Synthetic") ("status" . "ready")))
           (puthash (car entry) (cdr entry) thread))
         (puthash "threads" (vector thread) catalog)
         (puthash "repositories" [] catalog)
         (puthash "harnesses" [] catalog)
         (funcall callback catalog nil)))
      (t (funcall callback nil "Synthetic UI fixture has no such request"))))))

(defun emacsos-navigation-fixture-advance ()
  "Insert synthetic history and a new answer for the next snapshot."
  (interactive)
  (setq emacsos-navigation-fixture-changed t)
  (message "Synthetic next snapshot advanced"))

(defun emacsos-navigation-fixture-setup (&optional cached)
  "Prepare a fresh synthetic thread, initially CACHED with a prefix argument."
  (interactive "P")
  (when-let ((buffer (emacsos-assist-web--thread-buffer "navigation-fixture")))
    (kill-buffer buffer))
  (setq emacsos-assist-web-cache-directory (make-temp-file "navigation-ui-" t)
        emacsos-navigation-fixture-delay 1
        emacsos-navigation-fixture-changed nil
        emacsos-assist-web--catalog
        '((threads . (((id . "navigation-fixture") (description . "Navigation fixture")
                       (search_description . "Navigation fixture")
                       (repo_label . "Synthetic") (status . "ready"))))
          (repositories . nil) (harnesses . nil))
        emacsos-assist-web--catalog-state 'current)
  (advice-add 'emacsos-assist-web--request :override #'emacsos-navigation-fixture--request)
  (when cached
    (emacsos-assist-web--try-write-cache
     (emacsos-assist-web--snapshot-cache-name "navigation-fixture")
     (emacsos-navigation-fixture--snapshot)))
  (with-current-buffer (get-buffer-create "*Mark fixture*")
    (erase-buffer)
    (org-mode)
    (insert "* Tap heading\nBody stays visible while selecting.\n\n- [ ] Tap checkbox\n\nPlain text for the mark anchor.\n\n[[https://example.invalid][Tap link]]\n\n")
    (insert-text-button "Tap action" 'action
                        (lambda (_) (message "ACTION ACTIVATED")))
    (insert "\n")
    (goto-char (point-min)))
  (message "Synthetic fixture ready; open Assist threads or *Mark fixture*"))
