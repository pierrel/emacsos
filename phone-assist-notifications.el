;;; phone-assist-notifications.el --- Consume reasoned Assist phone alerts -*- lexical-binding: t; -*-
(require 'assist-web)
(require 'phone-notifications)

(defvar emacsos-phone-notifications--owner nil)
(defvar emacsos-phone-notifications--timer nil)

(defun emacsos-phone-notifications--valid-alert-id-p (id)
  "Accept only an opaque 32-character hexadecimal alert ID."
  (and (stringp id) (string-match-p "\\`[0-9a-f]\\{32\\}\\'" id)))

(defun emacsos-phone-notifications--valid-alert-p (alert)
  "Accept only bounded identifiers and a display-safe reason from Assist."
  (let ((id (alist-get 'id alert)) (reason (alist-get 'reason alert)))
    (and (emacsos-assist-web--valid-id-p (alist-get 'thread_id alert))
         (emacsos-phone-notifications--valid-alert-id-p id)
         (emacsos-notifications-valid-reason-p reason))))

(defun emacsos-phone-notifications--consume (alerts owner &optional active)
  "Handle ALERTS serially for poll OWNER, then release it.
ACTIVE maps each emitted thread to its complete current pending identity set."
  (when (eq owner emacsos-phone-notifications--owner)
    (if (null alerts)
        (setq emacsos-phone-notifications--owner nil)
      (condition-case nil
          (let* ((alert (car alerts))
                 (tid (alist-get 'thread_id alert))
                 (id (alist-get 'id alert))
                 (reason (alist-get 'reason alert))
                 (approval (eq (alist-get 'approval alert) t))
                 (ids (and approval (alist-get (intern tid) active)))
                 (name (format "%s/%s.json" (if approval "phone-approval-notifications" "phone-notifications") tid))
                 (previous (emacsos-assist-web--read-cache name)))
            ;; An unreadable existing receipt is not evidence of a new alert.
            (when (and (not approval) (file-exists-p (emacsos-assist-web--cache-path name))
                       (not (emacsos-phone-notifications--valid-alert-id-p (alist-get 'id previous))))
              (error "Phone alert receipt unavailable"))
            (when approval
              (unless (and (listp ids) (member id ids)
                           (seq-every-p #'emacsos-phone-notifications--valid-alert-id-p ids))
                (error "Approval notification identities unavailable"))
              (when (and (file-exists-p (emacsos-assist-web--cache-path name))
                         (not (and (assq 'ids previous) (consp (alist-get 'ids previous))
                                   (seq-every-p #'emacsos-phone-notifications--valid-alert-id-p (alist-get 'ids previous)))))
                (error "Approval notification receipt unavailable")))
            (unless (if approval (member id (alist-get 'ids previous))
                      (equal (alist-get 'id previous) id))
              (emacsos-notifications--record
               'assist reason "recorded" id
               (when approval `((thread_id . ,tid) (id . ,id)))
               (alist-get 'created_at alert))
              (unless (emacsos-assist-web--try-write-cache
                       name (if approval
                                `((ids . ,(cons id (seq-intersection (alist-get 'ids previous) ids #'equal))))
                              `((id . ,id))))
                (error "Phone alert receipt could not be saved"))
              ;; The durable per-thread receipt owns at-most-once attempts;
              ;; the bounded display journal is not deduplication authority.
              (emacsos-notifications-feedback 'assist reason id))
            (emacsos-assist-web--request
             "POST" (format "notifications/%s/%s/ack" tid id) nil
             (lambda (_value _problem)
               ;; A failed ACK is retried by a later poll, without another buzz.
               (emacsos-phone-notifications--consume (cdr alerts) owner active))))
        (error
         (setq emacsos-notifications--source-unavailable t)
         (force-mode-line-update t)
         (message "Assist phone alert unavailable; no unrecorded vibration requested.")
         (emacsos-phone-notifications--consume (cdr alerts) owner active))))))

(defun emacsos-phone-notifications--buffer-killed ()
  "Release the poll owner when its hidden request buffer is retired."
  (setq emacsos-phone-notifications--owner nil))

(defun emacsos-phone-notifications-poll ()
  "Read pending Assist alerts without overlapping poll/ACK callbacks."
  (interactive)
  (unless emacsos-phone-notifications--owner
    (let ((owner (list 'poll))
          (buffer (get-buffer-create " *Assist phone notifications*")))
      (setq emacsos-phone-notifications--owner owner)
      (with-current-buffer buffer
        (add-hook 'kill-buffer-hook #'emacsos-phone-notifications--buffer-killed nil t)
        (condition-case nil
            (emacsos-assist-web--request
             "GET" "notifications" nil
             (lambda (value problem)
               (when (eq owner emacsos-phone-notifications--owner)
                 (condition-case nil
                     (let ((alerts (alist-get 'notifications value)))
                       (if (or problem (not (listp alerts)) (> (length alerts) 16)
                               (not (seq-every-p #'emacsos-phone-notifications--valid-alert-p alerts)))
                           (error "Invalid phone alert response")
                         (setq emacsos-notifications--source-unavailable
                               (eq (alist-get 'unavailable value) t))
                         (force-mode-line-update t)
                         (when emacsos-notifications--source-unavailable
                           (message "Some approval status is unavailable."))
                         (emacsos-phone-notifications--consume alerts owner (alist-get 'approval_ids value))))
                   (error
                    (when (eq owner emacsos-phone-notifications--owner)
                      (setq emacsos-phone-notifications--owner nil))
                    (setq emacsos-notifications--source-unavailable t)
                    (force-mode-line-update t)
                    (message "Assist phone alerts unavailable."))))))
          (error (setq emacsos-phone-notifications--owner nil
                       emacsos-notifications--source-unavailable t)
                 (force-mode-line-update t)
                 (message "Assist phone alerts unavailable.")))))))

(defun emacsos-phone-notifications-open-approval (target)
  "Open TARGET through fresh authoritative approval discovery, never submit a decision."
  (let ((tid (alist-get 'thread_id target)) (id (alist-get 'id target)))
    (unless (and (emacsos-assist-web--valid-id-p tid)
                 (emacsos-phone-notifications--valid-alert-id-p id))
      (user-error "Invalid approval notification target"))
    (emacsos-assist-web--show-thread `((id . ,tid) (description . "Approval") (repo_label . "Loading")))
    (let ((source (emacsos-assist-web--thread-buffer tid)))
      (with-current-buffer source
        (emacsos-assist-web-review-approval source id)))))

(defun emacsos-phone-notifications-start ()
  "Start the phone UI's single bounded attention poller."
  (unless (timerp emacsos-phone-notifications--timer)
    (setq emacsos-phone-notifications--timer
          (run-at-time 0 30 #'emacsos-phone-notifications-poll))))

(provide 'phone-assist-notifications)
;;; phone-assist-notifications.el ends here
