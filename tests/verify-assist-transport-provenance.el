;;; verify-assist-transport-provenance.el --- Compare exact transport sources -*- lexical-binding: t -*-

(require 'cl-lib)
(require 'json)
(require 'subr-x)

(defun provenance--revision (revision)
  "Resolve REVISION to the exact commit recorded in the receipt."
  (with-temp-buffer
    (unless (zerop (process-file "git" nil t nil "rev-parse" "--verify" "--end-of-options"
                                (concat revision "^{commit}")))
      (error "Cannot resolve %s" revision))
    (string-trim (buffer-string))))

(defun provenance--blob (revision name)
  "Read NAME's exact Git blob at REVISION without filters or a shell."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((coding-system-for-read 'binary))
      (unless (zerop (process-file "git" nil t nil "cat-file" "blob"
                                  (concat revision ":" name)))
        (error "Cannot read %s:%s" revision name)))
    (buffer-string)))

(defun provenance--forms (bytes)
  "Read top-level named forms from UTF-8 source BYTES without evaluating it."
  (let ((forms (make-hash-table :test #'equal)))
    (with-temp-buffer
      (insert (decode-coding-string bytes 'utf-8-unix))
      (goto-char (point-min))
      (condition-case nil
          (while t
            (let ((form (read (current-buffer))))
              (when (and (memq (car-safe form) '(defun defvar defvar-local defconst defcustom define-derived-mode))
                         (symbolp (cadr form)))
                (puthash (symbol-name (cadr form)) form forms))
              (when (memq (car-safe form) '(put add-hook))
                (puthash (prin1-to-string form) form forms))))
        (end-of-file nil)))
    forms))

(let* ((source (provenance--revision (or (pop command-line-args-left) (error "Supply PR revision"))))
       (composition (provenance--revision (or (pop command-line-args-left) (error "Supply composition revision"))))
       (left (provenance--blob source "assist-web.el"))
       (right (provenance--blob composition "assist-web.el"))
       (left-forms (provenance--forms left))
       (right-forms (provenance--forms right))
       (names '("emacsos-assist-web-max-concurrent-requests" "emacsos-assist-web--max-concurrent-streams"
                "emacsos-assist-web--stream-buffers" "emacsos-assist-web--stream-generation"
                "emacsos-assist-web--stream-starting-p" "emacsos-assist-web--stream-evicted-p"
                "emacsos-assist-web--requests" "emacsos-assist-web--stream-cleanup"
                "emacsos-assist-web--observe-run" "emacsos-assist-web--reserve-stream"
                "emacsos-assist-web--note-view" "emacsos-assist-web--sync-active-surface"
                "emacsos-assist-web--observe-thread" "emacsos-assist-web--buffer-killed"
                "emacsos-assist-web-mode"))
       (names (append names
                      (mapcar #'prin1-to-string
                              '((put 'emacsos-assist-web--stream-starting-p 'permanent-local t)
                                (put 'emacsos-assist-web--stream-generation 'permanent-local t)
                                (add-hook 'buffer-list-update-hook #'emacsos-assist-web--note-view)
                                (add-hook 'window-selection-change-functions #'emacsos-assist-web--note-view)))))
       (names (append names
                      (when (gethash "emacsos-assist-web--buffer-kill-query" left-forms)
                        '("emacsos-assist-web--buffer-kill-query"
                          "(put 'emacsos-assist-web--buffer-killed 'permanent-local-hook t)"
                          "(put 'emacsos-assist-web--buffer-kill-query 'permanent-local-hook t)"))))
       (matches (mapcar (lambda (name)
                         (let ((a (gethash name left-forms)) (b (gethash name right-forms)))
                           (unless (and a b (equal a b))
                             (error "Transport definition differs: %s" name))
                           name)) names)))
  (princ (json-encode
          `((source . ,source) (composition . ,composition)
            (assist_web_source_sha256 . ,(secure-hash 'sha256 left))
            (assist_web_composition_sha256 . ,(secure-hash 'sha256 right))
            (chat_source_sha256 . ,(secure-hash 'sha256 (provenance--blob source "chat.el")))
            (chat_composition_sha256 . ,(secure-hash 'sha256 (provenance--blob composition "chat.el")))
            (matching_transport_definitions . ,(vconcat matches))
            (request_overlap . "--request is intentionally checked separately against the documented integration delta")))))
