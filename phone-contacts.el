;;; phone-contacts.el --- Shared local contact display and selection -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'json)
(require 'subr-x)

(defvar emacsos-contacts-file nil
  "Local contacts YAML path, or nil to keep number-only display.")
(defvar emacsos-contacts--labels (make-hash-table :test #'equal))
(defvar emacsos-contacts--process nil)
(defvar emacsos-contacts--notice nil)
(defconst emacsos-contacts--helper
  (expand-file-name "phone-contacts.py" (file-name-directory (or load-file-name buffer-file-name))))

(defvar emacsos-contacts-changed-hook nil
  "Functions that repaint contact labels after a cache change.")

(defun emacsos-contacts-display (number)
  "Return an inert label with exact NUMBER, or NUMBER alone.
Unknown or ambiguous numbers never acquire a guessed name."
  (let* ((name (gethash number emacsos-contacts--labels))
         (text (if name (format "%s (%s)" name number) number)))
    (mapconcat
     (lambda (character)
       (cond ((eq character ?\\) "\\\\")
             ((or (< character 32) (<= 127 character 159)
                  (eq (get-char-code-property character 'general-category) 'Cf))
              (format "\\u{%04X}" character))
             (t (char-to-string character))))
     text "")))

(defun emacsos-contacts-read-number (prompt)
  "Read a contact's exact number or manual number with native completion.
Each candidate includes its number, so equal names and typed numbers require
an explicit choice.  Uncompleted input remains literal; never guess a number."
  (let (choices)
    (maphash (lambda (number _name)
               (push (cons (emacsos-contacts-display number) number) choices))
             emacsos-contacts--labels)
    (setq choices (sort choices (lambda (a b) (string-lessp (car a) (car b)))))
    (let* ((completion-ignore-case t)
           (input (completing-read prompt choices nil nil)))
      (or (cdr (assoc input choices)) input))))

(defun emacsos-contacts--finished (process _event)
  "Install display labels from the current bounded reader PROCESS."
  (when (memq (process-status process) '(exit signal))
    (unwind-protect
        (when (eq process emacsos-contacts--process)
          (setq emacsos-contacts--process nil
                emacsos-contacts--labels (make-hash-table :test #'equal)
                emacsos-contacts--notice "Contacts unavailable; showing numbers")
          (when (and (= (process-exit-status process) 0)
                     (not (process-get process 'overflow)))
            (condition-case nil
                (let ((labels (with-current-buffer (process-buffer process)
                                (goto-char (point-min))
                                (let ((json-object-type 'hash-table)) (json-read)))))
                  (setq emacsos-contacts--labels labels
                        emacsos-contacts--notice nil))
              (error nil)))
          (run-hooks 'emacsos-contacts-changed-hook))
      (when (buffer-live-p (process-buffer process))
        (kill-buffer (process-buffer process))))))

(defun emacsos-contacts-refresh ()
  "Reload configured local YAML asynchronously; never fetch or change Git."
  (interactive)
  (when (process-live-p emacsos-contacts--process)
    (delete-process emacsos-contacts--process))
  (setq emacsos-contacts--process nil
        emacsos-contacts--labels (make-hash-table :test #'equal)
        emacsos-contacts--notice nil)
  (when emacsos-contacts-file
    (let ((buffer (generate-new-buffer " *contacts*")) process)
      (condition-case nil
          (progn
            (setq process
                  (make-process
                   :name "emacsos-contacts" :buffer buffer :noquery t
                   :coding 'utf-8-unix :connection-type 'pipe
                   :sentinel #'ignore
                   :filter (lambda (proc text)
                             (when (buffer-live-p (process-buffer proc))
                               (with-current-buffer (process-buffer proc)
                                 (if (> (+ (buffer-size) (length text)) 262144)
                                     (progn (process-put proc 'overflow t)
                                            (delete-process proc))
                                   (insert text)))))
                   :command (list "python3" "-I" emacsos-contacts--helper)))
            (setq emacsos-contacts--process process)
            (process-send-string process (expand-file-name emacsos-contacts-file))
            (process-send-eof process)
            (set-process-sentinel process #'emacsos-contacts--finished)
            (when (memq (process-status process) '(exit signal))
              (emacsos-contacts--finished process "finished"))
            (run-at-time 3 nil (lambda ()
                                 (when (process-live-p process)
                                   (delete-process process)))))
        (error
         (setq emacsos-contacts--process nil
               emacsos-contacts--notice "Contacts unavailable; showing numbers")
         (when (process-live-p process) (delete-process process))
         (when (buffer-live-p buffer) (kill-buffer buffer))))))
  (run-hooks 'emacsos-contacts-changed-hook))


(provide 'phone-contacts)
;;; phone-contacts.el ends here
