;;; test-phone-usage.el --- Private activity boundaries -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'phone-usage)
(defconst usage-test-source
  (expand-file-name "../deploy/pinephone/openrc-usage"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defmacro usage-test-state (&rest body)
  `(let ((emacsos-usage--active nil) (emacsos-usage--last-input nil)
         (emacsos-usage--episode 0) (emacsos-usage--identity nil)
         (emacsos-usage--failed nil) (emacsos-usage--generation nil)
         (emacsos-usage--timer nil) (emacsos-usage--writer nil)
         (emacsos-usage--pending nil) events)
     ,@body))

(ert-deftest usage-typing-logs-a-burst-not-each-command ()
  (usage-test-state
   (cl-letf (((symbol-function 'emacsos-usage--event)
              (lambda (&rest event) (push event events))))
     (with-temp-buffer
       (add-hook 'pre-command-hook #'emacsos-usage--input)
       (unwind-protect (execute-kbd-macro "abc")
         (remove-hook 'pre-command-hook #'emacsos-usage--input))))
   (should (= (length events) 1))
   (should (equal (caar events) "activity-active"))
   (should (= (length (car events)) 3))))

(ert-deftest usage-touch-and-gesture-eligible-synthetic-f24-excluded ()
  (dolist (event '(?x (mouse-1) (touchscreen-begin) (emacsos-gesture . private-match)))
    (usage-test-state
     (let ((this-command 'ordinary-phone-command) (last-command-event event))
       (cl-letf (((symbol-function 'emacsos-usage--event)
                  (lambda (&rest entry) (push entry events))))
         (emacsos-usage--input)))
     (should (equal (caar events) "activity-active"))
     (should-not (string-match-p "private-match" (prin1-to-string events)))))
  (usage-test-state
   (dolist (event '(f24 (switch-frame synthetic-frame) focus-in))
     (let ((this-command 'ordinary-phone-command) (last-command-event event))
       (cl-letf (((symbol-function 'emacsos-usage--event)
                  (lambda (&rest entry) (push entry events))))
         (emacsos-usage--input))))
   (should-not events)))

(ert-deftest usage-delayed-idle-keeps-the-original-deadline ()
  (usage-test-state
   (setq emacsos-usage--active t emacsos-usage--last-input 10
         emacsos-usage--identity "1.1")
   (cl-letf (((symbol-function 'float-time) (lambda (&rest _) 1000))
             ((symbol-function 'emacsos-usage--event)
              (lambda (&rest entry) (push entry events))))
     (emacsos-usage--idle))
   (should (equal events '(("activity-idle" "1.1" 70))))
   (should-not emacsos-usage--active)))

(ert-deftest usage-input-after-a-stall-closes-old-burst-before-new ()
  (usage-test-state
   (setq emacsos-usage--active t emacsos-usage--last-input 10
         emacsos-usage--identity "1.1")
   (let ((this-command 'self-insert-command) (last-command-event ?x))
     (cl-letf (((symbol-function 'float-time) (lambda (&rest _) 100))
               ((symbol-function 'emacsos-usage--event)
                (lambda (&rest entry) (push entry events))))
       (emacsos-usage--input)))
   (should (equal (car (last events)) '("activity-idle" "1.1" 70)))
   (should (equal (caar events) "activity-active"))
   (should (= (caddar events) 100))))

(ert-deftest usage-start-installs-only-one-native-idle-timer ()
  (usage-test-state
   (let ((pre-command-hook nil) timer-arguments)
     (cl-letf (((symbol-function 'emacsos-usage--event) #'ignore)
               ((symbol-function 'run-with-idle-timer)
                (lambda (&rest arguments) (push arguments timer-arguments) 'test-timer)))
       (emacsos-usage-start)
       (emacsos-usage-start))
     (should (equal timer-arguments '((60 t emacsos-usage--idle))))
     (should (memq #'emacsos-usage--input pre-command-hook)))))

(ert-deftest usage-real-input-to-private-writer-is-ordered-and-content-free ()
  (usage-test-state
   (let* ((directory (make-temp-file "usage-ert-" t))
          (program (expand-file-name "writer.py" directory))
          (logs (expand-file-name "logs" directory))
          (source usage-test-source)
          (original (symbol-function 'make-process)))
     (unwind-protect
         (progn
           (with-temp-buffer
             (insert-file-contents source)
             (goto-char (point-min))
             (search-forward "DIRECTORY = Path('/var/lib/emacsos-lab/.local/state/emacsos-usage')")
             (replace-match (concat "DIRECTORY = Path(" (prin1-to-string logs) ")") t t)
             (write-region (point-min) (point-max) program nil 'silent))
           (cl-letf (((symbol-function 'make-process)
                      (lambda (&rest options)
                        (let ((command (plist-get options :command)))
                          (setq options
                                (plist-put options :command
                                           (mapcar (lambda (item)
                                                     (if (equal item "/usr/local/share/emacsos-openrc/usage")
                                                         program item)) command)))
                          (apply original options)))))
             (emacsos-usage--event "activity-startup")
             (emacsos-usage--event "activity-ready")
             (with-temp-buffer
               (add-hook 'pre-command-hook #'emacsos-usage--input)
               (unwind-protect (execute-kbd-macro "abc")
                 (remove-hook 'pre-command-hook #'emacsos-usage--input)))
             (let ((deadline (+ (float-time) 5)))
               (while (and (or emacsos-usage--writer emacsos-usage--pending)
                           (< (float-time) deadline))
                 (accept-process-output nil .05)))
             (should-not emacsos-usage--writer)
             (should-not emacsos-usage--pending))
           (let ((rows (with-temp-buffer
                         (insert-file-contents (expand-file-name "usage.jsonl" logs))
                         (mapcar (lambda (line) (json-parse-string line :object-type 'alist))
                                 (split-string (buffer-string) "\n" t)))))
             (should (equal (mapcar (lambda (row) (alist-get 'event row)) rows)
                            '("activity-startup" "activity-ready" "activity-active")))
             (dolist (row rows)
               (should-not (assq 'command row))
               (should-not (assq 'input row)))))
       (when (and emacsos-usage--writer (process-live-p emacsos-usage--writer))
         (delete-process emacsos-usage--writer))
       (delete-directory directory t)))))
