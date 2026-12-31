;;; test-sms.el --- Tests for confirmed outbound SMS -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'phone-sms)
(defvar emacsos--btn-label-scale 0.8)
(defvar test-sms--window-buffer nil)

(defmacro test-sms--with-ui (&rest body)
  "Run BODY with one fake phone target and isolated global SMS state."
  (declare (indent 0))
  `(let ((test-sms--window-buffer (get-buffer-create "test-sms-home"))
         (emacsos-sms--state nil)
         (emacsos-sms--number nil)
         (emacsos-sms--recipients nil)
         (emacsos-mms-operation-function nil)
         (emacsos-sms--body nil)
         (emacsos-sms--detail nil)
         (emacsos-sms--previous-buffer nil)
         (emacsos-sms--next-proposal-id 0)
         (emacsos-sms--proposal-id nil)
         (emacsos-sms--context nil)
         (emacsos-sms--confirm-id nil)
         (emacsos-sms--confirm-timer nil)
         (emacsos-sms--skip-next-post-command-disarm nil)
         (emacsos-sms-lifecycle-functions nil)
         (emacsos-sms-operation-function nil))
     (cl-letf (((symbol-function 'emacsos--target) (lambda () 'window))
               ((symbol-function 'window-buffer)
                (lambda (&rest _) test-sms--window-buffer))
               ((symbol-function 'set-window-buffer)
                (lambda (_window buffer &rest _)
                  (setq test-sms--window-buffer buffer)))
               ((symbol-function 'emacsos-sms--rerender) #'ignore)
               ((symbol-function 'run-at-time)
                (lambda (&rest _) 'test-sms-timer))
               ((symbol-function 'timerp)
                (lambda (value) (eq value 'test-sms-timer)))
               ((symbol-function 'cancel-timer) #'ignore))
       (unwind-protect
           (progn ,@body)
         (dolist (name '("test-sms-home" "*SMS*"))
           (when (get-buffer name) (kill-buffer name)))))))

(ert-deftest emacsos-sms-stages-exact-message-without-sending ()
  (test-sms--with-ui
    (let ((emacsos-sms-operation-function
           (lambda (&rest _) (error "must not send while staging"))))
      (should (equal (emacsos-send-message "+14155550123" "Hi “Ana” 👋")
                     "confirmation-required: confirm on phone"))
      (should (eq emacsos-sms--state 'proposed))
      (should (equal emacsos-sms--number "+14155550123"))
      (should (equal emacsos-sms--body "Hi “Ana” 👋"))
      (with-current-buffer "*SMS*"
        (should (string-match-p "Hi “Ana” 👋" (buffer-string)))))))

(ert-deftest emacsos-sms-lifecycle-is-ordered-copied-and-observer-isolated ()
  (test-sms--with-ui
    (let (events completion)
      (setq emacsos-sms-operation-function
            (lambda (_number _body done)
              (setq completion done)
              "pending: SMS requested")
            emacsos-sms-lifecycle-functions
            (list (lambda (event)
                    (setf (plist-get event :body) "mutated")
                    (error "observer failure"))
                  (lambda (event) (push event events))))
      (emacsos-send-message "+14155550123" "exact" 42)
      (emacsos-sms--send-tap)
      (emacsos-sms--post-command-disarm)
      (emacsos-sms--send-tap)
      (funcall completion "sent")
      (setq events (nreverse events))
      (should (equal (mapcar (lambda (event) (plist-get event :event)) events)
                     '(staged sending terminal)))
      (should (equal (mapcar (lambda (event) (plist-get event :body)) events)
                     '("exact" "exact" "exact")))
      (should (equal (mapcar (lambda (event) (plist-get event :context)) events)
                     '(42 42 42))))))

(ert-deftest emacsos-sms-owner-change-makes-in-flight-send-stably-unknown ()
  (test-sms--with-ui
    (let (completion)
      (setq emacsos-sms-operation-function
            (lambda (_number _body done)
              (setq completion done)
              "pending: SMS requested"))
      (emacsos-send-message "+14155550123" "exact")
      (emacsos-sms--send-tap)
      (emacsos-sms--post-command-disarm)
      (emacsos-sms--send-tap)
      (emacsos-sms--on-owner-changed ":1.old" ":1.new" 4)
      (should (eq emacsos-sms--state 'unknown))
      (should (string-match-p "restarted" emacsos-sms--detail))
      (funcall completion "sent")
      (should (eq emacsos-sms--state 'unknown))
      (should (string-prefix-p
               "error: dismiss unknown"
               (emacsos-send-message "+14155550124" "next"))))))

(ert-deftest emacsos-sms-ui-failure-discards-staged-context ()
  (test-sms--with-ui
    (let (events)
      (setq emacsos-sms-lifecycle-functions
            (list (lambda (event) (push (plist-get event :event) events))))
      (cl-letf (((symbol-function 'emacsos--target) #'ignore))
        (should (equal (emacsos-send-message "+14155550123" "exact" 7)
                       "error: SMS UI unavailable")))
      (should (equal (nreverse events) '(staged discarded)))
      (should-not emacsos-sms--state)
      (should-not emacsos-sms--context))))

(ert-deftest emacsos-sms-acknowledge-is-local-and-unblocks-staging ()
  (test-sms--with-ui
    (let (events)
      (setq emacsos-sms-lifecycle-functions
            (list (lambda (event) (push (plist-get event :event) events))))
      (emacsos-send-message "+14155550123" "uncertain" 9)
      (setq emacsos-sms--state 'unknown)
      (emacsos-sms-acknowledge)
      (should-not emacsos-sms--state)
      (should (memq 'acknowledged events))
      (should (equal (emacsos-send-message "+14155550124" "next")
                     "confirmation-required: confirm on phone")))))

(ert-deftest emacsos-sms-rejects-invalid-input ()
  (test-sms--with-ui
    (should (string-prefix-p "error:" (emacsos-send-message "Ana" "hi")))
    (should (string-prefix-p "error:" (emacsos-send-message "+14155550123" "")))
    (should (string-prefix-p
             "error:"
             (emacsos-send-message "+14155550123"
                                  (make-string 4097 ?a))))
    (should-not emacsos-sms--state)))

(ert-deftest emacsos-sms-interactive-validation-error-is-visible ()
  (test-sms--with-ui
    (let ((answers '("Ana" "hi")) shown)
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _) (pop answers)))
                ((symbol-function 'message)
                 (lambda (format-string &rest args)
                   (setq shown (apply #'format format-string args)))))
        (should (equal (call-interactively #'emacsos-send-message)
                       "error: invalid number"))
        (should (equal shown "error: invalid number"))))))

(ert-deftest emacsos-sms-preview-exposes-control-characters ()
  (test-sms--with-ui
    (emacsos-send-message
     "+14155550123"
     (concat "left\tline\n" (string #x202e #x200c) "right"))
    (with-current-buffer "*SMS*"
      (let ((text (buffer-string)))
        (should (string-match-p
                 (regexp-quote "left\\u{0009}line\\u{000A}\\u{202E}\\u{200C}right")
                 text))
        (should-not
         (string-match-p "[\t\n]"
                         (substring text (string-match "left" text))))))))

(ert-deftest emacsos-sms-preview-cannot-collide-with-literal-escape-text ()
  (should-not
   (equal (emacsos-sms--preview-body "\\u{202E}")
          (emacsos-sms--preview-body (string #x202e))))
  (should (equal (emacsos-sms--preview-body "\\u{202E}")
                 "\\\\u{202E}"))
  (should (equal (emacsos-sms--preview-body (string #x202e))
                 "\\u{202E}")))

(ert-deftest emacsos-sms-two-taps-send-once ()
  (test-sms--with-ui
    (let (requests completion)
      (setq emacsos-sms-operation-function
            (lambda (number body done)
              (push (list number body) requests)
              (setq completion done)
              "pending: SMS requested"))
      (emacsos-send-message "+14155550123" "exact text")
      (emacsos-sms--send-tap)
      (should-not requests)
      (emacsos-sms--post-command-disarm)
      (emacsos-sms--send-tap)
      (should (equal requests '(("+14155550123" "exact text"))))
      (should (eq emacsos-sms--state 'sending))
      (funcall completion "sent")
      (should (eq emacsos-sms--state 'sent))
      (with-current-buffer "*SMS*"
        (should (string-match-p "Modem accepted" (buffer-string)))))))

(ert-deftest emacsos-sms-unrelated-command-disarms ()
  (test-sms--with-ui
    (emacsos-send-message "+14155550123" "hi")
    (emacsos-sms--send-tap)
    (emacsos-sms--post-command-disarm) ; skip the arming command itself
    (emacsos-sms--post-command-disarm) ; next command disarms
    (should-not emacsos-sms--confirm-id)
    (should (eq emacsos-sms--state 'proposed))))

(ert-deftest emacsos-sms-confirmation-expires ()
  (test-sms--with-ui
    (emacsos-send-message "+14155550123" "hi")
    (emacsos-sms--send-tap)
    (let ((proposal-id emacsos-sms--proposal-id))
      (emacsos-sms--expire-confirm proposal-id)
      (should-not emacsos-sms--confirm-id)
      (should (eq emacsos-sms--state 'proposed)))))

(ert-deftest emacsos-sms-restage-invalidates-first-tap ()
  (test-sms--with-ui
    (emacsos-send-message "+14155550123" "first")
    (emacsos-sms--send-tap)
    (let ((old emacsos-sms--proposal-id))
      (emacsos-send-message "+14155550124" "second")
      (should-not (equal emacsos-sms--proposal-id old))
      (should-not emacsos-sms--confirm-id)
      (should (equal emacsos-sms--body "second")))))

(ert-deftest emacsos-sms-hidden-proposal-cannot-confirm ()
  (test-sms--with-ui
    (emacsos-send-message "+14155550123" "hi")
    (emacsos-sms--send-tap)
    (setq test-sms--window-buffer (get-buffer-create "elsewhere"))
    (emacsos-sms--send-tap)
    (should-not emacsos-sms--confirm-id)
    (should (eq emacsos-sms--state 'proposed))
    (kill-buffer "elsewhere")))

(ert-deftest emacsos-sms-leave-and-return-requires-two-new-taps ()
  (test-sms--with-ui
    (let (requests)
      (setq emacsos-sms-operation-function
            (lambda (number body _done)
              (push (list number body) requests)
              "pending: SMS requested"))
      (emacsos-send-message "+14155550123" "hi")
      (emacsos-sms--send-tap)
      (emacsos-sms--post-command-disarm)
      (let ((sms-buffer test-sms--window-buffer)
            (elsewhere (get-buffer-create "test-sms-interruption")))
        (setq test-sms--window-buffer elsewhere)
        (emacsos-sms--window-buffer-changed)
        (should-not emacsos-sms--confirm-id)
        (setq test-sms--window-buffer sms-buffer)
        (emacsos-sms--send-tap)
        (should emacsos-sms--confirm-id)
        (should-not requests)
        (kill-buffer elsewhere)))))

(ert-deftest emacsos-sms-killed-proposal-is-cancelled ()
  (test-sms--with-ui
    (emacsos-send-message "+14155550123" "hi")
    (emacsos-sms--send-tap)
    (kill-buffer "*SMS*")
    (should-not emacsos-sms--state)
    (should-not emacsos-sms--confirm-id)))

(ert-deftest emacsos-sms-cancel-and-done-restore-previous-buffer ()
  (test-sms--with-ui
    (let ((home test-sms--window-buffer))
      (emacsos-send-message "+14155550123" "cancel me")
      (emacsos-sms--cancel)
      (should (eq test-sms--window-buffer home))
      (setq emacsos-sms-operation-function
            (lambda (_number _body _done) "sent"))
      (emacsos-send-message "+14155550123" "send me")
      (emacsos-sms--send-tap)
      (emacsos-sms--post-command-disarm)
      (emacsos-sms--send-tap)
      (should (eq emacsos-sms--state 'sent))
      (emacsos-sms--dismiss)
      (should (eq test-sms--window-buffer home))
      (should-not emacsos-sms--state))))

(ert-deftest emacsos-sms-restage-restores-the-current-origin-buffer ()
  (test-sms--with-ui
    (let ((second-origin (get-buffer-create "test-sms-second-origin")))
      (unwind-protect
          (progn
            (emacsos-send-message "+14155550123" "first")
            (setq emacsos-sms--state 'sent
                  test-sms--window-buffer second-origin)
            (emacsos-send-message "+14155550124" "second")
            (emacsos-sms--cancel)
            (should (eq test-sms--window-buffer second-origin)))
        (when (buffer-live-p second-origin) (kill-buffer second-origin))))))

(ert-deftest emacsos-sms-stale-completion-cannot-change-new-result ()
  (test-sms--with-ui
    (let (first-completion)
      (setq emacsos-sms-operation-function
            (lambda (_number _body done)
              (setq first-completion done)
              "pending: SMS requested"))
      (emacsos-send-message "+14155550123" "hi")
      (emacsos-sms--send-tap)
      (emacsos-sms--post-command-disarm)
      (emacsos-sms--send-tap)
      (funcall first-completion "not-sent:no-modem")
      (should (eq emacsos-sms--state 'failed))
      (let ((old-id emacsos-sms--proposal-id))
        (emacsos-send-message "+14155550124" "new")
        (funcall first-completion "sent")
        (should-not (equal emacsos-sms--proposal-id old-id))
        (should (eq emacsos-sms--state 'proposed))))))

(ert-deftest emacsos-sms-unknown-result-must-be-dismissed-before-restaging ()
  (test-sms--with-ui
    (emacsos-send-message "+14155550123" "uncertain")
    (setq emacsos-sms--state 'unknown
          emacsos-sms--detail "Reason: send-failed")
    (let ((proposal-id emacsos-sms--proposal-id))
      (should (equal
               (emacsos-send-message "+14155550124" "new")
               "error: dismiss unknown message status before staging another message"))
      (should (equal emacsos-sms--proposal-id proposal-id))
      (should (equal emacsos-sms--body "uncertain"))
      (should (equal emacsos-sms--detail "Reason: send-failed")))))

(ert-deftest emacsos-sms-hidden-completion-does-not-steal-target ()
  (test-sms--with-ui
    (let (completion)
      (setq emacsos-sms-operation-function
            (lambda (_number _body done)
              (setq completion done)
              "pending: SMS requested"))
      (emacsos-send-message "+14155550123" "hi")
      (emacsos-sms--send-tap)
      (emacsos-sms--post-command-disarm)
      (emacsos-sms--send-tap)
      (let ((elsewhere (get-buffer-create "elsewhere")))
        (setq test-sms--window-buffer elsewhere)
        (funcall completion "sent")
        (should (eq test-sms--window-buffer elsewhere))
        (should (eq emacsos-sms--state 'sent))
        (with-current-buffer "*SMS*"
          (should (string-prefix-p "Sent" (buffer-string))))
        (emacsos-sms-show-status)
        (should (eq test-sms--window-buffer (get-buffer "*SMS*")))
        (emacsos-sms--dismiss)
        (should (eq test-sms--window-buffer elsewhere))
        (kill-buffer elsewhere)))))

(ert-deftest emacsos-sms-invalid-terminal-result-is-unknown ()
  (test-sms--with-ui
    (let (completion)
      (setq emacsos-sms-operation-function
            (lambda (_number _body done)
              (setq completion done)
              "pending: SMS requested"))
      (emacsos-send-message "+14155550123" "hi")
      (emacsos-sms--send-tap)
      (emacsos-sms--post-command-disarm)
      (emacsos-sms--send-tap)
      (funcall completion "sent\nextra")
      (should (eq emacsos-sms--state 'unknown)))))

(provide 'test-sms)
(ert-deftest emacsos-mms-proposal-copies-every-recipient-string ()
  (test-sms--with-ui
   (let* ((recipient (copy-sequence "+12025550101"))
          (recipients (list recipient "+12025550102")) sent)
     (setq emacsos-mms-operation-function
           (lambda (numbers _body done)
             (setq sent numbers)
             (funcall done "sent")
             "pending: synthetic"))
     (emacsos-send-mms recipients "hello")
     (aset recipient (1- (length recipient)) ?9)
     (should (equal emacsos-sms--recipients '("+12025550101" "+12025550102")))
     (emacsos-sms--send-tap)
     (emacsos-sms--post-command-disarm)
     (emacsos-sms--send-tap)
     (should (equal sent '("+12025550101" "+12025550102"))))))

;;; test-sms.el ends here

(ert-deftest emacsos-mms-invalid-restage-disarms-previous-proposal ()
  (test-sms--with-ui
   (emacsos-send-mms '("+12025550101" "+12025550102") "first")
   (emacsos-sms--send-tap)
   (should emacsos-sms--confirm-id)
   (with-current-buffer "*SMS*" (should (string-prefix-p "MMS\n" (buffer-string))))
   (should (string-prefix-p "error:" (emacsos-send-mms '("invalid") "second")))
   (should-not emacsos-sms--confirm-id)))

(ert-deftest emacsos-mms-terminal-notification-keeps-its-transport-label ()
  (let ((emacsos-sms--recipients '("+12025550101")) recorded)
    (cl-letf (((symbol-function 'emacsos-notifications--record)
               (lambda (&rest value) (setq recorded value))))
      (emacsos-sms--notification '(:event terminal :state unknown :proposal-id "fixture"))
      (should (eq (car recorded) 'mms))
      (should (equal (cadr recorded) "MMS status unknown; do not resend."))
      (setq emacsos-sms--recipients nil)
      (emacsos-sms--notification '(:event terminal :state failed :proposal-id "sms"))
      (should (eq (car recorded) 'sms))
      (should (equal (cadr recorded) "SMS not sent.")))))

(ert-deftest emacsos-sms-native-pointer-down-does-not-consume-confirmation ()
  "Pin the native down-command then completed Send-button event sequence."
  (test-sms--with-ui
    (let (sent)
      (setq emacsos-sms-operation-function
            (lambda (number body _completion)
              (push (list number body) sent) "sent"))
      (emacsos-send-message "+14155550123" "exact body")
      (emacsos-sms--send-tap)
      (emacsos-sms--post-command-disarm)
      (let ((this-command 'mouse-drag-region)
            (last-command-event '(down-mouse-1)))
        (emacsos-sms--post-command-disarm))
      (should emacsos-sms--confirm-id)
      (should-not sent)
      (emacsos-sms--send-tap)
      (should (equal sent '(("+14155550123" "exact body")))))))

(ert-deftest emacsos-sms-completed-drag-still-disarms ()
  (test-sms--with-ui
    (emacsos-send-message "+14155550123" "exact body")
    (emacsos-sms--send-tap)
    (emacsos-sms--post-command-disarm)
    (let ((this-command 'mouse-set-region)
          (last-command-event '(drag-mouse-1)))
      (emacsos-sms--post-command-disarm))
    (should-not emacsos-sms--confirm-id)))
