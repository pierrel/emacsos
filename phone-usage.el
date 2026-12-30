;;; phone-usage.el --- Private input-session estimates -*- lexical-binding: t; -*-

(defvar emacsos-usage--active nil)
(defvar emacsos-usage--last-input nil)
(defvar emacsos-usage--episode 0)
(defvar emacsos-usage--identity nil)
(defvar emacsos-usage--failed nil)
(defvar emacsos-usage--generation nil)
(defvar emacsos-usage--timer nil)
(defvar emacsos-usage--writer nil)
(defvar emacsos-usage--pending nil)

(defun emacsos-usage--drain ()
  "Serialize bounded, content-free transitions through the existing log writer."
  (when (and emacsos-usage--pending
             (not (and emacsos-usage--writer (process-live-p emacsos-usage--writer))))
    (let* ((entry (pop emacsos-usage--pending))
           (event (car entry)))
      (condition-case nil
          (setq emacsos-usage--writer
                (make-process
                 :name "emacsos-usage-event" :buffer nil :noquery t
                 :connection-type 'pipe
                 :command (append
                           (list "/usr/bin/timeout" "-s" "TERM" "-k" "1" "1"
                                 "/usr/bin/python3" "-I"
                                 "/usr/local/share/emacsos-openrc/usage" "event" event)
                           (when (nth 1 entry) (list (nth 1 entry) (number-to-string (nth 2 entry)))))
                 :sentinel (lambda (process _event)
                             (when (and (eq process emacsos-usage--writer)
                                        (memq (process-status process) '(exit signal)))
                               (unless (= (process-exit-status process) 0)
                                 (setq emacsos-usage--failed
                                       (min (or emacsos-usage--failed (float-time))
                                            (or (nth 2 entry) (float-time)))))
                               (setq emacsos-usage--writer nil)
                               (when (and emacsos-usage--failed emacsos-usage--pending
                                          (not (equal event "activity-gap")))
                                 (push (list "activity-gap" "0" emacsos-usage--failed) emacsos-usage--pending)
                                 (setq emacsos-usage--failed nil))
                               (emacsos-usage--drain)))))
        (error (setq emacsos-usage--pending nil
                     emacsos-usage--failed (or (nth 2 entry) (float-time))))))))

(defun emacsos-usage--event (event &optional identity when)
  "Queue only EVENT, burst IDENTITY and boundary WHEN; never input or contents."
  (when emacsos-usage--failed
    (push (list "activity-gap" "0" emacsos-usage--failed) emacsos-usage--pending)
    (setq emacsos-usage--failed nil))
  (setq emacsos-usage--pending
        (if (< (length emacsos-usage--pending) 8)
            (nconc emacsos-usage--pending (list (list event identity (or when (float-time)))))
          (list (list "activity-gap" "0"
                      (apply #'min (float-time) (mapcar #'caddr emacsos-usage--pending))))))
  (emacsos-usage--drain))

(defun emacsos-usage--finish (when)
  "Close the current burst at its observed boundary WHEN."
  (when emacsos-usage--active
    (setq emacsos-usage--active nil)
    (emacsos-usage--event "activity-idle" emacsos-usage--identity when)))

(defun emacsos-usage--eligible-event-p (event)
  "Accept ordinary input EVENT, excluding synthetic focus changes and F24."
  (let ((basic (or (event-basic-type event) (if (consp event) (car event) event))))
    (and (not (memq basic '(f24 F24)))
         (or (characterp event) (mouse-event-p event)
             (memq basic '(emacsos-gesture touchscreen-begin touchscreen-update touchscreen-end
                           mouse-1 mouse-2 mouse-3 wheel-up wheel-down
                           left right up down prior next home end backspace delete
                           insert return tab escape kp-enter))
             (and (symbolp basic)
                  (string-match-p "\\`f[0-9]+\\'" (symbol-name basic)))))))

(defun emacsos-usage--input ()
  "Track ordinary Emacs input in memory; log only burst boundaries."
  (when (and this-command last-command-event
             (not (eq this-command 'ignore))
             (emacsos-usage--eligible-event-p last-command-event))
    (let ((now (float-time))
          (generation
           (ignore-errors
             (with-temp-buffer
               (insert-file-contents "/run/emacsos-ui/power-generation")
               (buffer-string)))))
      (when (and emacsos-usage--active
                 (or (not (equal generation emacsos-usage--generation))
                     (>= (- now emacsos-usage--last-input) 60)))
        (emacsos-usage--finish (min now (+ emacsos-usage--last-input 60))))
      (setq emacsos-usage--generation generation emacsos-usage--last-input now)
      (unless emacsos-usage--active
        (setq emacsos-usage--active t
              emacsos-usage--episode (1+ emacsos-usage--episode)
              emacsos-usage--identity (format "%s.%s" (emacs-pid) emacsos-usage--episode))
        (emacsos-usage--event "activity-active" emacsos-usage--identity now)))))

(defun emacsos-usage--idle ()
  "Close at the last eligible input plus 60 seconds, even if this callback is late."
  (when (and emacsos-usage--active
             (>= (- (float-time) emacsos-usage--last-input) 60))
    (emacsos-usage--finish (+ emacsos-usage--last-input 60))))

(defun emacsos-usage-start ()
  "Record Emacs-only input sessions, excluding passive reading and call duration."
  (unless emacsos-usage--timer
    (setq emacsos-usage--active nil)
    (emacsos-usage--event "activity-startup")
    (emacsos-usage--event "activity-ready")
    (add-hook 'pre-command-hook #'emacsos-usage--input)
    (setq emacsos-usage--timer (run-with-idle-timer 60 t #'emacsos-usage--idle))))

(provide 'phone-usage)
;;; phone-usage.el ends here
