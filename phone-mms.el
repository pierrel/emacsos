;;; phone-mms.el --- local mmsd-tng adapter -*- lexical-binding: t; -*-

(require 'json)
(require 'phone-sms)

(defconst emacsos-mms--helper
  (expand-file-name "phone-mms.py" (file-name-directory (or load-file-name buffer-file-name))))
(defvar emacsos-mms--signals nil)
(declare-function emacsos-sms-chat-refresh "phone-sms-chat")

(defun emacsos-mms-configured-p ()
  "Return non-nil when this user has explicitly configured local MMS."
  (let ((default-directory "/"))
    (file-readable-p (expand-file-name "~/.config/emacsos/mms.json"))))

(defun emacsos-mms-history-p ()
  "Keep the local MMS archive available when its configuration is removed."
  (let ((default-directory "/"))
    (or (emacsos-mms-configured-p)
        (file-readable-p (expand-file-name "~/.local/share/emacsos/mms/messages.sqlite3")))))

(defun emacsos-mms--changed (&rest _)
  "Refresh the local conversation page after a daemon message signal."
  (when (fboundp 'emacsos-sms-chat-refresh) (emacsos-sms-chat-refresh)))

(defun emacsos-mms-operation (recipients body completion)
  "Send exact RECIPIENTS and BODY once through the local private helper."
  (if (not (emacsos-mms-configured-p))
      "not-sent:no-service"
    (let ((default-directory "/")
          (buffer (generate-new-buffer " *MMS send*")) process)
      (condition-case nil
          (progn
            (setq process
                  (make-process
                   :name "emacsos-mms" :buffer buffer :noquery t
                   :connection-type 'pipe :coding 'utf-8-unix :sentinel #'ignore
                   :command (list "/usr/bin/python3" "-I" emacsos-mms--helper)
                   :filter (lambda (proc text)
                             (with-current-buffer (process-buffer proc)
                               (if (> (+ (buffer-size) (length text)) 128)
                                   (delete-process proc)
                                 (insert text))))))
            (process-send-string process
                                 (json-encode `((operation . "send")
                                                (id . ,emacsos-sms--attempt-id)
                                                (recipients . ,(vconcat recipients))
                                                (text . ,body))))
            (process-send-eof process)
            (set-process-sentinel
             process
             (lambda (proc _event)
               (when (memq (process-status proc) '(exit signal))
                 (unwind-protect
                     (funcall completion
                              (if (and (zerop (process-exit-status proc))
                                       (buffer-live-p buffer))
                                  (with-current-buffer buffer (string-trim (buffer-string)))
                                "unknown:time-limit"))
                   (when (buffer-live-p buffer) (kill-buffer buffer))))))
            (when (memq (process-status process) '(exit signal))
              (funcall (process-sentinel process) process "finished"))
            (run-at-time 65 nil
                         (lambda () (when (process-live-p process) (delete-process process))))
            "pending: MMS requested")
        (error
         (when (process-live-p process) (delete-process process))
         (when (buffer-live-p buffer) (kill-buffer buffer))
         "unknown:dbus-unavailable")))))

(defun emacsos-mms-initialize ()
  "Observe local daemon changes when MMS is configured; never start a daemon."
  (setq emacsos-mms-operation-function #'emacsos-mms-operation)
  (when (and (emacsos-mms-configured-p) (require 'dbus nil t)
             (null emacsos-mms--signals))
    (condition-case nil
        (dolist (signal '("MessageAdded" "MessageRemoved"))
          (push (dbus-register-signal :session "org.ofono.mms" nil
                                     "org.ofono.mms.Service" signal
                                     #'emacsos-mms--changed)
                emacsos-mms--signals))
      (error (message "MMS notifications unavailable; use Refresh")))))

(provide 'phone-mms)
;;; phone-mms.el ends here
