;;; preview.el --- Synthetic SMS/Assist comparison -*- lexical-binding: t -*-
;; Load only in an isolated Emacs or virtual phone with synthetic HOME.
;; M-x emacsos-parity-preview-sms, emacsos-parity-preview-assist or
;; emacsos-parity-preview-recipients; ordinary editing and C-Return still apply.
(require 'phone-sms-chat)
(require 'assist-web)
(defvar emacsos-parity-preview--dispatches nil)
(defvar emacsos-parity-preview--sms-result "sent")
(setq emacsos-parity-preview--dispatches nil
      emacsos-sms-operation-function
      (lambda (number body _completion)
        (push (list :number (copy-sequence number) :body (copy-sequence body))
              emacsos-parity-preview--dispatches)
        emacsos-parity-preview--sms-result))
;; This fixture records dispatches but never uses the modem or network.
(defconst emacsos-parity-preview--messages
  '("Meet at the library after lunch? There is room for everyone by the window."
    "Yes, I will bring the notes and meet you there at two."
    "Great. See you then!"))
(setq emacsos-contacts--labels (make-hash-table :test #'equal)
      emacsos-contacts--notice nil emacsos-sms-chat--notice nil
      emacsos-sms-chat--refresh-state nil)
(puthash "+12025550123" "Alex Example" emacsos-contacts--labels)
(puthash "+12025550124" "Sam Example" emacsos-contacts--labels)
(setq emacsos-sms-chat--records
      (cl-loop for text in emacsos-parity-preview--messages
               for index from 0
               collect (make-emacsos-sms-chat-record
                        :id (format "preview-%s" index) :number "+12025550123"
                        :body text :direction (if (= index 1) 'outgoing 'incoming)
                        :state (if (= index 1) 'sent 'received) :origin 'archive)))
(setq emacsos-sms-chat--records
      (append emacsos-sms-chat--records
              (list (make-emacsos-sms-chat-record
                     :id "preview-other" :number "+12025550124"
                     :body "Second synthetic conversation" :direction 'incoming))))
(defun emacsos-parity-preview-sms ()
  "Open the synthetic SMS conversation through its ordinary entry point."
  (interactive)
  (emacsos-sms-chat-open "+12025550123"))
(defun emacsos-parity-preview-recipients ()
  "Open the ordinary synthetic SMS recipient catalog."
  (interactive)
  (emacsos-sms-chat-catalog))
(defun emacsos-parity-preview-assist ()
  "Show the same text through the real Assist snapshot renderer, offline."
  (interactive)
  (let ((buffer (get-buffer-create "*Assist parity preview*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'emacsos-assist-web-mode)
        (emacsos-assist-web-mode)
        (setq-local emacsos-assist-web-cache-directory
                    (make-temp-file "assist-parity-preview-" t)))
      (emacsos-assist-web--render
       `((thread . ((id . "parity-preview") (description . "Alex Example")
                    (status . "ready") (workspace . ((repo_label . "Preview")))))
         (messages . ,(cl-loop for text in emacsos-parity-preview--messages
                              for index from 0
                              collect `((id . ,(format "m%s" index))
                                        (role . ,(if (= index 1) "user" "assistant"))
                                        (state . "final") (text . ,text)))))))
    (if (fboundp 'emacsos--target)
        (set-window-buffer (emacsos--target) buffer)
      (switch-to-buffer buffer))))

(defun emacsos-parity-preview-unknown ()
  "Add a fictional unknown outcome for testing C-c m a without transport."
  (interactive)
  (setq emacsos-sms-chat--records
        (append emacsos-sms-chat--records
                (list (make-emacsos-sms-chat-record
                       :id "preview-unknown" :number "+12025550123"
                       :body "Delivery not confirmed; do not resend."
                       :direction 'outgoing :state 'unknown :origin 'local))))
  (emacsos-sms-chat-open "+12025550123"))
