;;; phone-wake-code.el --- physical-button wake code setup -*- lexical-binding: t; -*-

(require 'json)
(require 'button)

(defvar emacsos-wake-code-process nil
  "Outstanding fixed settings helper, or nil.")

(defun emacsos-wake-code-cancel ()
  "Cancel pending physical enrollment without sending a code through Emacs."
  (interactive)
  (when (process-live-p emacsos-wake-code-process)
    (process-send-string emacsos-wake-code-process "cancel\n")))

(defun emacsos-wake-code--start (operation length)
  "Request physical OPERATION with LENGTH; no code passes through this process."
  (when (process-live-p emacsos-wake-code-process)
    (user-error "Wake-code setup is already running"))
  (unless (and (integerp length) (<= 1 length 32))
    (user-error "Choose between 1 and 32 button presses"))
  (let ((buffer (get-buffer-create "*wake-code*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "Physical wake code\n\n")
        (insert "Use Volume Up, Volume Down and Wake/Power.\n")
        (insert "Press and release each button. The code is never typed here.\n\n")
        (insert-text-button "Cancel setup" 'action (lambda (_) (emacsos-wake-code-cancel)))
        (insert "\n\n"))
      (special-mode))
    (pop-to-buffer buffer)
    (setq emacsos-wake-code-process
          (make-process
           :name "wake-code-settings" :buffer buffer :noquery t
           :connection-type 'pipe
           :command '("/usr/bin/doas" "-n"
                      "/usr/local/sbin/emacsos-openrc-suspend" "settings")
           :filter (lambda (process text)
                     (when (buffer-live-p (process-buffer process))
                       (with-current-buffer (process-buffer process)
                         (let ((inhibit-read-only t))
                           (goto-char (point-max))
                           (insert text)))))
           :sentinel (lambda (process _event)
                       (when (and (eq process emacsos-wake-code-process)
                                  (memq (process-status process) '(exit signal)))
                         (setq emacsos-wake-code-process nil)))))
    (process-send-string emacsos-wake-code-process
                         (concat (json-encode `((operation . ,operation)
                                               (length . ,length))) "\n"))))

;;;###autoload
(defun emacsos-set-wake-code (length)
  "Set or change the wake code by capturing LENGTH physical buttons twice.
Root refuses changes while locked. First enrollment becomes active only after
a safe UI restart; save drafts first. Until activation, ordinary blank wake
still opens the phone and deep sleep is temporarily refused, using more battery."
  (interactive (list (read-number "Number of physical button presses (1-32): ")))
  (emacsos-wake-code--start "enroll" length))

;;;###autoload
(defun emacsos-remove-wake-code ()
  "Remove the code after unlocked physical confirmation, without typing it."
  (interactive)
  (emacsos-wake-code--start "remove" 1))

;;;###autoload
(defun emacsos-wake-code-status ()
  "Show whether the code is disabled, pending restart, active or locked."
  (interactive)
  (let ((buffer (get-buffer-create "*wake-code-status*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t)) (erase-buffer))
      (special-mode))
    (make-process :name "wake-code-status" :buffer buffer :noquery t
                  :command '("/usr/bin/doas" "-n"
                             "/usr/local/sbin/emacsos-openrc-suspend" "status"))
    (pop-to-buffer buffer)))

(provide 'phone-wake-code)
;;; phone-wake-code.el ends here
