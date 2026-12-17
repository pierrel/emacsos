;;; test-pinephone-openrc-init.el --- PinePhone OpenRC bootstrap tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(load-file (expand-file-name "../deploy/pinephone/openrc-init.el"
                             (file-name-directory load-file-name)))
(require 'os)

(defmacro emacsos-test-with-notification-calendar (&rest body)
  "Run BODY in native Calendar with only a synthetic notification journal."
  `(progn
     (require 'calendar)
     (require 'cal-move)
     (let* ((calendar-buffer " *notification-calendar*")
            (directory (make-temp-file "notification-calendar-" t))
            (emacsos-notifications-file (expand-file-name "state/notifications.jsonl" directory))
            (emacsos-notifications--unavailable nil)
            (emacsos-notifications--unread nil))
       (save-window-excursion
         (unwind-protect (progn ,@body)
           (advice-remove 'calendar-update-mode-line
                          #'emacsos-pinephone-calendar-notification-mode-line)
           (when (get-buffer calendar-buffer) (kill-buffer calendar-buffer))
           (delete-directory directory t))))))

(ert-deftest emacsos-openrc-notifications-calendar-keeps-dynamic-attention ()
  "Phone Calendar keeps notification attention through native month updates."
  (emacsos-test-with-notification-calendar
   (advice-add 'calendar-update-mode-line :after
               #'emacsos-pinephone-calendar-notification-mode-line)
   (calendar)
   (emacsos-notifications-record 'assist "Synthetic Calendar alert")
   (dotimes (_ 2)
     (calendar-scroll-left 1)
     (should (member '(:eval (emacsos-notifications-mode-line-string)) mode-line-format))
     (should (string-match-p "Notifications" (emacsos-notifications-mode-line-string))))
   (calendar-goto-today)
   (should (member '(:eval (emacsos-notifications-mode-line-string)) mode-line-format))
   (call-interactively (key-binding (kbd "C-c e n")))
   (should (equal (emacsos-notifications-mode-line-string) ""))
   (with-current-buffer calendar-buffer
     (should (member '(:eval (emacsos-notifications-mode-line-string)) mode-line-format)))
   ;; A native update invoked elsewhere must not give a keyboard pane a line.
   (with-temp-buffer
     (setq-local mode-line-format nil)
     (calendar-update-mode-line)
     (should-not mode-line-format))))

(ert-deftest emacsos-openrc-notifications-desktop-calendar-line-unchanged ()
  "Without the phone-only registration, desktop Calendar keeps its native line."
  (emacsos-test-with-notification-calendar
   (should-not (advice-member-p #'emacsos-pinephone-calendar-notification-mode-line
                               'calendar-update-mode-line))
   (calendar)
   (calendar-other-month 2 2024)
   (should (stringp mode-line-format))
   (dolist (month '("January" "February" "March"))
     (should (string-match-p month (buffer-string))))))

(defun emacsos-test-buffer-completion (phone input)
  "Inspect actual native switch-buffer completion for PHONE with typed INPUT."
  (require 'minibuffer)
  (let ((alpha (get-buffer-create "Phone-MRU-Alpha"))
        (zebra (get-buffer-create "Phone-MRU-zEBRA"))
        (read-buffer-completion-ignore-case nil)
        (completion-category-overrides nil)
        (completion-ignore-case nil)
        (completion-cycle-threshold nil)
        result)
    (save-window-excursion
      (unwind-protect
          (progn
            (when phone (emacsos-pinephone-buffer-completion-setup))
            (switch-to-buffer alpha)
            (switch-to-buffer zebra)
            (let ((completing-read-function
                   (lambda (_prompt table predicate &rest _args)
                     ;; The real read-buffer call supplies both this native table
                     ;; and its buffer-specific case folding to Tab completion.
                     (with-temp-buffer
                       (insert "Phone-MRU-")
                       (let ((minibuffer-completion-table table)
                             (minibuffer-completion-predicate predicate)
                             (completion-all-sorted-completions nil))
                         (let ((cycle (completion-all-sorted-completions
                                       (point-min) (point-max))))
                           (setcdr (last cycle) nil)
                           (setq result
                                 (list :cycle (mapcar #'substring-no-properties cycle)
                                       :cycle-threshold
                                       (completion--cycle-threshold
                                        (completion-metadata "Phone-MRU-" table predicate))
                                       :global-threshold completion-cycle-threshold)))
                         (minibuffer-completion-help (point-min) (point-max))
                         (with-current-buffer "*Completions*"
                           (setq result (plist-put result :display (buffer-string))))))
                     (let ((match (try-completion input table predicate)))
                       (setq result (plist-put result :match match))
                       ;; Return a real candidate even for the desktop's failed
                       ;; case-sensitive match, avoiding any interactive input.
                       (if (stringp match) match (buffer-name alpha))))))
              (call-interactively #'switch-to-buffer))
            (plist-put result :selected (buffer-name)))
        (kill-buffer alpha)
        (kill-buffer zebra)
        (when (get-buffer "*Completions*") (kill-buffer "*Completions*"))))))

(ert-deftest emacsos-openrc-completion-buffer-tab-preserves-mru ()
  "Native Tab display follows recent use on the phone, desktop stays alphabetical."
  (dolist (phone '(nil t))
    (let* ((result (emacsos-test-buffer-completion phone "Phone-MRU-zE"))
           (display (plist-get result :display))
           (alpha (string-match "Phone-MRU-Alpha" display))
           (zebra (string-match "Phone-MRU-zEBRA" display)))
      (should alpha) (should zebra)
      (should (eq (plist-get result :cycle-threshold) phone))
      (should-not (plist-get result :global-threshold))
      (if phone (should (< zebra alpha)) (should (< alpha zebra)))
      (should (equal (plist-get result :cycle)
                     '("Phone-MRU-zEBRA" "Phone-MRU-Alpha"))))))

(ert-deftest emacsos-openrc-completion-buffer-ignore-case-phone-only ()
  "Actual buffer input finds mixed-case names only with the phone setup enabled."
  (let ((phone (emacsos-test-buffer-completion t "phone-mru-ZeBrA"))
        (desktop (emacsos-test-buffer-completion nil "phone-mru-ZeBrA")))
    (should (equal (plist-get phone :match) "Phone-MRU-zEBRA"))
    (should (equal (plist-get phone :selected) "Phone-MRU-zEBRA"))
    (should-not (plist-get desktop :match))
    (should (equal (plist-get desktop :selected) "Phone-MRU-Alpha"))))

(defmacro emacsos-test-with-phone-calendar (&rest body)
  "Run BODY in a synthetic native phone Calendar, then restore desktop behavior."
  `(progn
     (require 'calendar)
     (require 'cal-move)
     (let ((calendar-buffer " *phone-calendar-test*"))
       (save-window-excursion
	 (unwind-protect
             (progn (emacsos-pinephone-calendar-setup) ,@body)
           (dolist (entry '((calendar-generate-window . emacsos-pinephone-calendar-window)
                            (calendar-date-is-visible-p . emacsos-pinephone-calendar-date-visible-p)
                            (calendar-forward-day . emacsos-pinephone-calendar-forward-day)
                            (calendar-end-of-month . emacsos-pinephone-calendar-end-of-month)))
             (advice-remove (car entry) (cdr entry)))
           (remove-hook 'calendar-mode-hook #'emacsos-pinephone-calendar-mode)
           (when (get-buffer calendar-buffer) (kill-buffer calendar-buffer)))))))

(ert-deftest emacsos-openrc-calendar-one-month-native-navigation ()
  "M-x calendar keeps native date selection, including leap and year rollover."
  (emacsos-test-with-phone-calendar
   (calendar)
   (should (eq major-mode 'calendar-mode))
   (should (equal (calendar-cursor-to-date) (calendar-current-date)))
   (should (<= (string-width header-line-format) 24))
   (let ((calendar-mark-holidays-flag nil))
     (dolist (date '((2 29 2024) (12 31 2024) (1 1 2025)))
       (calendar-goto-date date)
       (should (equal (calendar-cursor-to-date) date))
       (should (= (calendar-column-to-segment) 1))
       (should (equal (list displayed-month displayed-year)
                      (list (car date) (nth 2 date))))
       (save-excursion
         (goto-char (point-min))
         (while (not (eobp))
           (should (<= (current-column) 24))
           (end-of-line)
           (should (<= (current-column) 24))
           (forward-line 1))))
     (calendar-goto-date '(1 31 2024))
     (calendar-end-of-month 1)
     (should (equal (calendar-cursor-to-date) '(2 29 2024)))
     (calendar-goto-date '(1 15 2024))
     (calendar-end-of-month 2)
     (should (equal (calendar-cursor-to-date) '(2 29 2024)))
     ;; The blank before February's first day counts as the first forward step.
     (goto-char (point-min))
     (forward-line (1- calendar-first-date-row))
     (move-to-column (nth 1 (calendar-month-edges 1)))
     (should-not (calendar-cursor-to-date))
     (calendar-forward-day 1)
     (should (equal (calendar-cursor-to-date) '(2 1 2024)))
     (calendar-goto-date '(2 28 2024))
     (calendar-forward-day 1)
     (should (equal (calendar-cursor-to-date) '(2 29 2024)))
     (calendar-forward-day 1)
     (should (equal (calendar-cursor-to-date) '(3 1 2024)))
     (calendar-goto-date '(12 31 2024))
     (calendar-forward-day 1)
     (should (equal (calendar-cursor-to-date) '(1 1 2025)))
     (let ((last-nonmenu-event nil) (current-prefix-arg nil))
       (call-interactively
        (lookup-key (get-text-property 1 'keymap header-line-format)
                    [header-line mouse-1])))
     (should (equal (list displayed-month displayed-year) '(12 2024)))
     (let ((last-nonmenu-event nil) (current-prefix-arg nil))
       (call-interactively
        (lookup-key (get-text-property 17 'keymap header-line-format)
                    [header-line mouse-1])))
     (should (equal (list displayed-month displayed-year) '(1 2025)))
     (calendar-goto-today)
     (should (equal (calendar-cursor-to-date) (calendar-current-date))))))

(ert-deftest emacsos-openrc-calendar-fits-without-line-rounding ()
  "Phone Calendar fits exact pixels without changing the desktop resize option."
  (let ((window-resize-pixelwise nil)
        (native-fit (symbol-function 'fit-window-to-buffer))
        fitted)
    (emacsos-test-with-phone-calendar
     (cl-letf (((symbol-function 'fit-window-to-buffer)
                (lambda (&rest arguments)
                  (push window-resize-pixelwise fitted)
                  (apply native-fit arguments))))
       (calendar)
       (calendar-goto-date '(1 1 2027)))
     (should fitted)
     (should (cl-every #'identity fitted)))
    (should-not window-resize-pixelwise)))

(ert-deftest emacsos-openrc-calendar-today-hooks-match-visible-month ()
  "Native cleanup hooks see actual one-month visibility, including diary errors."
  (emacsos-test-with-phone-calendar
   (let ((calendar-mark-holidays-flag nil)
         (calendar-mark-diary-entries-flag nil)
         events)
     (let ((calendar-today-visible-hook
            (list (lambda () (push (list 'visible (calendar-cursor-to-date)) events))))
           (calendar-today-invisible-hook
            (list (lambda () (push (list 'invisible (calendar-cursor-to-date)) events)))))
       (cl-letf (((symbol-function 'calendar-current-date) (lambda (&rest _) '(11 25 2026))))
         (calendar)
         (setq events nil)
         (calendar-other-month 12 2026)
         (should (equal events '((invisible (12 1 2026)))))
         (calendar-goto-today)
         (should (equal (car events) '(visible (11 25 2026))))
         (setq events nil)
         (let ((calendar-mark-diary-entries-flag t))
           (cl-letf (((symbol-function 'diary-mark-entries)
                      (lambda () (error "Synthetic diary failure"))))
             (should-error (calendar-other-month 1 2027)
                           :type 'error)))
         (should (equal events '((invisible (1 1 2027))))))))))

(ert-deftest emacsos-openrc-calendar-preserves-hook-self-removal ()
  "One-shot today hooks remove themselves from the real native hook list."
  (emacsos-test-with-phone-calendar
   (let ((calendar-mark-holidays-flag nil)
         (calendar-today-visible-hook nil)
         calls once)
     (setq once (lambda ()
                  (setq calls (1+ (or calls 0)))
                  (remove-hook 'calendar-today-visible-hook once)))
     (add-hook 'calendar-today-visible-hook once)
     (calendar)
     (calendar-redraw)
     (should (= calls 1)))))

(ert-deftest emacsos-openrc-calendar-native-move-hooks-see-final-date-once ()
  "Zero-day and month-end movements preserve the native final-date hook contract."
  (emacsos-test-with-phone-calendar
   (calendar)
   (calendar-goto-date '(1 31 2024))
   (let (events)
     (let ((calendar-move-hook
            (list (lambda () (push (calendar-cursor-to-date) events)))))
       (calendar-forward-day 0)
       (should (equal events '((1 31 2024))))
       (setq events nil)
       (calendar-end-of-month 1)
       (should (equal events '((2 29 2024))))
       (setq events nil)
       (calendar-forward-day 1)
       (should (equal events '((3 1 2024))))))))

(ert-deftest emacsos-openrc-calendar-keeps-fixed-pitch-after-display-hooks ()
  "Phone Calendar stays fixed-width after major-mode and window typography."
  (emacsos-test-with-phone-calendar
   (let ((after-change-major-mode-hook
          (cons #'emacsos-pinephone-buffer-typography after-change-major-mode-hook)))
     (calendar)
     (should (eq buffer-face-mode-face 'fixed-pitch))
     (emacsos-pinephone-display-typography (selected-frame))
     (should (eq buffer-face-mode-face 'fixed-pitch)))))

(ert-deftest emacsos-openrc-calendar-desktop-stays-three-months ()
  "Loading the phone bootstrap in a desktop batch does not customize Calendar."
  (require 'calendar)
  (should-not (advice-member-p #'emacsos-pinephone-calendar-window 'calendar-generate-window))
  (with-temp-buffer
    (calendar-mode)
    (let ((inhibit-read-only t)) (calendar-generate 2 2024))
    (should (string-match-p "January" (buffer-string)))
    (should (string-match-p "February" (buffer-string)))
    (should (string-match-p "March" (buffer-string)))
    (should-not header-line-format)))

(ert-deftest emacsos-openrc-startup-retains-initialized-manual-chat ()
  "The documented manual buffer switch still reaches initialized chat after boot."
  (let ((emacsos--chat-buffer-name " *startup-manual-chat*")
        (emacsos-assist-web--thread-list-buffer-name " *startup-list-chat*")
        (emacsos-assist-web--catalog nil)
        (emacsos-assist-web--catalog-refreshing-p nil)
        (emacsos--chat-rollback-pending nil)
        (emacsos--target-window nil))
    (save-window-excursion
      (unwind-protect
          (cl-letf (((symbol-function 'emacsos-assist-web--request) #'ignore)
                    ((symbol-function 'emacsos--render-page) #'ignore))
            (emacsos-pinephone-initial-buffer)
            ;; C-x b creates an ordinary buffer if startup did not prepare chat.
            (switch-to-buffer emacsos--chat-buffer-name)
            (setq emacsos--target-window (selected-window))
            (emacsos--chat-show-top-buffer)
            (should (emacsos--chat-input-start (current-buffer)))
            (should (eq (local-key-binding (kbd "RET"))
                        #'emacsos-conversation-activate-or-newline)))
        (dolist (name (list emacsos--chat-buffer-name
                            emacsos-assist-web--thread-list-buffer-name))
          (when-let ((buffer (get-buffer name))) (kill-buffer buffer)))))))

(ert-deftest emacsos-openrc-controls-fallback-preserves-unrelated-selected-window ()
  "Done replaces only the editing target when its saved parent has been killed."
  (let ((emacsos-assist-web--thread-list-buffer-name " *startup-fallback-list*")
        (emacsos--chat-buffer-name " *startup-fallback-chat*")
        (emacsos--chat-rollback-pending nil)
        (emacsos-assist-web--catalog nil)
        (emacsos-assist-web--catalog-refreshing-p nil)
        (emacsos--target-window nil)
        (emacsos-initial-buffer-function #'emacsos-pinephone-initial-buffer)
        (emacsos-pinephone-controls-active t)
        (emacsos-pinephone-controls-parent-buffer (generate-new-buffer " *dead-parent*"))
        (controls (generate-new-buffer " *fallback-controls*"))
        (unrelated (generate-new-buffer " *unrelated-selected*")))
    (save-window-excursion
      (unwind-protect
          (cl-letf (((symbol-function 'emacsos-assist-web--request) #'ignore)
                    ((symbol-function 'emacsos--render-page) #'ignore))
            (delete-other-windows)
            (let ((target (selected-window)) (selected (split-window-right)))
              (setq emacsos--target-window target)
              (set-window-buffer target controls)
              (set-window-buffer selected unrelated)
              (select-window selected)
              (kill-buffer emacsos-pinephone-controls-parent-buffer)
              (emacsos-pinephone-controls-done)
              (should (eq (window-buffer target)
                          (get-buffer emacsos-assist-web--thread-list-buffer-name)))
              (should (eq (selected-window) selected))
              (should (eq (window-buffer selected) unrelated))))
        (dolist (buffer (list controls unrelated emacsos-pinephone-controls-parent-buffer
                              (get-buffer emacsos--chat-buffer-name)
                              (get-buffer emacsos-assist-web--thread-list-buffer-name)))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest emacsos-openrc-startup-selects-threads-before-refresh-finishes ()
  "Normal OS initialization selects the native list, including offline startup."
  (dolist (cached '(nil t))
    (let ((emacsos-assist-web--catalog
           (when cached
             '((threads . (((id . "cached-thread") (description . "Saved thread")
                            (status . "ready") (repo_label . "Synthetic"))))
               (repositories . nil) (harnesses . nil))))
          (emacsos-assist-web--catalog-state (when cached 'cached))
          (emacsos-assist-web--catalog-refreshing-p nil)
          (emacsos-assist-web--new-thread-pending-p nil)
          (emacsos-assist-web--thread-list-buffer-name " *startup-threads-test*")
          (emacsos--chat-buffer-name " *startup-threads-chat-test*")
          (emacsos--chat-rollback-pending nil)
          (emacsos-initial-buffer-function #'emacsos-pinephone-initial-buffer)
          (emacsos--target-window nil)
          (emacsos-pinephone-controls-parent-buffer nil)
          (emacsos-pinephone-controls-active t)
          callback requests)
      (save-window-excursion
        (unwind-protect
            (cl-letf (((symbol-function 'emacsos-assist-web--request)
                       (lambda (method path _payload done &rest _)
                         (should (equal method "GET"))
                         (should (equal path "threads"))
                         (cl-incf requests)
                         (setq callback done)
                         :asynchronous-request))
                      ((symbol-function 'emacsos--render-page) #'ignore)
                      ((symbol-function 'emacsos-net--ensure-timer) #'ignore)
                      ((symbol-function 'emacsos-net--refresh) #'ignore)
                      ((symbol-function 'emacsos-call--watcher-ensure) #'ignore))
              (setq requests 0)
              (emacsos--init)
              (should (eq (current-buffer)
                          (get-buffer emacsos-assist-web--thread-list-buffer-name)))
              (should (derived-mode-p 'emacsos-assist-web-thread-list-mode))
              (should callback)
              (should (= requests 1))
              (should emacsos-assist-web--catalog-refreshing-p)
              (funcall callback nil "offline")
              (should-not emacsos-assist-web--catalog-refreshing-p)
              (should (string-match-p "Retry" (buffer-string)))
              (when cached (should (string-match-p "Saved thread" (buffer-string))))
              ;; Controls' missing-parent fallback obeys the same buffer contract.
              (should (bufferp (funcall emacsos-initial-buffer-function)))
              (emacsos-pinephone-controls-done)
              (should (eq (window-buffer (selected-window))
                          (get-buffer emacsos-assist-web--thread-list-buffer-name)))
              (should (eq (lookup-key emacsos-command-map (kbd "c"))
                          #'emacsos--chat-show-top-buffer)))
          (dolist (name (list emacsos-assist-web--thread-list-buffer-name
                              emacsos--chat-buffer-name))
            (when-let ((buffer (get-buffer name))) (kill-buffer buffer))))))))

(ert-deftest emacsos-openrc-distro-magit-paths-are-visible-under-q ()
  (dolist (directory '("/usr/share/emacs/site-lisp"
                       "/usr/share/emacs/site-lisp/compat"
                       "/usr/share/emacs/site-lisp/magit"))
    (should (member directory load-path)))
  (should-not user-init-file)
  (should-not (bound-and-true-p package--initialized)))

(ert-deftest emacsos-openrc-font-choices-ignore-color-only-customization ()
  (let* ((faces '(variable-pitch mode-line mode-line-inactive header-line default fixed-pitch))
         (before (mapcar (lambda (face)
                           (list face (face-attribute face :family nil)
                                 (face-attribute face :height nil)
                                 (face-attribute face :foreground nil)
                                 (get face 'customized-face) (get face 'saved-face))) faces))
         (window-buffer-change-functions window-buffer-change-functions)
         (after-change-major-mode-hook after-change-major-mode-hook)
         (emacsos-proportional-button-labels emacsos-proportional-button-labels))
    (unwind-protect
        (cl-letf (((symbol-function 'find-font) (lambda (spec &rest _) spec))
                  ((symbol-function 'buffer-list) (lambda (&rest _) nil)))
          (dolist (property '(customized-face saved-face))
            (dolist (face faces)
              (put face 'customized-face nil) (put face 'saved-face nil)
              (put face property '((t (:foreground "red"))))
              (set-face-attribute face nil :family "Before" :foreground "red"))
            (emacsos-pinephone-apply-typography)
            (dolist (face faces)
              (should (equal (face-attribute face :family nil)
                             (if (memq face '(default fixed-pitch)) "JetBrains Mono" "Inter")))
              (should (equal (face-attribute face :foreground nil) "red"))))
          (dolist (choice '((variable-pitch :family "Explicit")
                            (fixed-pitch :inherit default)
                            (mode-line :font "Explicit-18")
                            (default :height 180)))
            (let ((face (car choice)))
              (put face 'saved-face nil)
              (put face 'customized-face (list (list t (cdr choice))))
              (set-face-attribute face nil :family "Explicit"
                                  :height (if (eq face 'default) 180 143))))
          (emacsos-pinephone-apply-typography)
          (dolist (face '(variable-pitch fixed-pitch mode-line))
            (should (equal (face-attribute face :family nil) "Explicit"))
            (should (= (face-attribute face :height nil) 143)))
          (should (equal (face-attribute 'default :family nil) "JetBrains Mono"))
          (should (= (face-attribute 'default :height nil) 180))
          ;; Actual Customize APIs retain saved font/height under an active color.
          (custom-set-faces '(variable-pitch ((t (:family "Saved" :height 1.3))))
                            '(default ((t (:height 180)))))
          (dolist (face '(variable-pitch default))
            (face-spec-set face '((t (:foreground "red"))) 'customized-face))
          (emacsos-pinephone-apply-typography)
          (should (equal (face-attribute 'variable-pitch :family nil) "Saved"))
          (should (= (face-attribute 'variable-pitch :height nil) 1.3))
          (should (= (face-attribute 'default :height nil) 180)))
      (dolist (snapshot before)
        (let ((face (car snapshot)))
          (put face 'customized-face (nth 4 snapshot)) (put face 'saved-face (nth 5 snapshot))
          (set-face-attribute face nil :family (nth 1 snapshot) :height (nth 2 snapshot)
                              :foreground (nth 3 snapshot)))))))

(ert-deftest emacsos-openrc-lifecycle-actions-are-commands ()
  (dolist (command '(emacsos-firefox-start
                     emacsos-firefox-quit
                     emacsos-android-start
                     emacsos-android-quit))
    (should (commandp command))))

(ert-deftest emacsos-openrc-fixed-input-marker-is-inserted ()
  (with-temp-buffer
    (emacsos-pinephone-record-synthetic-input)
    (goto-char (point-min))
    (should (search-forward "[synthetic-input]" nil t))))

(ert-deftest emacsos-openrc-wakeup-event-is-silent ()
  (should (eq (lookup-key global-map [WakeUp]) #'ignore)))

(ert-deftest emacsos-openrc-keyboard-toggle-signals-validated-wvkbd ()
  (let ((emacsos-pinephone-wvkbd-pid "42")
        (emacsos-pinephone-keyboard-hidden nil)
        signal)
    (cl-letf (((symbol-function 'emacsos-pinephone-valid-wvkbd-pid-p)
               (lambda (_) t))
              ((symbol-function 'signal-process)
               (lambda (pid value) (setq signal (list pid value))))
              ((symbol-function 'force-mode-line-update) #'ignore))
      (emacsos-pinephone-toggle-keyboard)
      (should (equal signal '(42 SIGUSR1)))
      (should emacsos-pinephone-keyboard-hidden)
      (emacsos-pinephone-toggle-keyboard)
      (should (equal signal '(42 SIGUSR2)))
      (should-not emacsos-pinephone-keyboard-hidden))))

(ert-deftest emacsos-openrc-keyboard-toggle-rejects-an-unexpected-process ()
  (let ((emacsos-pinephone-wvkbd-pid "42")
        called)
    (cl-letf (((symbol-function 'emacsos-pinephone-valid-wvkbd-pid-p)
               (lambda (_) nil))
              ((symbol-function 'emacsos-pinephone-find-wvkbd-pid)
               (lambda () nil))
              ((symbol-function 'signal-process)
               (lambda (&rest _) (setq called t))))
      (should-error (emacsos-pinephone-toggle-keyboard) :type 'user-error)
      (should-not called))))

(ert-deftest emacsos-openrc-keyboard-toggle-rejects-a-missing-pid ()
  (let ((emacsos-pinephone-wvkbd-pid nil)
        called)
    (cl-letf (((symbol-function 'call-process) (lambda (&rest _) 1))
              ((symbol-function 'signal-process)
               (lambda (&rest _) (setq called t))))
      (should-error (emacsos-pinephone-toggle-keyboard) :type 'user-error)
      (should-not called))))

(ert-deftest emacsos-openrc-keyboard-toggle-recovers-a-stale-pid ()
  (let ((emacsos-pinephone-wvkbd-pid "42")
        signal)
    (cl-letf (((symbol-function 'emacsos-pinephone-valid-wvkbd-pid-p)
               (lambda (pid) (equal pid "43")))
              ((symbol-function 'emacsos-pinephone-find-wvkbd-pid)
               (lambda () "43"))
              ((symbol-function 'signal-process)
               (lambda (pid value) (setq signal (list pid value))))
              ((symbol-function 'force-mode-line-update) #'ignore))
      (emacsos-pinephone-toggle-keyboard)
      (should (equal signal '(43 SIGUSR1)))
      (should (equal emacsos-pinephone-wvkbd-pid "43")))))

(ert-deftest emacsos-openrc-keyboard-finds-one-supervised-pid ()
  (let (directory command)
    (let ((default-directory "/ssh:thinky:"))
      (cl-letf (((symbol-function 'call-process)
                 (lambda (program _infile _destination _display &rest args)
                   (setq directory default-directory)
                   (setq command (cons program args))
                   (insert "43\n")
                   0)))
        (should (equal (emacsos-pinephone-find-wvkbd-pid) "43"))))
    (should (equal directory "/"))
    (should (equal command
                   '("/usr/bin/pgrep" "-u" "emacsos-lab" "-f"
                     "^/usr/local/bin/wvkbd-emacsos --mod-swipe -H 300 -L 300( --glide-learning-fd 3)?$")))))

(ert-deftest emacsos-openrc-keyboard-validates-pid-locally ()
  (let (directory)
    (let ((default-directory "/ssh:thinky:"))
      (cl-letf (((symbol-function 'process-attributes)
                 (lambda (_)
                   (setq directory default-directory)
                   '((comm . "wvkbd-emacsos") (user . "emacsos-lab"))))
                ((symbol-function 'file-symlink-p)
                 (lambda (_) "/usr/local/bin/wvkbd-emacsos"))
                ((symbol-function 'insert-file-contents-literally)
                 (lambda (_)
                   (insert (concat "/usr/local/bin/wvkbd-emacsos\0"
                                   "--mod-swipe\0" "-H\0" "300\0"
                                   "-L\0" "300\0")))))
        (should (emacsos-pinephone-valid-wvkbd-pid-p "43"))))
    (should (equal directory "/"))))

(ert-deftest emacsos-openrc-keyboard-rejects-stock-process ()
  (cl-letf (((symbol-function 'process-attributes)
             (lambda (_)
               '((comm . "wvkbd-mobintl") (user . "emacsos-lab")))))
    (should-not (emacsos-pinephone-valid-wvkbd-pid-p "43"))))

(ert-deftest emacsos-openrc-ui-session-parent-validates-exact-process ()
  (let (requested)
    (cl-letf (((symbol-function 'process-attributes)
               (lambda (pid)
                 (should (= pid 42))
                 '((user . "emacsos-lab"))))
              ((symbol-function 'insert-file-contents-literally)
               (lambda (path)
                 (setq requested path)
                 (insert (concat "/bin/sh\0"
                                 "/usr/local/share/emacsos-openrc/session\0")))))
      (should (emacsos-pinephone--ui-session-parent-p 42))
      (should (equal requested "/proc/42/cmdline")))))

(ert-deftest emacsos-openrc-ui-restart-refuses-unsaved-file-buffer ()
  (let ((buffer (generate-new-buffer " *test-unsaved-file*"))
        signaled)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (setq buffer-file-name "/tmp/test-unsaved-file")
            (insert "unsaved"))
          (cl-letf (((symbol-function 'buffer-list) (lambda () (list buffer)))
                    ((symbol-function 'signal-process)
                     (lambda (&rest _) (setq signaled t))))
            (should-error (emacsos-pinephone-restart-ui-session)
                          :type 'user-error)
            (should-not signaled)))
      (kill-buffer buffer))))

(ert-deftest emacsos-openrc-ui-restart-signals-validated-session-parent ()
  (let (signaled message-text)
    (cl-letf (((symbol-function 'buffer-list) (lambda () nil))
              ((symbol-function 'process-attributes)
               (lambda (pid)
                 (should (= pid (emacs-pid)))
                 '((ppid . 42))))
              ((symbol-function 'emacsos-pinephone--ui-session-parent-p)
               (lambda (pid) (= pid 42)))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq message-text (apply #'format format-string args))))
              ((symbol-function 'signal-process)
               (lambda (pid signal) (setq signaled (list pid signal)))))
      (emacsos-pinephone-restart-ui-session)
      (should (equal signaled '(42 SIGTERM)))
      (should (equal message-text
                     "Restarting the phone UI; transient buffers will close...")))))

(ert-deftest emacsos-openrc-controls-mode-line-is-compact-and-tappable ()
  (let* ((text (emacsos-pinephone-controls-mode-line-string))
         (face (get-text-property 0 'face text))
         (line-width (plist-get (plist-get face :box) :line-width)))
    (should (equal (substring-no-properties text) " Controls "))
    (should (eq (lookup-key (get-text-property 0 'local-map text)
                            [mode-line mouse-1])
                #'emacsos-controls-show))
    (should (= (plist-get face :height) 0.8))
    (should (= (cdr line-width) emacsos--btn-vpad))))

(ert-deftest emacsos-openrc-controls-replaces-primary-network-segment ()
  (should (equal emacsos-platform-primary-mode-line-segment
                 '(:eval (emacsos-pinephone-controls-mode-line-string))))
  (should-not emacsos-platform-mode-line-segments))

(ert-deftest emacsos-openrc-controls-subscribes-to-network-state-changes ()
  (should (memq #'emacsos-pinephone-controls--render-if-shown
                emacsos-net-state-change-functions)))

(ert-deftest emacsos-openrc-device-snapshot-parser-is-strict ()
  (should (equal (emacsos-pinephone-controls--parse-snapshot
                  "brightness:50\nflashlight:on\n")
                 '(50 . on)))
  (should-not (emacsos-pinephone-controls--parse-snapshot
               "brightness:0\nflashlight:on\n"))
  (should-not (emacsos-pinephone-controls--parse-snapshot
               "brightness:50\nflashlight:on\nextra\n")))

(ert-deftest emacsos-openrc-device-setter-uses-fixed-privileged-helper ()
  (let ((emacsos-pinephone-controls-device-operation nil)
        seen)
    (cl-letf (((symbol-function 'generate-new-buffer)
               (lambda (&rest _) (get-buffer-create " *test-device*")))
              ((symbol-function 'make-process)
               (lambda (&rest args) (setq seen args) 'device-process))
              ((symbol-function 'run-with-timer) (lambda (&rest _) 'timer))
              ((symbol-function 'emacsos-pinephone-controls--render-if-shown)
               #'ignore))
      (should (equal (emacsos-controls-set-brightness 75)
                     "pending: brightness 75")))
    (should (equal (plist-get seen :command)
                   '("/usr/bin/doas" "-n"
                     "/usr/local/sbin/emacsos-openrc-device"
                     "brightness" "75")))
    (when (get-buffer " *test-device*") (kill-buffer " *test-device*"))))

(ert-deftest emacsos-openrc-device-setters-reject-open-ended-values ()
  (should-error (emacsos-controls-set-brightness 0) :type 'user-error)
  (should-error (emacsos-controls-set-brightness 80) :type 'user-error)
  (should-error (emacsos-controls-set-flashlight 'toggle) :type 'user-error))

(ert-deftest emacsos-openrc-device-setters-interactively-read-explicit-states ()
  (let (seen)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (prompt &rest _)
                 (if (string-prefix-p "Brightness" prompt) "75" "off")))
              ((symbol-function 'emacsos-pinephone-controls--start-device)
               (lambda (row arguments) (push (list row arguments) seen))))
      (call-interactively #'emacsos-controls-set-brightness)
      (call-interactively #'emacsos-controls-set-flashlight))
    (should (equal (nreverse seen)
                   '((brightness ("brightness" "75"))
                     (flashlight ("flashlight" "off")))))))

(ert-deftest emacsos-openrc-device-timeout-hides-retry-until-process-stops ()
  (let ((buffer (generate-new-buffer " *test-device-timeout*"))
        (emacsos-pinephone-controls-device-operation
         '(:process device-process :timer timer :row status))
        (emacsos-pinephone-controls-device-error nil)
        detached)
    (unwind-protect
        (cl-letf (((symbol-function 'process-live-p) (lambda (_) t))
                  ((symbol-function 'process-buffer) (lambda (_) buffer))
                  ((symbol-function 'set-process-buffer)
                   (lambda (process replacement)
                     (setq detached (list process replacement))))
                  ((symbol-function 'emacsos-pinephone-controls--render-if-shown)
                   #'ignore))
          (emacsos-pinephone-controls--device-timeout 'device-process)
          (should (equal (emacsos-pinephone-controls--status 'brightness)
                         "Still stopping..."))
          (should (equal detached '(device-process nil)))
          (should-not (emacsos-pinephone-controls--device-actions 'brightness)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest emacsos-openrc-device-timeout-detaches-without-killing-process ()
  (let* ((buffer (generate-new-buffer " *test-live-device-timeout*"))
         (process (make-process :name "test-live-device-timeout"
                                :buffer buffer
                                :command '("sh" "-c" "sleep 5")
                                :noquery t))
         (emacsos-pinephone-controls-device-operation
          (list :process process :timer nil :row 'status)))
    (unwind-protect
        (cl-letf (((symbol-function 'emacsos-pinephone-controls--render-if-shown)
                   #'ignore))
          (emacsos-pinephone-controls--device-timeout process)
          (should-not (buffer-live-p buffer))
          (should-not (process-buffer process))
          (should (process-live-p process)))
      (when (process-live-p process) (delete-process process))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest emacsos-openrc-stale-device-sentinel-cannot-replace-newer-state ()
  (let ((buffer (generate-new-buffer " *test-stale-device*"))
        (emacsos-pinephone-controls-brightness 25)
        (emacsos-pinephone-controls-device-operation
         '(:process new-process :timer new-timer :row brightness)))
    (with-current-buffer buffer
      (insert "brightness:100\nflashlight:on\n"))
    (cl-letf (((symbol-function 'process-status) (lambda (_) 'exit))
              ((symbol-function 'process-exit-status) (lambda (_) 0))
              ((symbol-function 'process-buffer) (lambda (_) buffer)))
      (emacsos-pinephone-controls--device-finished 'old-process))
    (should (= emacsos-pinephone-controls-brightness 25))
    (should (eq (plist-get emacsos-pinephone-controls-device-operation :process)
                'new-process))
    (should-not (buffer-live-p buffer))))

(ert-deftest emacsos-openrc-device-success-updates-both-verified-values ()
  (let ((buffer (generate-new-buffer " *test-device-success*"))
        (emacsos-pinephone-controls-brightness nil)
        (emacsos-pinephone-controls-flashlight nil)
        (emacsos-pinephone-controls-device-error "old")
        (emacsos-pinephone-controls-device-operation
         '(:process device-process :timer timer :row status)))
    (with-current-buffer buffer
      (insert "brightness:75\nflashlight:off\n"))
    (cl-letf (((symbol-function 'process-status) (lambda (_) 'exit))
              ((symbol-function 'process-exit-status) (lambda (_) 0))
              ((symbol-function 'process-buffer) (lambda (_) buffer))
              ((symbol-function 'timerp) (lambda (_) t))
              ((symbol-function 'cancel-timer) #'ignore)
              ((symbol-function 'emacsos-pinephone-controls--render-if-shown)
               #'ignore))
      (emacsos-pinephone-controls--device-finished 'device-process))
    (should (= emacsos-pinephone-controls-brightness 75))
    (should (eq emacsos-pinephone-controls-flashlight 'off))
    (should-not emacsos-pinephone-controls-device-operation)
    (should-not emacsos-pinephone-controls-device-error)
    (should-not (buffer-live-p buffer))))

(ert-deftest emacsos-openrc-device-failure-invalidates-both-device-rows ()
  (let ((buffer (generate-new-buffer " *test-device-failure*"))
        (emacsos-pinephone-controls-brightness 50)
        (emacsos-pinephone-controls-flashlight 'off)
        (emacsos-pinephone-controls-device-error nil)
        (emacsos-pinephone-controls-device-operation
         '(:process device-process :timer nil :row brightness)))
    (with-current-buffer buffer
      (insert "emacsos-openrc-device: flashlight value is invalid\n"))
    (cl-letf (((symbol-function 'process-status) (lambda (_) 'exit))
              ((symbol-function 'process-exit-status) (lambda (_) 1))
              ((symbol-function 'process-buffer) (lambda (_) buffer))
              ((symbol-function 'emacsos-pinephone-controls--render-if-shown)
               #'ignore))
      (emacsos-pinephone-controls--device-finished 'device-process))
    (should-not emacsos-pinephone-controls-brightness)
    (should-not emacsos-pinephone-controls-flashlight)
    (should (string-prefix-p
             "emacsos-openrc-device: flashlight value"
             emacsos-pinephone-controls-device-error))
    (should (<= (string-width emacsos-pinephone-controls-device-error) 48))
    (should (equal (emacsos-pinephone-controls--device-actions 'brightness)
                   '(("Retry" emacsos-pinephone-controls--refresh-device nil))))
    (should (equal (emacsos-pinephone-controls--device-actions 'flashlight)
                   '(("Retry" emacsos-pinephone-controls--refresh-device nil))))
    (should-not (buffer-live-p buffer))))

(ert-deftest emacsos-openrc-controls-render-is-seven-nonwrapping-lines ()
  (let ((emacsos-net--state
         (make-emacsos-net-state :valid t :wifi-on t :ssid "A very long SSID"
                                :cell-provisioned t :cell-on t))
        (emacsos-pinephone-controls-brightness 50)
        (emacsos-pinephone-controls-flashlight 'off)
        (emacsos-pinephone-controls-device-operation nil)
        (emacsos-pinephone-controls-device-error nil))
    (unwind-protect
        (with-current-buffer (emacsos-pinephone-controls--render)
          (should (= (line-number-at-pos (point-max)) 8))
          (should truncate-lines)
          (should-not mode-line-format)
          (dolist (label '("Controls" "WiFi" "Modem" "Light" "Torch"
                           "Keys" "Done"))
            (goto-char (point-min))
            (should (search-forward label nil t))))
      (when (get-buffer emacsos-pinephone-controls-buffer-name)
        (kill-buffer emacsos-pinephone-controls-buffer-name)))))

(ert-deftest emacsos-openrc-controls-wifi-actions-compose-with-chooser ()
  (let ((emacsos-net--state
         (make-emacsos-net-state :valid t :wifi-on t :ssid "HomeNet"))
        (emacsos-pinephone-controls-brightness 50)
        (emacsos-pinephone-controls-flashlight 'off)
        (emacsos-pinephone-controls-device-operation nil)
        (emacsos-pinephone-controls-device-error nil)
        return-function)
    (unwind-protect
        (progn
          (with-current-buffer (emacsos-pinephone-controls--render)
            (let ((text (buffer-string)))
              (should (string-match-p "Off" text))
              (should (string-match-p "Networks" text))))
          (cl-letf (((symbol-function 'emacsos-net-show)
                     (lambda (&optional return)
                       (setq return-function return))))
            (emacsos-pinephone-controls-networks))
          (should (eq return-function #'emacsos-controls-show)))
      (when (get-buffer emacsos-pinephone-controls-buffer-name)
        (kill-buffer emacsos-pinephone-controls-buffer-name)))))

(ert-deftest emacsos-openrc-controls-statuses-distinguish-unavailable ()
  (let ((emacsos-net--state
         (make-emacsos-net-state :valid nil :error "reader failed"))
        (emacsos-pinephone-controls-device-operation nil)
        (emacsos-pinephone-controls-device-error "helper failed"))
    (should (equal (emacsos-pinephone-controls--status 'wifi)
                   "Unavailable: reader failed"))
    (should (equal (emacsos-pinephone-controls--status 'cell)
                   "Unavailable: reader failed"))
    (should (equal (emacsos-pinephone-controls--status 'brightness)
                   "Unavailable: helper failed"))
    (should (equal (emacsos-pinephone-controls--status 'flashlight)
                   "Unavailable: helper failed"))))

(ert-deftest emacsos-openrc-controls-initial-network-check-has-no-retry ()
  (let ((emacsos-net--state (make-emacsos-net-state :valid nil :error nil))
        (emacsos-pinephone-controls-brightness 50)
        (emacsos-pinephone-controls-flashlight 'off)
        (emacsos-pinephone-controls-device-operation nil)
        (emacsos-pinephone-controls-device-error nil))
    (unwind-protect
        (with-current-buffer (emacsos-pinephone-controls--render)
          (should (string-match-p "Modem Checking" (buffer-string)))
          (should-not (string-match-p "Retry" (buffer-string))))
      (when (get-buffer emacsos-pinephone-controls-buffer-name)
        (kill-buffer emacsos-pinephone-controls-buffer-name)))))

(ert-deftest emacsos-openrc-controls-brightness-reserves-two-actions ()
  (with-temp-buffer
    (emacsos-pinephone-controls--insert-row
     "Light" "abcdefghijklmnopqrstuvwxyz"
     '(("Dim" ignore nil)) 2)
    (should (equal (buffer-substring-no-properties (point-min) (point-max))
                   "Light abcdefghijklmnopq…   Dim  \n"))))

(ert-deftest emacsos-openrc-controls-pending-row-keeps-button-height ()
  (with-temp-buffer
    (emacsos-pinephone-controls--insert-row "Modem" "Turning on..." nil)
    (should (= (get-text-property (point-min) 'line-height)
               (+ (frame-char-height) (* 2 emacsos--btn-vpad))))))

(ert-deftest emacsos-openrc-controls-zero-width-drops-status ()
  (should (equal (emacsos-pinephone-controls--bounded "Unavailable" 0) "")))

(ert-deftest emacsos-openrc-controls-done-button-invokes-live-command ()
  (let ((emacsos-net--state (make-emacsos-net-state :valid t))
        (emacsos-pinephone-controls-brightness 50)
        (emacsos-pinephone-controls-flashlight 'off)
        invoked)
    (unwind-protect
        (with-current-buffer (emacsos-pinephone-controls--render)
          (goto-char (point-min))
          (search-forward "Done")
          (cl-letf (((symbol-function 'emacsos-pinephone-controls-done)
                     (lambda () (setq invoked t))))
            (button-activate (button-at (1- (point)))))
          (should invoked))
      (when (get-buffer emacsos-pinephone-controls-buffer-name)
        (kill-buffer emacsos-pinephone-controls-buffer-name)))))

(ert-deftest emacsos-openrc-controls-reentry-retains-original-parent ()
  (let ((parent (get-buffer-create " *controls-parent*"))
        (controls (get-buffer-create emacsos-pinephone-controls-buffer-name))
        (emacsos-pinephone-controls-parent-buffer nil)
        (emacsos-pinephone-controls-active nil))
    (unwind-protect
        (cl-letf (((symbol-function 'emacsos--target)
                   (lambda () (selected-window)))
                  ((symbol-function 'emacsos-pinephone-controls--render)
                   (lambda () controls))
                  ((symbol-function 'emacsos-net--ensure-timer) #'ignore)
                  ((symbol-function 'emacsos-net--refresh) #'ignore)
                  ((symbol-function
                    'emacsos-pinephone-controls--refresh-device) #'ignore))
          (set-window-buffer (selected-window) parent)
          (emacsos-controls-show)
          (should (eq emacsos-pinephone-controls-parent-buffer parent))
          (set-window-buffer (selected-window) (get-buffer-create " *chooser*"))
          (emacsos-controls-show)
          (should (eq emacsos-pinephone-controls-parent-buffer parent)))
      (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
      (kill-buffer parent)
      (when (get-buffer " *chooser*") (kill-buffer " *chooser*"))
      (kill-buffer controls))))

(ert-deftest emacsos-openrc-controls-first-render-uses-target-window ()
  (let ((parent (generate-new-buffer " *controls-width-parent*"))
        (controls (get-buffer-create emacsos-pinephone-controls-buffer-name))
        (emacsos-net--state (make-emacsos-net-state :valid nil :error nil))
        (emacsos-pinephone-controls-brightness 50)
        (emacsos-pinephone-controls-device-error nil)
        (emacsos-pinephone-controls-active nil)
        visible-window
        (network-refreshes 0)
        (device-refreshes 0))
    (unwind-protect
        (cl-letf (((symbol-function 'emacsos--target)
                   (lambda () (selected-window)))
                  ((symbol-function 'emacsos-pinephone-controls--render)
                   (lambda ()
                     (setq visible-window (get-buffer-window controls))
                     controls))
                  ((symbol-function 'emacsos-net--ensure-timer) #'ignore)
                  ((symbol-function 'emacsos-net--refresh)
                   (lambda () (cl-incf network-refreshes)))
                  ((symbol-function 'emacsos-pinephone-controls--refresh-device)
                   (lambda () (cl-incf device-refreshes))))
          (set-window-buffer (selected-window) parent)
          (emacsos-controls-show)
          (should (eq visible-window (selected-window)))
          (should (= network-refreshes 1))
          (should (= device-refreshes 1))
          (setf (emacsos-net-state-valid emacsos-net--state) t)
          (setq emacsos-pinephone-controls-device-error "failed")
          (emacsos-controls-show)
          (should (= network-refreshes 2))
          (should (= device-refreshes 1))
          (setf (emacsos-net-state-valid emacsos-net--state) nil
                (emacsos-net-state-error emacsos-net--state) "reader failed")
          (emacsos-controls-show)
          (should (= network-refreshes 2))
          (should (= device-refreshes 1))
          (emacsos-net--retry)
          (should (= network-refreshes 3))
          (should-not (emacsos-net-state-error emacsos-net--state)))
      (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
      (kill-buffer parent)
      (kill-buffer controls))))

(ert-deftest emacsos-openrc-cell-off-remains-visibly-pending ()
  (let ((emacsos-net--state
         (make-emacsos-net-state :valid t :cell-provisioned t :cell-on t))
        (emacsos-net--cell-operation nil)
        callback)
    (cl-letf (((symbol-function 'emacsos-net--action)
               (lambda (_args completion)
                 (setq callback completion)
                 'process))
              ((symbol-function 'emacsos-pinephone-controls--render-if-shown)
               #'ignore)
              ((symbol-function 'emacsos-net--render-if-shown) #'ignore)
              ((symbol-function 'force-mode-line-update) #'ignore))
      (emacsos-pinephone-controls--cell-off)
      (should (eq (emacsos-net-state-cell-pending emacsos-net--state) 'off))
      (should (equal (emacsos-pinephone-controls--status 'cell)
                     "Turning off..."))
      (funcall callback t "ok")
      (should-not (emacsos-net-state-cell-pending emacsos-net--state))
      (should-not (emacsos-net-state-cell-on emacsos-net--state)))))

(ert-deftest emacsos-openrc-frame-layout-finalizer-maximizes-frame ()
  (let (seen)
    (cl-letf (((symbol-function 'set-frame-parameter)
               (lambda (frame parameter value)
                 (setq seen (list frame parameter value)))))
      (emacsos-pinephone-enforce-frame-layout)
      (should (equal seen '(nil fullscreen maximized))))))

(ert-deftest emacsos-openrc-registers-frame-layout-finalizer ()
  (should (eq (symbol-function 'emacsos-pinephone-enforce-frame-layout)
              emacsos-agent-config-applied-function)))

(ert-deftest emacsos-openrc-agent-config-finalizer-survives-config-mutation ()
  (let ((file (make-temp-file "emacsos-agent-" nil ".el"))
        (emacsos-agent-config-applied-function
         (symbol-function 'emacsos-pinephone-enforce-frame-layout))
        seen)
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "(setq emacsos-agent-config-applied-function #'ignore)\n"))
          (cl-letf (((symbol-function 'set-frame-parameter)
                     (lambda (frame parameter value)
                       (setq seen (list frame parameter value)))))
            (emacsos-pinephone-load-agent-config file))
          (should (equal seen '(nil fullscreen maximized)))
          (should (eq emacsos-agent-config-applied-function
                      (symbol-function
                       'emacsos-pinephone-enforce-frame-layout))))
      (delete-file file))))

(ert-deftest emacsos-openrc-agent-config-finalizer-runs-after-quit ()
  (let ((file (make-temp-file "emacsos-agent-" nil ".el"))
        finalized)
    (let ((emacsos-agent-config-applied-function
           (lambda () (setq finalized t))))
      (unwind-protect
          (progn
            (with-temp-file file
              (insert "(signal 'quit nil)\n"))
            (emacsos-pinephone-load-agent-config file)
            (should finalized))
        (delete-file file)))))

(ert-deftest emacsos-openrc-call-operation-uses-only-fixed-helper ()
  (let (seen)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args) (setq seen args) 'process))
              ((symbol-function 'emacsos-call--modem-manager-owner)
               (lambda () ":1.42")))
      (should (string-prefix-p
               "pending:"
               (emacsos-pinephone-call-operation
                'dial ":1.bound" "+14155550123")))
      (should (equal (plist-get seen :command)
                     '("/usr/bin/doas" "-n"
                       "/usr/local/sbin/emacsos-openrc-call"
                       "dial" ":1.bound" "+14155550123"))))))

(ert-deftest emacsos-openrc-answer-and-hangup-are-asynchronous ()
  "Starting a helper is pending; only its sentinel delivers terminal success."
  (dolist (case '((answer "/org/freedesktop/ModemManager1/Call/4"
                          "pending: answer requested")
                  (hangup "/org/freedesktop/ModemManager1/Call/4"
                          "pending: hangup requested")))
    (let (seen
          (emacsos-call--call-owner ":1.42"))
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest args) (setq seen args) 'process))
                ((symbol-function 'emacsos-call--modem-manager-owner)
                 (lambda () ":1.42")))
        (should (equal
                 (emacsos-pinephone-call-operation
                  (nth 0 case) ":1.42" (nth 1 case) #'ignore)
                 (nth 2 case)))
        (should (equal
                 (plist-get seen :command)
                 (append
                  '("/usr/bin/doas" "-n"
                    "/usr/local/sbin/emacsos-openrc-call")
                  (list (symbol-name (nth 0 case)))
                  (and (memq (nth 0 case) '(answer hangup)) '(":1.42"))
                  (and (nth 1 case) (list (nth 1 case))))))
        (should (functionp (plist-get seen :sentinel)))))))

(ert-deftest emacsos-openrc-pathless-hangup-uses-global-recovery-operation ()
  (let (seen)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args) (setq seen args) 'process)))
      (should (equal (emacsos-pinephone-call-operation
                      'hangup nil nil #'ignore)
                     "pending: hangup requested"))
      (should (equal (plist-get seen :command)
                     '("/usr/bin/doas" "-n"
                       "/usr/local/sbin/emacsos-openrc-call" "hangup"))))))

(ert-deftest emacsos-openrc-call-finished-delivers-terminal-result ()
  (let ((buffer (generate-new-buffer " *test-call-result*"))
        delivered)
    (with-current-buffer buffer
      (insert "created-call-path: /org/freedesktop/ModemManager1/Call/12\n"
              "dialing: /org/freedesktop/ModemManager1/Call/12\n"))
    (cl-letf (((symbol-function 'process-status) (lambda (_) 'exit))
              ((symbol-function 'process-buffer) (lambda (_) buffer))
              ((symbol-function 'process-exit-status) (lambda (_) 0)))
      (emacsos-pinephone-call-finished
       'process "finished" 'dial (lambda (status) (setq delivered status))))
    (should (equal delivered
                   "dialing: /org/freedesktop/ModemManager1/Call/12"))
    (should-not (buffer-live-p buffer))))

(ert-deftest emacsos-openrc-abnormal-dial-retains-uncertain-call-path ()
  "A helper death after call creation cannot become a passive failure."
  (let ((buffer (generate-new-buffer " *test-call-interrupted*"))
        delivered)
    (with-current-buffer buffer
      (insert "created-call-path: /org/freedesktop/ModemManager1/Call/12\n"))
    (cl-letf (((symbol-function 'process-status) (lambda (_) 'signal))
              ((symbol-function 'process-buffer) (lambda (_) buffer))
              ((symbol-function 'process-exit-status) (lambda (_) 15)))
      (emacsos-pinephone-call-finished
       'process "killed" 'dial (lambda (status) (setq delivered status))))
    (should (equal delivered
                   (concat
                    "error: uncertain-call-path="
                    "/org/freedesktop/ModemManager1/Call/12; "
                    "dial helper terminated before final status")))
    (should-not (buffer-live-p buffer))))

(ert-deftest emacsos-openrc-success-with-missing-output-stays-canonical ()
  (should
   (equal
    (emacsos-pinephone-call-result
     'dial
     (concat "created-call-path: /org/freedesktop/ModemManager1/Call/12\n"
             "error: ModemManager owner changed")
     nil)
    (concat "error: uncertain-call-path="
            "/org/freedesktop/ModemManager1/Call/12; "
            "ModemManager owner changed")))
  (should (equal (emacsos-pinephone-call-result 'answer "" t)
                 "answered: call active"))
  (should (equal (emacsos-pinephone-call-result 'hangup "" t)
                 "hung-up: call ended"))
  (should (equal
           (emacsos-pinephone-call-result 'dial "" t)
           "error: uncertain-call; dial helper completed without call identity")))

(ert-deftest emacsos-openrc-abnormal-answer-retains-uncertain-call-path ()
  (should
   (equal
    (emacsos-pinephone-call-result
     'answer
     "answering-call-path: /org/freedesktop/ModemManager1/Call/12"
     nil)
    (concat "error: uncertain-answer-call-path="
            "/org/freedesktop/ModemManager1/Call/12; "
            "answer helper terminated before final status")))
  (should (equal
           (emacsos-pinephone-call-result 'answer "" nil)
           "error: uncertain-answer; answer helper failed without final status")))

(ert-deftest emacsos-openrc-call-finished-prefixes-helper-failure ()
  (let ((buffer (generate-new-buffer " *test-call-error*"))
        delivered)
    (with-current-buffer buffer (insert "modem rejected"))
    (cl-letf (((symbol-function 'process-status) (lambda (_) 'exit))
              ((symbol-function 'process-buffer) (lambda (_) buffer))
              ((symbol-function 'process-exit-status) (lambda (_) 1)))
      (emacsos-pinephone-call-finished
       'process "failed" 'dial (lambda (status) (setq delivered status))))
    (should (equal delivered "error: modem rejected"))
    (should-not (buffer-live-p buffer))))

(ert-deftest emacsos-openrc-call-operation-cleans-buffer-after-launch-failure ()
  (let ((before (buffer-list)))
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest _) (error "cannot launch"))))
      (should (string-prefix-p
               "error: call helper failed:"
               (emacsos-pinephone-call-operation 'hangup nil nil)))
      (should (equal (buffer-list) before)))))

(ert-deftest emacsos-openrc-call-operation-needs-stable-owner-before-launch ()
  (let ((before (buffer-list)) launched)
    (cl-letf (((symbol-function 'emacsos-call--modem-manager-owner)
               (lambda () ":1.fallback"))
              ((symbol-function 'make-process)
               (lambda (&rest _) (setq launched t))))
      (should (equal
               (emacsos-pinephone-call-operation
                'dial nil "+14155550123")
               "error: ModemManager owner unavailable"))
      (should-not launched)
      (should (equal (buffer-list) before)))))

(ert-deftest emacsos-openrc-call-audio-is-bounded-and-asynchronous ()
  (let (seen
        (emacsos-pinephone-call-audio-process nil)
        (emacsos-pinephone-call-audio-desired nil))
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args) (setq seen args) 'process)))
      (emacsos-pinephone-call-audio t)
      (should (equal (plist-get seen :command)
                     '("/usr/bin/timeout" "-s" "TERM" "-k" "1" "5"
                       "/usr/bin/callaudiocli" "-m" "1")))
      (should (functionp (plist-get seen :sentinel))))))

(ert-deftest emacsos-openrc-call-audio-coalesces-to-latest-state ()
  "A stale enable cannot finish after a requested normal-audio transition."
  (let ((emacsos-pinephone-call-audio-process nil)
        (emacsos-pinephone-call-audio-desired nil)
        starts)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (push args starts)
                 (if (= (length starts) 1) 'first 'second)))
              ((symbol-function 'process-status) (lambda (_) 'exit))
              ((symbol-function 'process-buffer)
               (lambda (process)
                 (plist-get (if (eq process 'first) (car (last starts))
                              (car starts))
                            :buffer)))
              ((symbol-function 'process-exit-status) (lambda (_) 0)))
      (emacsos-pinephone-call-audio t)
      (emacsos-pinephone-call-audio nil)
      (should (= (length starts) 1))
      (funcall (plist-get (car starts) :sentinel) 'first "finished")
      (should (= (length starts) 2))
      (should (equal (car (last (plist-get (car starts) :command))) "0"))
      (should (eq emacsos-pinephone-call-audio-process 'second)))))

(ert-deftest emacsos-openrc-wake-display-is-asynchronous ()
  (let ((emacsos-pinephone-wake-process nil) started noquery sentinel)
    (cl-letf (((symbol-function 'start-process)
               (lambda (&rest args) (setq started args) 'process))
              ((symbol-function 'process-live-p) (lambda (_) nil))
              ((symbol-function 'set-process-query-on-exit-flag)
               (lambda (_process value) (setq noquery (not value))))
              ((symbol-function 'set-process-sentinel)
               (lambda (_process value) (setq sentinel value))))
      (emacsos-pinephone-wake-display)
      (should (equal started
                     '("emacsos-call-wake" nil
                       "/usr/local/share/emacsos-openrc/session-power" "wake")))
      (should noquery)
      (should (functionp sentinel)))))

(ert-deftest emacsos-openrc-wake-display-coalesces-an-outstanding-helper ()
  (let ((emacsos-pinephone-wake-process 'running) started)
    (cl-letf (((symbol-function 'process-live-p) (lambda (_) t))
              ((symbol-function 'start-process)
               (lambda (&rest _) (setq started t))))
      (emacsos-pinephone-wake-display)
      (should-not started))))

(ert-deftest emacsos-openrc-network-command-allows-only-ui-actions ()
  (should (equal
           (emacsos-pinephone-network-command '("radio" "wifi" "off"))
           '("/usr/bin/doas" "-n" "/usr/local/sbin/emacsos-openrc-network"
             "wifi" "off")))
  (should (equal
           (emacsos-pinephone-network-command
            '("con" "up" "emacsos-cellular"))
           '("/usr/bin/doas" "-n" "/usr/local/sbin/emacsos-openrc-network"
             "cell" "up")))
  (should-error
   (emacsos-pinephone-network-command '("general" "permissions")))
  (should-error
   (emacsos-pinephone-network-command '("con" "up" "profile-name")))
  (should-error
   (emacsos-pinephone-network-command '("dev" "wifi" "connect" "SSID"))))

(ert-deftest emacsos-openrc-wifi-operation-keeps-password-off-argv ()
  (let (seen-command seen-input eof)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (setq seen-command (plist-get args :command))
                 'wifi-process))
              ((symbol-function 'process-send-string)
               (lambda (_process value)
                 (setq seen-input (copy-sequence value))))
              ((symbol-function 'process-send-eof)
               (lambda (_process) (setq eof t)))
              ((symbol-function 'set-process-sentinel) #'ignore)
              ((symbol-function 'process-status) (lambda (_) 'run)))
      (should (equal
               (emacsos-pinephone-wifi-operation
                'secured "Cafe network" "Exact password" #'ignore)
               "pending: Wi-Fi connection requested"))
      (should (equal seen-command
                     '("/usr/bin/doas" "-n"
                       "/usr/local/sbin/emacsos-openrc-wifi-connect")))
      (should-not (member "Cafe network" seen-command))
      (should-not (member "Exact password" seen-command))
      (let* ((json-object-type 'alist)
             (payload (json-read-from-string seen-input)))
        (should (equal (alist-get 'ssid payload) "Cafe network"))
        (should (equal (alist-get 'password payload) "Exact password")))
      (should eof))))

(ert-deftest emacsos-openrc-wifi-early-exit-preserves-terminal-result ()
  (dolist (failure '(write eof))
    (let (stdout stderr initial-sentinel installed-sentinel scheduled-function
                 scheduled-arguments output-drained delivered write-called eof-called
                 (completions 0))
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest args)
                   (setq stdout (plist-get args :buffer)
                         stderr (plist-get args :stderr)
                         initial-sentinel (plist-get args :sentinel))
                   'wifi-process))
                ((symbol-function 'process-send-string)
                 (lambda (&rest _)
                   (setq write-called t)
                   (when (eq failure 'write) (error "process exited"))))
                ((symbol-function 'process-send-eof)
                 (lambda (&rest _)
                   (setq eof-called t)
                   (when (eq failure 'eof) (error "process exited"))))
                ((symbol-function 'set-process-sentinel)
                 (lambda (_process sentinel)
                   (setq installed-sentinel sentinel)))
                ((symbol-function 'run-at-time)
                 (lambda (_seconds _repeat function &rest arguments)
                   (setq scheduled-function function
                         scheduled-arguments arguments)))
                ((symbol-function 'accept-process-output)
                 (lambda (_process _seconds)
                   (setq output-drained t)
                   (with-current-buffer stdout
                     (insert "not-connected:busy\n"))))
                ((symbol-function 'process-live-p) (lambda (_) nil))
                ((symbol-function 'process-status) (lambda (_) 'exit))
                ((symbol-function 'process-buffer) (lambda (_) stdout))
                ((symbol-function 'process-exit-status) (lambda (_) 1)))
        (should (equal
                 (emacsos-pinephone-wifi-operation
                  'secured "Cafe network" "Exact password"
                  (lambda (result)
                    (setq delivered result)
                    (cl-incf completions)))
                 "pending: Wi-Fi connection requested"))
        (should write-called)
        (should (eq (not (null eof-called)) (eq failure 'eof)))
        (should (eq initial-sentinel #'ignore))
        (should (functionp installed-sentinel))
        (should (buffer-live-p stdout))
        (should (buffer-live-p stderr))
        (should (zerop completions))
        (should-not output-drained)
        (apply scheduled-function scheduled-arguments)
        (should output-drained)
        (should (= completions 1))
        (should (equal delivered "not-connected:busy"))
        (should-not (buffer-live-p stdout))
        (should-not (buffer-live-p stderr))
        (funcall installed-sentinel 'wifi-process "finished")
        (should (= completions 1))))))

(ert-deftest emacsos-openrc-wifi-ordinary-exit-drains-terminal-result ()
  (let (stdout stderr installed-sentinel scheduled output-drained delivered
               terminal (completions 0))
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (setq stdout (plist-get args :buffer)
                       stderr (plist-get args :stderr))
                 'wifi-process))
              ((symbol-function 'process-send-eof) #'ignore)
              ((symbol-function 'set-process-sentinel)
               (lambda (_process sentinel)
                 (setq installed-sentinel sentinel)))
              ((symbol-function 'run-at-time)
               (lambda (&rest _) (setq scheduled t)))
              ((symbol-function 'accept-process-output)
               (lambda (_process _seconds)
                 (setq output-drained t)
                 (with-current-buffer stdout (insert "connected\n"))))
              ((symbol-function 'process-status)
               (lambda (_) (if terminal 'exit 'run)))
              ((symbol-function 'process-buffer) (lambda (_) stdout))
              ((symbol-function 'process-exit-status) (lambda (_) 0)))
      (should (equal
               (emacsos-pinephone-wifi-operation
                'open "Cafe network" nil
                (lambda (result)
                  (setq delivered result)
                  (cl-incf completions)))
               "pending: Wi-Fi connection requested"))
      (should-not scheduled)
      (should-not output-drained)
      (should (zerop (buffer-size stdout)))
      (setq terminal t)
      (funcall installed-sentinel 'wifi-process "finished")
      (should output-drained)
      (should (= completions 1))
      (should (equal delivered "connected"))
      (should-not (buffer-live-p stdout))
      (should-not (buffer-live-p stderr))
      (funcall installed-sentinel 'wifi-process "finished")
      (should (= completions 1)))))

(ert-deftest emacsos-openrc-wifi-saved-operation-uses-fixed-helper ()
  (let (seen-command sent)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (setq seen-command (plist-get args :command))
                 'wifi-process))
              ((symbol-function 'process-send-string)
               (lambda (&rest _) (setq sent t)))
              ((symbol-function 'process-send-eof) #'ignore)
              ((symbol-function 'set-process-sentinel) #'ignore)
              ((symbol-function 'process-status) (lambda (_) 'run)))
      (should (equal
               (emacsos-pinephone-wifi-operation
                'saved "11111111-2222-3333-4444-555555555555" nil #'ignore)
               "pending: Wi-Fi connection requested"))
      (should (equal seen-command
                     '("/usr/bin/doas" "-n"
                       "/usr/local/sbin/emacsos-openrc-network" "saved"
                       "11111111-2222-3333-4444-555555555555")))
      (should-not sent))))

(ert-deftest emacsos-openrc-wifi-result-is-strict ()
  (should (equal (emacsos-pinephone-wifi-result "connected\n" t)
                 "connected"))
  (should (equal (emacsos-pinephone-wifi-result
                  "not-connected:busy\n" nil)
                 "not-connected:busy"))
  (dolist (case '(("connected\n" nil) ("connected" t)
                  ("connected\nextra\n" t) ("invented\n" nil)))
    (should (equal (emacsos-pinephone-wifi-result (car case) (cadr case))
                   "not-connected:failed"))))

(ert-deftest emacsos-openrc-wifi-finished-delivers-one-finite-result ()
  (dolist (case '(("connected\n" 0 "connected")
                  ("not-connected:busy\n" 1 "not-connected:busy")
                  ("connected\nextra\n" 0 "not-connected:failed")
                  ("connected\n" 1 "not-connected:failed")))
    (let ((buffer (generate-new-buffer " *test-wifi-result*"))
          (stderr-buffer (generate-new-buffer " *test-wifi-stderr*"))
          delivered)
      (with-current-buffer buffer (insert (nth 0 case)))
      (cl-letf (((symbol-function 'process-status) (lambda (_) 'exit))
                ((symbol-function 'process-buffer) (lambda (_) buffer))
                ((symbol-function 'process-exit-status)
                 (lambda (_) (nth 1 case))))
        (emacsos-pinephone-wifi-finished
         'process "finished" (lambda (result) (setq delivered result))
         stderr-buffer))
      (should (equal delivered (nth 2 case)))
      (should-not (buffer-live-p buffer))
      (should-not (buffer-live-p stderr-buffer)))))

(ert-deftest emacsos-openrc-firefox-nonterminal-sentinel-keeps-tracking ()
  (let ((emacsos-pinephone-firefox-process 'tracked))
    (cl-letf (((symbol-function 'process-status) (lambda (_process) 'run)))
      (emacsos-pinephone-firefox-finished 'tracked "changed"))
    (should (eq emacsos-pinephone-firefox-process 'tracked))))

(ert-deftest emacsos-openrc-old-firefox-sentinel-keeps-new-process ()
  (let ((emacsos-pinephone-firefox-process 'new))
    (cl-letf (((symbol-function 'process-status) (lambda (_process) 'exit)))
      (emacsos-pinephone-firefox-finished 'old "finished")
      (should (eq emacsos-pinephone-firefox-process 'new)))))

(ert-deftest emacsos-openrc-firefox-focus-failure-is-visible ()
  (let ((emacsos-pinephone-firefox-process 'tracked)
        (process-environment (copy-sequence process-environment))
        call-arguments
        message-text)
    (setenv "SWAYSOCK" "/run/user/1000/sway.sock")
    (cl-letf (((symbol-function 'process-live-p) (lambda (_process) t))
              ((symbol-function 'call-process)
               (lambda (&rest args)
                 (setq call-arguments args)
                 "killed by signal 15"))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq message-text (apply #'format format-string args)))))
      (emacsos-firefox-start)
      (should (equal call-arguments
                     '("/usr/bin/timeout" nil nil nil
                       "-s" "TERM" "-k" "1" "3"
                       "/usr/bin/swaymsg" "-s"
                       "/run/user/1000/sway.sock"
                       "[app_id=\"firefox\"] focus")))
      (should (equal message-text "Firefox window is not ready.")))))

(ert-deftest emacsos-openrc-firefox-quit-targets-only-live-tracked-process ()
  (let ((emacsos-pinephone-firefox-process 'tracked)
        signaled message-text)
    (cl-letf (((symbol-function 'process-live-p) (lambda (_process) t))
              ((symbol-function 'signal-process)
               (lambda (process signal) (setq signaled (list process signal))))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq message-text (apply #'format format-string args)))))
      (emacsos-firefox-quit)
      (should (equal signaled '(tracked SIGTERM)))
      (should (equal message-text "Closing Firefox...")))))

(ert-deftest emacsos-openrc-firefox-quit-without-process-is-harmless ()
  (let ((emacsos-pinephone-firefox-process nil)
        signaled message-text)
    (cl-letf (((symbol-function 'signal-process)
               (lambda (process signal) (setq signaled (list process signal))))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq message-text (apply #'format format-string args)))))
      (emacsos-firefox-quit)
      (should-not signaled)
      (should (equal message-text "Firefox is not open.")))))

(ert-deftest emacsos-openrc-firefox-quit-tolerates-an-exit-race ()
  (let ((emacsos-pinephone-firefox-process 'tracked)
        message-text)
    (cl-letf (((symbol-function 'process-live-p) (lambda (_process) t))
              ((symbol-function 'signal-process)
               (lambda (_process _signal) (error "already exited")))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq message-text (apply #'format format-string args)))))
      (emacsos-firefox-quit)
      (should-not emacsos-pinephone-firefox-process)
      (should (equal message-text "Firefox is not open.")))))

(ert-deftest emacsos-openrc-firefox-launch-failure-is-visible ()
  (let (message-text)
    (cl-letf (((symbol-function 'start-process)
               (lambda (&rest _arguments) (signal 'file-error nil)))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq message-text (apply #'format format-string args)))))
      (emacsos-firefox-start)
      (should-not emacsos-pinephone-firefox-process)
      (should (equal message-text "Firefox could not start.")))))

(ert-deftest emacsos-openrc-waydroid-nonterminal-sentinel-keeps-tracking ()
  (let ((emacsos-pinephone-waydroid-process 'tracked))
    (cl-letf (((symbol-function 'process-status) (lambda (_process) 'run)))
      (emacsos-pinephone-waydroid-finished 'tracked "changed"))
    (should (eq emacsos-pinephone-waydroid-process 'tracked))))

(ert-deftest emacsos-openrc-old-waydroid-sentinel-keeps-new-process ()
  (let ((emacsos-pinephone-waydroid-process 'new))
    (cl-letf (((symbol-function 'process-status) (lambda (_process) 'exit)))
      (emacsos-pinephone-waydroid-finished 'old "finished")
      (should (eq emacsos-pinephone-waydroid-process 'new)))))

(ert-deftest emacsos-openrc-waydroid-focus-failure-is-visible ()
  (let ((emacsos-pinephone-waydroid-process 'tracked)
        (emacsos-pinephone-waydroid-config "/etc/passwd")
        (process-environment (copy-sequence process-environment))
        call-arguments
        message-text)
    (setenv "SWAYSOCK" "/run/user/1000/sway.sock")
    (cl-letf (((symbol-function 'process-live-p) (lambda (_process) t))
              ((symbol-function 'call-process)
               (lambda (&rest args)
                 (setq call-arguments args)
                 1))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq message-text (apply #'format format-string args)))))
      (emacsos-android-start)
      (should (equal call-arguments
                     '("/usr/bin/timeout" nil nil nil
                       "-s" "TERM" "-k" "1" "3"
                       "/usr/bin/swaymsg" "-s"
                       "/run/user/1000/sway.sock"
                       "[app_id=\"Waydroid\"] focus")))
      (should (equal message-text "Android window is not ready.")))))

(ert-deftest emacsos-openrc-waydroid-reports-missing-images-without-starting ()
  (let (started message-text)
    (cl-letf (((symbol-function 'file-exists-p) (lambda (_path) nil))
              ((symbol-function 'start-process)
               (lambda (&rest _arguments) (setq started t)))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq message-text (apply #'format format-string args)))))
      (emacsos-android-start)
      (should-not started)
      (should (equal message-text "Android images are not installed.")))))

(ert-deftest emacsos-openrc-waydroid-launch-failure-is-visible ()
  (let ((emacsos-pinephone-waydroid-config "/etc/passwd")
        message-text)
    (cl-letf (((symbol-function 'file-exists-p) (lambda (_path) t))
              ((symbol-function 'start-process)
               (lambda (&rest _arguments) (signal 'file-error nil)))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq message-text (apply #'format format-string args)))))
      (emacsos-android-start)
      (should-not emacsos-pinephone-waydroid-process)
      (should (equal message-text "Android could not start.")))))

(ert-deftest emacsos-openrc-sms-operation-uses-fixed-argv-and-stdin ()
  (let (seen-command seen-input eof)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (setq seen-command (plist-get args :command))
                 'sms-process))
              ((symbol-function 'process-send-string)
               (lambda (_process text) (setq seen-input text)))
              ((symbol-function 'process-send-eof)
               (lambda (_process) (setq eof t))))
      (should (equal
               (emacsos-pinephone-sms-operation
                "+14155550123" "Exact “message”" #'ignore)
               "pending: SMS requested"))
      (should (equal seen-command
                     '("/usr/bin/doas" "-n"
                       "/usr/local/sbin/emacsos-openrc-sms")))
      (should-not (member "+14155550123" seen-command))
      (should-not (member "Exact “message”" seen-command))
      (let* ((json-object-type 'alist)
             (payload (json-read-from-string seen-input)))
        (should (equal (alist-get 'number payload) "+14155550123"))
        (should (equal (alist-get 'text payload) "Exact “message”")))
      (should eof))))

(ert-deftest emacsos-openrc-sms-result-is-strict-and-conservative ()
  (should (equal (emacsos-pinephone-sms-result "sent" t) "sent"))
  (should (equal (emacsos-pinephone-sms-result "not-sent:busy" nil)
                 "not-sent:busy"))
  (should (equal (emacsos-pinephone-sms-result "not-sent:time-limit" nil)
                 "not-sent:time-limit"))
  (should (equal (emacsos-pinephone-sms-result "unknown:send-failed" nil)
                 "unknown:send-failed"))
  (dolist (case '(("sent" nil) ("sent\nextra" t)
                  ("not-sent:invented" nil) ("" nil)))
    (should (equal (emacsos-pinephone-sms-result (car case) (cadr case))
                   "unknown:dbus-unavailable"))))

(ert-deftest emacsos-openrc-sms-finished-requires-one-exact-result-line ()
  (dolist (case '(("sent\n" 0 "sent")
                  (" sent\n" 0 "unknown:dbus-unavailable")
                  ("sent\n\n" 0 "unknown:dbus-unavailable")
                  ("sent" 0 "unknown:dbus-unavailable")
                  ("not-sent:busy\n" 1 "not-sent:busy")))
    (let ((buffer (generate-new-buffer " *test-sms-result*"))
          (stderr-buffer (generate-new-buffer " *test-sms-stderr*"))
          delivered)
      (with-current-buffer buffer (insert (nth 0 case)))
      (cl-letf (((symbol-function 'process-status) (lambda (_) 'exit))
                ((symbol-function 'process-buffer) (lambda (_) buffer))
                ((symbol-function 'process-exit-status)
                 (lambda (_) (nth 1 case))))
        (emacsos-pinephone-sms-finished
         'process "finished" (lambda (status) (setq delivered status))
         stderr-buffer))
      (should (equal delivered (nth 2 case)))
      (should-not (buffer-live-p buffer))
      (should-not (buffer-live-p stderr-buffer)))))



(ert-deftest emacsos-openrc-raw-sms-signals-collect-but-never-directly-buzz ()
  (let ((emacsos-call--current-owner ":1.7")
        (emacsos-call--owner-generation 9) collections buzzed)
    (cl-letf (((symbol-function 'emacsos-pinephone-sms-alert-sync)
               (lambda (&optional _path) (push t collections)))
              ((symbol-function 'emacsos-notifications-feedback)
               (lambda (&rest _) (setq buzzed t))))
      (emacsos-pinephone-sms-added ":1.old" 9 "/org/freedesktop/ModemManager1/SMS/1")
      (emacsos-pinephone-sms-added ":1.7" 8 "/org/freedesktop/ModemManager1/SMS/1")
      (should-not collections)
      (dotimes (_ 15)
        (emacsos-pinephone-sms-added ":1.7" 9 "/org/freedesktop/ModemManager1/SMS/1"))
      (should (= 15 (length collections)))
      (should-not buzzed))))

(ert-deftest emacsos-openrc-completed-sms-alerts-log-once-without-server-config ()
  (let* ((directory (make-temp-file "local-sms-alert-" t))
         (emacsos-notifications-file (expand-file-name "notifications.jsonl" directory))
         (buffer (generate-new-buffer " *sms-alert-result*"))
         (identity (make-string 32 ?a))
         (emacsos-pinephone-sms-alert-process 'helper)
         (history-refreshes 0)
         requests)
    (unwind-protect
        (cl-letf (((symbol-function 'emacsos-sms-chat-refresh)
                   (lambda () (cl-incf history-refreshes)))
                  ((symbol-function 'process-status) (lambda (_) 'exit))
                  ((symbol-function 'process-live-p) (lambda (_) nil))
                  ((symbol-function 'process-exit-status) (lambda (_) 0))
                  ((symbol-function 'process-buffer) (lambda (_) buffer))
                  ((symbol-function 'make-process)
                   (lambda (&rest args) (push args requests) nil)))
          (with-current-buffer buffer
            (insert (json-encode `((alerts . [,identity])))))
          ;; A dead child still owns its pending result until its sentinel runs.
          (emacsos-pinephone-sms-alert-sync)
          (should-not requests)
          (emacsos-pinephone-sms-alert-finished 'helper "finished")
          (should (= 1 (length requests)))
          (should (= 1 history-refreshes))
          (should (equal (plist-get (car requests) :command)
                         '("/usr/bin/fbcli" "--event=message-new-sms" "--profile=quiet" "--timeout=1" "--watch=4")))
          (should (equal (mapcar (lambda (row) (alist-get 'event row))
                                (emacsos-notifications--rows))
                         '("recorded" "vibration-requested")))
          (emacsos-pinephone-sms-alert-finished 'helper "duplicate callback")
          (should (= 1 (length requests)))
          (should (= 1 history-refreshes)))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (dolist (item (buffer-list))
        (when (string-prefix-p " *phone-feedback*" (buffer-name item)) (kill-buffer item)))
      (delete-directory directory t))))

(ert-deftest emacsos-openrc-local-alert-poll-is-async-bounded-and-server-independent ()
  (let ((emacsos-pinephone-sms-alert-process nil)
        (emacsos-assist-web-api-url nil) arguments payload timers sentinel)
    (cl-letf (((symbol-function 'process-live-p) (lambda (process) (eq process 'helper)))
              ((symbol-function 'process-status) (lambda (_) 'run))
              ((symbol-function 'make-process) (lambda (&rest args) (setq arguments args) 'helper))
              ((symbol-function 'process-send-string) (lambda (_ text) (setq payload text)))
              ((symbol-function 'process-send-eof) #'ignore)
              ((symbol-function 'set-process-sentinel) (lambda (_ fn) (setq sentinel fn)))
              ((symbol-function 'run-at-time) (lambda (&rest args) (push args timers))))
      (emacsos-pinephone-sms-alert-sync)
      (should (equal (plist-get arguments :command)
                     '("/usr/bin/doas" "-n" "/usr/local/sbin/emacsos-openrc-sms")))
      (should (equal payload "{\"operation\":\"alerts\"}"))
      (should (eq sentinel #'emacsos-pinephone-sms-alert-finished))
      (should (equal (caar timers) 35))
      (setq arguments nil)
      (emacsos-pinephone-sms-alert-sync)
      (should-not arguments))))

(ert-deftest emacsos-openrc-sms-hints-preserve-newest-arrival-during-existing-helper ()
  (let ((emacsos-pinephone-sms-alert-process 'running)
        (emacsos-pinephone-sms-alert-paths nil))
    (dotimes (index 64)
      (emacsos-pinephone-sms-alert-sync (format "/org/freedesktop/ModemManager1/SMS/%d" index)))
    (emacsos-pinephone-sms-alert-sync "/org/freedesktop/ModemManager1/SMS/999")
    (should (equal (car emacsos-pinephone-sms-alert-paths)
                   "/org/freedesktop/ModemManager1/SMS/999"))
    (emacsos-pinephone-sms-alert-sync "not-a-message-path")
    (should (= 64 (length emacsos-pinephone-sms-alert-paths)))
    (let (payload)
      (setq emacsos-pinephone-sms-alert-process nil)
      (cl-letf (((symbol-function 'process-status) (lambda (_) 'run))
                ((symbol-function 'make-process) (lambda (&rest _) 'helper))
                ((symbol-function 'process-send-string) (lambda (_ text) (setq payload text)))
                ((symbol-function 'process-send-eof) #'ignore)
                ((symbol-function 'set-process-sentinel) #'ignore)
                ((symbol-function 'run-at-time) #'ignore))
        (emacsos-pinephone-sms-alert-sync)
        (should (equal (alist-get 'path (json-parse-string payload :object-type 'alist))
                       "/org/freedesktop/ModemManager1/SMS/999"))))))

(ert-deftest emacsos-openrc-completed-multipart-state-hints-only-current-mm-sender ()
  (let ((emacsos-call--current-owner ":1.7")
        (emacsos-call--owner-generation 9) hints)
    (cl-letf (((symbol-function 'emacsos-call--event-owner) (lambda () ":1.7"))
              ((symbol-function 'emacsos-call--event-path) (lambda () "/org/freedesktop/ModemManager1/SMS/999"))
              ((symbol-function 'emacsos-pinephone-sms-alert-sync) (lambda (&optional path) (push path hints))))
      (emacsos-pinephone-sms-properties-changed "org.freedesktop.ModemManager1.Sms" '(("State" (2))) nil)
      (emacsos-pinephone-sms-properties-changed "other.interface" '(("State" (3))) nil)
      (should-not hints)
      (emacsos-pinephone-sms-properties-changed "org.freedesktop.ModemManager1.Sms" '(("State" (3))) nil)
      (should (equal hints '("/org/freedesktop/ModemManager1/SMS/999")))
      (setq emacsos-call--current-owner ":1.99")
      (emacsos-pinephone-sms-properties-changed "org.freedesktop.ModemManager1.Sms" '(("State" 3)) nil)
      (should (= 1 (length hints))))))

(ert-deftest emacsos-openrc-sms-completion-registers-once-through-bounded-dbus-wrapper ()
  (let ((emacsos-pinephone-sms-completed-handle nil) requests)
    (cl-letf (((symbol-function 'emacsos-call--register-signal-bounded)
               (lambda (&rest args) (push args requests) 'handle)))
      (emacsos-pinephone-register-sms-completion)
      (emacsos-pinephone-register-sms-completion)
      (should (= 1 (length requests)))
      (should (equal (car requests)
                     '(:system nil nil "org.freedesktop.DBus.Properties" "PropertiesChanged"
                               emacsos-pinephone-sms-properties-changed))))))


(defmacro emacsos-test-with-call-volume (&rest body)
  "Run BODY with synthetic call routing and no hardware subprocesses."
  `(let ((emacsos-pinephone-call-audio-desired t)
         (emacsos-pinephone-call-audio-process nil)
         (emacsos-pinephone-call-volume-process nil)) ,@body))

(ert-deftest emacsos-call-volume-native-route-step-and-feedback ()
  "Each supported route changes only its playback mixer, then previews that sink."
  (emacsos-test-with-call-volume
   (dolist (route '(("Earpiece" . "Earpiece") ("Headphones" . "Headphone")
                    ("Speaker" . "Line Out")))
     (dolist (direction '(1 -1))
       (let (commands pcm)
         (cl-letf (((symbol-function 'emacsos-pinephone-call-volume-run)
                    (lambda (arguments _label callback &optional input)
                      (push arguments commands)
                      (when input (setq pcm input))
                      (when callback
                        (funcall callback
                                 (cond ((member "inspect" arguments)
                                        (format "id 50, type PipeWire:Interface:Node\n node.name = \"alsa_output.platform-sound.Voice_Call__%s__sink\"\n object.serial = \"91\"\n" (car route)))
                                       ((member "get-volume" arguments) "Volume: 0.50")
                                       (t "Mono: Playback 15 [48%] [-24.00dB] [on]")))))))
           (emacsos-pinephone-call-volume-change direction))
         (setq commands (nreverse commands))
         (should (= 4 (length commands)))
         (should (equal (nth 2 commands)
                        (list "/usr/bin/amixer" "-c" "PinePhone" "sset"
                              (cdr route) "playback" (if (> direction 0) "1+" "1-"))))
         (should (equal (nth 3 commands)
                        '("/usr/bin/pw-play" "--raw" "--rate" "8000" "--channels" "1"
                          "--format" "s16" "--target" "91" "--properties"
                          "node.dont-fallback=true node.dont-move=true state.restore-props=false" "-")))
         (should (= 1280 (length pcm)))
         (should-not (multibyte-string-p pcm))
         (should (equal (substring pcm 0 2) (unibyte-string 0 0)))
         (should (equal (substring pcm -2) (unibyte-string 0 0))))))))

(ert-deftest emacsos-call-volume-idle-transition-busy-no-effect ()
  (emacsos-test-with-call-volume
   (cl-letf (((symbol-function 'emacsos-pinephone-call-volume-run)
              (lambda (&rest _) (ert-fail "Unexpected audio command"))))
     (let ((emacsos-pinephone-call-audio-desired nil)) (emacsos-call-volume-up))
     (let ((emacsos-pinephone-call-audio-process 'routing)) (emacsos-call-volume-down))
     (let ((emacsos-pinephone-call-volume-process 'adjusting)) (emacsos-call-volume-up)))))

(ert-deftest emacsos-call-volume-media-and-muted-no-write ()
  (emacsos-test-with-call-volume
   (dolist (case '(media muted))
     (let (commands)
       (cl-letf (((symbol-function 'emacsos-pinephone-call-volume-run)
                  (lambda (arguments _label callback &optional _input)
                    (push arguments commands)
                    (should-not (member "sset" arguments))
                    (when callback
                      (funcall callback
                               (if (member "inspect" arguments)
                                   (format "id 50, type Node\n node.name = \"alsa_output.platform-sound.%s__Earpiece__sink\"\n object.serial = \"91\"\n"
                                           (if (eq case 'media) "HiFi" "Voice_Call"))
                                 "Volume: 0.50 [MUTED]"))))))
         (emacsos-call-volume-up))
       (should (= (if (eq case 'media) 1 2) (length commands)))))))

(ert-deftest emacsos-call-volume-cancel-before-routing ()
  "A route transition invalidates the tracked volume chain before deleting it."
  (emacsos-test-with-call-volume
   (let ((emacsos-pinephone-call-volume-process 'volume) cancelled)
     (cl-letf (((symbol-function 'process-live-p) (lambda (_) t))
               ((symbol-function 'delete-process)
                (lambda (_) (should-not emacsos-pinephone-call-volume-process)
                  (setq cancelled t)))
               ((symbol-function 'emacsos-pinephone-call-audio-start)
                (lambda (_) (should cancelled))))
       (emacsos-pinephone-call-audio nil))
     (should cancelled)) ))


(ert-deftest emacsos-call-volume-real-runner-success-failure-cleanup ()
  "Real bounded subprocesses release their slot/buffer and gate callbacks."
  (emacsos-test-with-call-volume
   (dolist (success '(t nil))
     (let ((default-directory "/nonexistent-emacsos-caller-directory/") result)
       (emacsos-pinephone-call-volume-run
        (if success '("/bin/printf" "native result") '("/bin/false"))
        "synthetic check" (lambda (output) (setq result output)))
       (let ((process emacsos-pinephone-call-volume-process))
         (with-timeout (5 (ert-fail "Runner stalled"))
           (while emacsos-pinephone-call-volume-process
             (accept-process-output process 0.1)))
         (should-not (buffer-live-p (process-buffer process))))
       (if success (should (equal result "native result")) (should-not result))))))

(ert-deftest emacsos-call-volume-real-runner-closed-input-cleanup ()
  "A closed PCM pipe cannot leave a child, busy slot or broken sentinel."
  (emacsos-test-with-call-volume
   (let (process called)
     (cl-letf (((symbol-function 'process-send-string)
                (lambda (child _) (setq process child) (error "pipe closed"))))
       (emacsos-pinephone-call-volume-run
        '("/bin/sleep" "0.1") "synthetic PCM"
        (lambda (_) (setq called t)) "PCM"))
     (should-not emacsos-pinephone-call-volume-process)
     (should-not (process-live-p process))
     (should-not (buffer-live-p (process-buffer process)))
     (accept-process-output process 0.1)
     (should-not called))))

(ert-run-tests-batch-and-exit)

;;; test-pinephone-openrc-init.el ends here
