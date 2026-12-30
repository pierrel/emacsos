;;; test-gestures.el --- Native gesture integration -*- lexical-binding: t; -*-
(require 'ert)
(require 'os)
(require 'org)

(defun emacsos-test-gesture-position (point &optional window)
  "Construct a text position for POINT in WINDOW, without a display server."
  (list (or window (selected-window)) point '(10 . 10) 0 nil point '(0 . 0)))

(defun emacsos-test-gesture-translate (start end &optional canceled)
  "Translate raw native touch from START to END, optionally CANCELED."
  (let* ((current-key-remap-sequence
          (vector (list 'touchscreen-begin (cons 1 start))))
         (events (list (list 'touchscreen-end (cons 1 end) canceled)))
         (touch-screen-current-tool nil)
         (touch-screen-aux-tool nil)
         (touch-screen-current-timer nil))
    (cl-letf (((symbol-function 'read-event) (lambda (&rest _) (pop events))))
      (touch-screen-translate-touch nil))))

(defmacro emacsos-test-with-gestures (&rest body)
  "Run BODY with a fresh visible Org buffer and native gesture mode."
  `(save-window-excursion
     (with-temp-buffer
       (switch-to-buffer (current-buffer))
       (org-mode)
       (emacsos-gesture-mode 1)
       (unwind-protect (progn ,@body)
         (emacsos-gesture-mode -1)))))

(defun emacsos-test-gesture-run (start end)
  "Deliver native touch START through END and its resulting command."
  (let* ((keys (emacsos-test-gesture-translate
                (emacsos-test-gesture-position start)
                (emacsos-test-gesture-position end)))
         (last-input-event (aref keys 0)))
    (call-interactively (key-binding keys) nil keys)
    keys))

(ert-deftest emacsos-gesture-native-tap-folds-same-heading ()
  (emacsos-test-with-gestures
   (insert "* Heading\nBody\n** Child\nChild body\n* Next\nOther\n")
   (goto-char 1)
   (should-not (org-fold-folded-p 11))
   (should (eq (caar (append (emacsos-test-gesture-run 3 6) nil)) 'emacsos-gesture))
   (should (org-fold-folded-p 11))
   (emacsos-test-gesture-run 3 6)
   (should-not (org-fold-folded-p 11))
   (should-not (org-fold-folded-p 26))
   (should (eq (caar (append (emacsos-test-gesture-translate
                             (emacsos-test-gesture-position 3)
                             (emacsos-test-gesture-position 37)) nil)) 'mouse-1))))

(ert-deftest emacsos-gesture-native-tap-checkbox-and-different-targets ()
  (emacsos-test-with-gestures
   (insert "* Heading\n- [ ] One\n- [ ] Two\n")
   (emacsos-test-gesture-run 13 14)
   (should (string-match-p "\\[X\\] One" (buffer-string)))
   (dolist (positions '((3 13) (13 23) (3 21)))
     (let ((keys (emacsos-test-gesture-translate
                  (emacsos-test-gesture-position (car positions))
                  (emacsos-test-gesture-position (cadr positions)))))
       (should (eq (caar (append keys nil)) 'mouse-1))))))

(ert-deftest emacsos-gesture-rejected-canceled-and-unhandled-native-fallback ()
  (emacsos-test-with-gestures
   (insert "Plain prose\n")
   (should (equal (emacsos-gesture-recognize '(touchscreen-begin)) '(incomplete)))
   (should (equal (emacsos-gesture-recognize '(key)) '(rejected)))
   (let* ((position (emacsos-test-gesture-position 3))
          (disabled (progn (emacsos-gesture-mode -1)
                           (emacsos-test-gesture-translate position position)))
          (enabled (progn (emacsos-gesture-mode 1)
                          (emacsos-test-gesture-translate position position))))
     (should (equal disabled enabled))
     (should (equal (emacsos-test-gesture-translate position position t) "")))))

(ert-deftest emacsos-gesture-dispatch-origin-and-independent-mode-extension ()
  (emacsos-test-with-gestures
   (insert "Target")
   (let* ((origin (current-buffer))
          (window (selected-window))
          (emacsos-gesture-dispatches nil)
          (recognizers (copy-tree emacsos-gesture-definitions))
          hit)
     (fundamental-mode)
     (emacsos-define-gesture-dispatch 'test
       :gesture 'tap :mode 'fundamental-mode
       :when (lambda (context) (and (eq (current-buffer) origin)
                                   (plist-get context :start)))
       :action (lambda (target) (setq hit (cons (current-buffer) target))))
     (with-temp-buffer
       (let* ((keys (emacsos-test-gesture-translate
                     (emacsos-test-gesture-position 1 window)
                     (emacsos-test-gesture-position 2 window)))
              (last-input-event (aref keys 0)))
         (call-interactively (key-binding keys) nil keys)))
     (should (equal hit (cons origin 1)))
     (should (equal recognizers emacsos-gesture-definitions)))))

(ert-deftest emacsos-gesture-native-links-and-interactive-bindings-preserved ()
  (emacsos-test-with-gestures
   (insert "* [[https://example.invalid][Link]] Title\nBody\n")
   (font-lock-ensure)
   (let ((keys (emacsos-test-gesture-translate
                (emacsos-test-gesture-position 10)
                (emacsos-test-gesture-position 10))))
     (should (eq (caar (append keys nil)) 'mouse-2)))
   (erase-buffer)
   (insert "* Heading\nBody\n")
   (let ((map (make-sparse-keymap)))
     (define-key map [mouse-1] #'ignore)
     (put-text-property 3 7 'keymap map))
   (let ((keys (emacsos-test-gesture-translate
                (emacsos-test-gesture-position 4)
                (emacsos-test-gesture-position 4))))
     (should (eq (caar (append keys nil)) 'mouse-1)))))

(ert-deftest emacsos-gesture-origin-buffer-survives-window-replacement ()
  (emacsos-test-with-gestures
   (insert "* Heading\nBody\n")
   (let* ((origin (current-buffer))
          (keys (emacsos-test-gesture-translate
                 (emacsos-test-gesture-position 3)
                 (emacsos-test-gesture-position 4)))
          (last-input-event (aref keys 0)))
     (with-temp-buffer
       (switch-to-buffer (current-buffer))
       (insert "Replacement")
       (call-interactively #'emacsos-gesture-execute nil keys)
       (should (equal (buffer-string) "Replacement")))
     (with-current-buffer origin
       (should (org-fold-folded-p 11))))))

(ert-deftest emacsos-gesture-native-incomplete-and-ordinary-input-retained ()
  (emacsos-test-with-gestures
   (insert "* Heading\nBody\n")
   (let ((current-key-remap-sequence
          (vector (list 'touchscreen-begin
                        (cons 1 (emacsos-test-gesture-position 3)))))
         (touch-screen-current-tool nil)
         (touch-screen-current-timer nil))
     (cl-letf (((symbol-function 'read-event) (lambda (&rest _) ?x)))
       (should (equal (touch-screen-translate-touch nil) [?x])))
     (should touch-screen-current-tool)
     (should-not (org-fold-folded-p 11))
     ;; An unrelated command is returned directly by Emacs; no replay occurs.
     (setq touch-screen-current-tool nil))))

(ert-deftest emacsos-gesture-native-scroll-hold-and-selection-unchanged ()
  (emacsos-test-with-gestures
   (insert "* Heading\nBody\n")
   (dolist (kind '(scroll hold selection))
     (let (results)
       (dolist (enabled '(nil t))
         (emacsos-gesture-mode (if enabled 1 -1))
         (let* ((start (emacsos-test-gesture-position 3))
                (end (emacsos-test-gesture-position 6))
                (current-key-remap-sequence
                 (vector (list 'touchscreen-begin (cons 1 start))))
                (touch-screen-current-tool nil)
                (touch-screen-aux-tool nil)
                (touch-screen-current-timer nil))
           (setcar (nthcdr 2 end) '(10 . 100))
           (cl-letf (((symbol-function 'read-event)
                      (lambda (&rest _)
                        (if (eq kind 'scroll)
                            (list 'touchscreen-update (list (cons 1 end)))
                          (when touch-screen-current-timer
                            (cancel-timer touch-screen-current-timer))
                          (touch-screen-handle-timeout t)))))
             (push (touch-screen-translate-touch nil) results))
           (when (eq kind 'selection)
             (push (catch 'input-event
                     (touch-screen-handle-touch
                      (list 'touchscreen-update (list (cons 1 end))) nil))
                   results))))
       (if (eq kind 'selection)
           (should (equal (seq-take results 2) (seq-drop results 2)))
         (should (equal (car results) (cadr results))))))))

(ert-deftest emacsos-gesture-multiple-contacts-do-not-become-tap ()
  (emacsos-test-with-gestures
   (insert "* Heading\nBody\n")
   (let* ((start (emacsos-test-gesture-position 3))
          (other (emacsos-test-gesture-position 4))
          (current-key-remap-sequence
           (vector (list 'touchscreen-begin (cons 1 start))))
          (touch-screen-current-tool nil)
          (touch-screen-aux-tool nil)
          (touch-screen-current-timer nil)
          events)
     (setcar (nthcdr 2 other) '(20 . 10))
     (setq events (list (list 'touchscreen-begin (cons 2 other))
                        (list 'touchscreen-end (cons 1 start))))
     (cl-letf (((symbol-function 'read-event) (lambda (&rest _) (pop events))))
       (should (equal (touch-screen-translate-touch nil) "")))
     (should touch-screen-current-tool)
     (setq current-key-remap-sequence
           (vector (list 'touchscreen-end (cons 2 other))))
     (let ((result (touch-screen-translate-touch nil)))
       (should-not (eq (caar (append result nil)) 'emacsos-gesture)))
     (should-not touch-screen-current-tool)
     (should-not (org-fold-folded-p 11)))))

(ert-deftest emacsos-gesture-checkbox-tap-clears-preexisting-region ()
  "A tap toggles its checkbox alone, even with a prior multi-item selection."
  (emacsos-test-with-gestures
   (insert "* Heading\n- [ ] One\n- [ ] Two\n")
   (goto-char 1)
   (set-mark (point-max))
   (let* ((transient-mark-mode t)
          (mark-active t)
          (keys (emacsos-test-gesture-translate
                 (emacsos-test-gesture-position 13)
                 (emacsos-test-gesture-position 14)))
          (last-input-event (aref keys 0)))
     (should-not mark-active)
     (call-interactively (key-binding keys) nil keys)
     (should (equal (buffer-string) "* Heading\n- [X] One\n- [ ] Two\n")))))

(ert-deftest emacsos-gesture-checkbox-region-clears-in-origin-not-selected-buffer ()
  "Native release clears the tapped buffer's region while another is selected."
  (emacsos-test-with-gestures
   (insert "* Heading\n- [ ] One\n- [ ] Two\n")
   (let ((origin (current-buffer))
         (target-window (selected-window))
         (other-window (split-window-right)))
     (setq-local transient-mark-mode t)
     (goto-char 1)
     (set-mark (point-max))
     (activate-mark)
     (with-temp-buffer
       (insert "Untouched other buffer")
       (set-window-buffer other-window (current-buffer))
       (select-window other-window)
       (let* ((keys (emacsos-test-gesture-translate
                     (emacsos-test-gesture-position 13 target-window)
                     (emacsos-test-gesture-position 14 target-window)))
              (last-input-event (aref keys 0)))
         (with-current-buffer origin (should-not mark-active))
         (call-interactively (key-binding keys) nil keys))
       (should (equal (buffer-string) "Untouched other buffer")))
     (with-current-buffer origin
       (should (equal (buffer-string) "* Heading\n- [X] One\n- [ ] Two\n"))))))
;;; Explicit marks through the ordinary command loop.

(ert-deftest emacsos-gesture-explicit-mark-repeated-taps-cross-anchor ()
  (emacsos-test-with-gestures
   (insert "* Heading\n- [ ] One\nPlain text\n")
   (goto-char 11)
   (execute-kbd-macro (kbd "C-SPC"))
   (should mark-active)
   (dolist (target '(5 25 13 11 3))
     (let ((keys (emacsos-test-gesture-translate
                  (emacsos-test-gesture-position target)
                  (emacsos-test-gesture-position target))))
       (execute-kbd-macro keys))
     (should (= (point) target))
     (should mark-active)
     (should (= (mark) 11))
     (should-not (org-fold-folded-p 11))
     (should (string-match-p "\\[ \\] One" (buffer-string))))
   (execute-kbd-macro (kbd "ESC ESC ESC"))
   (should-not mark-active)))

(ert-deftest emacsos-gesture-explicit-mark-suppresses-link ()
  (emacsos-test-with-gestures
   (insert "* [[https://example.invalid][Link]] Heading\nPlain text\n")
   (font-lock-ensure)
   (goto-char (point-max))
   (execute-kbd-macro (kbd "C-SPC"))
   (let ((anchor (mark)) activated)
     (cl-letf (((symbol-function 'browse-url) (lambda (&rest _) (setq activated t))))
       (execute-kbd-macro
        (emacsos-test-gesture-translate
         (emacsos-test-gesture-position 30)
         (emacsos-test-gesture-position 30))))
     (should-not activated)
     (should (= (point) 30))
     (should (= (mark) anchor))
     (should mark-active))))

(ert-deftest emacsos-gesture-explicit-mark-suppresses-button-until-escape ()
  (let ((transient-mark-mode t))
   (emacsos-test-with-gestures
   (let (activated)
     (insert "Plain text\n")
     (insert-text-button "Action" 'action (lambda (_) (setq activated t)))
     (goto-char 1)
     (execute-kbd-macro (kbd "C-SPC"))
     (execute-kbd-macro
      (emacsos-test-gesture-translate
       (emacsos-test-gesture-position 12) (emacsos-test-gesture-position 12)))
     (should-not activated)
     (should (= (point) 12))
     (should (= (mark) 1))
     (should mark-active)
     (execute-kbd-macro (kbd "ESC ESC ESC"))
     (should-not mark-active)
     (execute-kbd-macro
      (emacsos-test-gesture-translate
       (emacsos-test-gesture-position 12) (emacsos-test-gesture-position 12)))
     (should activated)))))

(ert-deftest emacsos-gesture-native-hold-replaces-explicit-selection ()
  (emacsos-test-with-gestures
   (insert "* Heading\nPlain words\n")
   (goto-char 1)
   (execute-kbd-macro (kbd "C-SPC"))
   (should emacsos-gesture--explicit-mark)
   (execute-kbd-macro
    (vector (list 'touchscreen-hold (emacsos-test-gesture-position 15))))
   (should mark-active)
   (should-not emacsos-gesture--explicit-mark)
   (execute-kbd-macro
    (emacsos-test-gesture-translate
     (emacsos-test-gesture-position 3) (emacsos-test-gesture-position 3)))
   (should-not mark-active)
   (should (org-fold-folded-p 11))))

(ert-deftest emacsos-gesture-disable-releases-explicit-selection-ownership ()
  (emacsos-test-with-gestures
   (setq-local transient-mark-mode t)
   (insert "* Heading\nPlain text\n")
   (goto-char 1)
   (execute-kbd-macro (kbd "C-SPC"))
   (should emacsos-gesture--explicit-mark)
   (local-set-key [f8] #'emacsos-gesture-mode)
   (execute-kbd-macro [f8])
   (should-not emacsos-gesture--explicit-mark)
   (should mark-active)
   (execute-kbd-macro [f8])
   (execute-kbd-macro
    (emacsos-test-gesture-translate
     (emacsos-test-gesture-position 3) (emacsos-test-gesture-position 3)))
   (should-not mark-active)
   (should (org-fold-folded-p 11))))
