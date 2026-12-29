;;; emacsos-tables.el --- Responsive inline Org and Markdown tables -*- lexical-binding: t; -*-

;;; Commentary:
;; Adapted from Pierre Larochelle's Org table wrapping example, revision
;; b50513e2bd1123f2a3b9d6558d3d7bed4c1f9530:
;; https://gist.github.com/pierrel/0565252859a3f5585176b48398d5187d
;; One shared engine presents both native Org and registered conversation tables.
;; `emacsos-tables-mode' draws native Org and registered Markdown tables
;; inline as wrapped copies that fit: wide columns shrink and their cells
;; word-wrap onto extra lines, drawn in a box with a line between rows, like
;; Copilot CLI's tables.  Each table line is drawn by its own overlay
;; `display' string, so point moves row by row and a tall table can scroll
;; part-way.  Once a table's header row scrolls off the top, the window's
;; header line shows it.  The buffer text, saving, and export are unchanged.
;;
;; Each window gets its own copy sized to that window.  The wrapped copy
;; stays while you move or read; RET, TAB, or typing on it reveals raw source
;; for editing, as does jumping into it (for example by search) or any
;; edit that touches it. Leaving the table wraps it again. Read-only tables
;; remain styled and cannot be revealed for editing. Redraws run on an idle
;; timer after edits, resizes, text scaling and folding.
;; Copied Org link labels use native buttons that open their source links.

;;; Code:

(require 'cl-lib)
(require 'button)
(require 'org)
(require 'subr-x)

(defvar emacsos-tables-mode)
(defvar-local emacsos-tables--ranges nil)
(defvar-local emacsos-tables--markdown-editing nil)
(defvar-local emacsos-tables--revealed nil
  "(WINDOW START END) markers of the table shown raw for editing, or nil.")
(defvar emacsos-tables--edit-map
  (let ((map (make-sparse-keymap))
        (entry '(menu-item "" emacsos-tables-next-cell
                 :filter (lambda (command)
                           (and (eq (selected-window) (car emacsos-tables--revealed))
                                (display-graphic-p (window-frame (selected-window)))
                                command)))))
    (define-key map (kbd "TAB") entry)
    (define-key map [tab] entry)
    map)
  "Markdown cell motion in the graphical window showing editable source.")
(add-to-list 'minor-mode-map-alist
             (cons 'emacsos-tables--markdown-editing emacsos-tables--edit-map))

(defun emacsos-tables-next-cell ()
  "Move to the next Markdown source cell without realigning or rewriting it."
  (interactive)
  (when (or (not (search-forward "|" (line-end-position) t))
            (looking-at-p "[ \t]*$"))
    (forward-line 1)
    (while (and (emacsos-tables--rule-p) (zerop (forward-line 1))))
    (search-forward "|" (line-end-position) t))
  (skip-chars-forward " "))
(defvar emacsos-tables-copy-map)

(defgroup emacsos-tables nil
  "Present Org and Markdown tables within each window width."
  :group 'org)

(defcustom emacsos-tables-min-column-width 2
  "Minimum grid column width before cells are stacked vertically."
  :type 'natnum)

(defcustom emacsos-tables-delay 0.2
  "Idle seconds after a change before wrapped tables are redrawn."
  :type 'number)

(defvar-local emacsos-tables--timer nil)
(defvar-local emacsos-tables--hidden nil
  "Source markers of folded tables or rows awaiting visible presentation.")
(defvar-local emacsos-tables--edited nil
  "Start markers of wrapped tables an edit touched, to open after the command.")
(defvar-local emacsos-tables--glyphless-original nil
  "Original (LOCAL-P . VALUE) of native missing-glyph display, while enabled.")
(defvar-local emacsos-tables--pre-point nil
  "Point before the current command, to notice line motion past a table.")

(defconst emacsos-tables--row-regexp "^[ \t]*|"
  "A line that may belong to an Org table.")

;;;; Finding tables

(defun emacsos-tables--org-bounds-at (pos)
  "Return (BEG . END) of the Org table on POS's line, or nil.
BEG is the start of the first row's line and END the end of the last row."
  (save-excursion
    (goto-char pos)
    (beginning-of-line)
    (when (and (looking-at-p emacsos-tables--row-regexp)
               (org-at-table-p)
               (not (org-in-src-block-p t)))
      (let ((beg (point)) end)
        (while (and (zerop (forward-line -1))
                    (looking-at-p emacsos-tables--row-regexp))
          (setq beg (point)))
        (goto-char pos)
        (setq end (line-end-position))
        (while (and (zerop (forward-line 1))
                    (looking-at-p emacsos-tables--row-regexp))
          (setq end (line-end-position)))
        (cons beg end)))))

(defun emacsos-tables--registered-p (range)
  "Return non-nil while RANGE still contains a complete Markdown table."
  (and (marker-buffer (car range)) (marker-buffer (cdr range))
       (< (car range) (cdr range))
       (save-excursion
         (save-restriction
           (widen)
           (goto-char (car range))
           (and (looking-at-p "[ \t]*|.*|[ \t]*$")
                (zerop (forward-line 1))
                (< (point) (cdr range))
                (emacsos-tables--markdown-divider-p)
                (progn
                  (forward-line 1)
                  (let ((valid t))
                    (while (and valid (< (point) (cdr range)))
                      (setq valid (looking-at-p "[ \t]*|.*|[ \t]*$"))
                      (forward-line 1))
                    valid)))))))

(defun emacsos-tables--bounds-at (pos)
  "Return accessible registered or native Org table bounds at POS."
  (when (<= (point-min) pos (point-max))
    (if (derived-mode-p 'org-mode)
        (emacsos-tables--org-bounds-at pos)
      (cl-find-if (lambda (range)
                    (and (<= (point-min) (car range) pos (cdr range) (point-max))
                         (emacsos-tables--registered-p range)))
                  emacsos-tables--ranges))))

(defun emacsos-tables--tables ()
  "Return complete table bounds within the accessible buffer region.
Valid Markdown registrations outside that region are retained for widening."
  (if (not (derived-mode-p 'org-mode))
      (progn
        (setq emacsos-tables--ranges
              (cl-remove-if-not #'emacsos-tables--registered-p emacsos-tables--ranges))
        (cl-remove-if-not (lambda (range)
                            (and (<= (point-min) (car range))
                                 (<= (cdr range) (point-max))))
                          emacsos-tables--ranges))
    (let (tables)
      (save-excursion
        (goto-char (point-min))
        (while (re-search-forward emacsos-tables--row-regexp nil t)
          (when-let ((bounds (emacsos-tables--bounds-at (point))))
            (push bounds tables)
            (goto-char (cdr bounds)))
          (forward-line 1)))
      (nreverse tables))))

(defun emacsos-tables-register (beg end)
  "Register complete table BEG..END for inline presentation.
A supplied marker retains its insertion type, so message endpoints exclude
later transcript insertions. Scalar endpoints track editable source insertions."
  (unless emacsos-tables-mode (emacsos-tables-mode 1))
  (unless (emacsos-tables--bounds-at beg)
    (push (cons (copy-marker beg) (copy-marker (if (eq (char-before end) ?\n) (1- end) end) (if (markerp end) (marker-insertion-type end) t)))
          emacsos-tables--ranges))
  (emacsos-tables--schedule))

(defun emacsos-tables-forget (beg end)
  "Forget registered tables overlapping BEG..END before re-presentation."
  (setq emacsos-tables--ranges
        (cl-delete-if (lambda (range) (and (< (car range) end) (>= (cdr range) beg)))
                      emacsos-tables--ranges))
  (emacsos-tables--clear nil beg end)
  (when emacsos-tables-mode (emacsos-tables--schedule)))

;;;; Reading cells

(defun emacsos-tables--faces-only (string)
  "Return STRING's characters, keeping only their `face' properties."
  (let ((out (substring-no-properties string))
        (i 0))
    (while (< i (length string))
      (let ((next (next-single-property-change i 'face string (length string)))
            (face (get-text-property i 'face string)))
        (when face (put-text-property i next 'face face out))
        (setq i next)))
    out))

(defun emacsos-tables--open-org-link (source)
  "Open the copied label's SOURCE marker using native Org link handling."
  (with-current-buffer (marker-buffer source)
    (goto-char source)
    (org-open-at-point)))

(defun emacsos-tables--cell (beg end)
  "Return visible, trimmed BEG..END text with faces and native Org link buttons.
Hidden targets are omitted. Source keymaps and other properties are not copied."
  (save-excursion
    (goto-char beg)
    (skip-chars-forward " \t" end)
    (setq beg (point))
    (goto-char end)
    (skip-chars-backward " \t" beg)
    (setq end (point)))
  (let ((parts nil) (pos beg))
    (while (< pos end)
      (let* ((org-link (and (derived-mode-p 'org-mode)
                            (get-text-property pos 'htmlize-link)))
             (next (min (next-single-char-property-change pos 'invisible nil end)
                        (next-single-property-change pos 'htmlize-link nil end))))
        (unless (invisible-p pos)
          (let ((text (emacsos-tables--faces-only (buffer-substring pos next))))
            (push (if org-link
                      (make-text-button text nil
                                        'button-data (copy-marker pos)
                                        'action #'emacsos-tables--open-org-link
                                        'follow-link t
                                        'help-echo (plist-get org-link :uri))
                    text)
                  parts)))
        (setq pos next)))
    (apply #'concat (nreverse parts))))

(defun emacsos-tables--markdown-divider-p ()
  "Return non-nil for Markdown divider syntax on the current line."
  (looking-at-p
   "[ \t]*|[ \t]*:?-+[ \t]*:?\\(?:[ \t]*|[ \t]*:?-+[ \t]*:?\\)*[ \t]*|?[ \t]*$"))

(defun emacsos-tables--rule-p (&optional separator)
  "Return non-nil for a semantic divider on this source line.
Org uses its native hline predicate. Markdown dividers occur only on the
header boundary, supplied as SEPARATOR or found in registered tables."
  (if (derived-mode-p 'org-mode)
      (org-at-table-hline-p)
    (and (emacsos-tables--markdown-divider-p)
         (let ((line (line-beginning-position)))
           (if separator
               (= line separator)
             (save-restriction
               (widen)
               (cl-some (lambda (range)
                          (save-excursion
                            (goto-char (car range))
                            (forward-line 1)
                            (= (point) line)))
                        emacsos-tables--ranges)))))))

(defun emacsos-tables--parse (beg end)
  "Return (INDENT . ROWS) for the table from BEG to END.
Each row is the symbol `rule' or a list of cell strings."
  (save-excursion
    (goto-char beg)
    (let ((indent (current-indentation))
          (separator (save-excursion (forward-line 1) (point)))
          rows done)
      (while (not done)
        (let ((line-end (line-end-position)))
          (skip-chars-forward " \t")
          (if (emacsos-tables--rule-p separator)
              (push 'rule rows)
            (forward-char 1)
            (let ((start (point)) cells)
              (while (search-forward "|" line-end t)
                (push (emacsos-tables--cell start (1- (point))) cells)
                (setq start (point)))
              (let ((tail (emacsos-tables--cell start line-end)))
                (unless (string-empty-p tail) (push tail cells)))
              (push (nreverse cells) rows))))
        (setq done (or (not (zerop (forward-line 1))) (> (point) end))))
      (cons indent (nreverse rows)))))

;;;; Layout

(defun emacsos-tables--allocate (widths budget)
  "Fit natural column WIDTHS into BUDGET character columns.
Return WIDTHS unchanged if they fit, nil if even narrow columns cannot,
otherwise shrink the widest columns evenly, leaving narrow ones whole."
  (let ((minimums (mapcar (lambda (w) (min w emacsos-tables-min-column-width))
                          widths)))
    (cond
     ((<= (apply #'+ widths) budget) widths)
     ((> (apply #'+ minimums) budget) nil)
     (t
      (let* ((count (length widths))
             (result (make-vector count 0))
             (left budget))
        (dolist (i (sort (number-sequence 0 (1- count))
                         (lambda (a b) (< (nth a widths) (nth b widths)))))
          (let ((width (min (nth i widths) (/ left count))))
            (aset result i width)
            (setq left (- left width)
                  count (1- count))))
        (append result nil))))))

(defun emacsos-tables--cut (string width start)
  "Return the end index of STRING's slice at START fitting WIDTH columns."
  (let ((i start) (used 0))
    (while (and (< i (length string))
                (<= (+ used (char-width (aref string i))) width))
      (setq used (+ used (char-width (aref string i)))
            i (1+ i)))
    (max (1+ start) i)))

(defun emacsos-tables--wrap (text width)
  "Word-wrap TEXT into a list of lines no wider than WIDTH.
Words longer than WIDTH are broken across lines."
  (let ((width (max 1 width)) lines current (current-width 0))
    (dolist (word (split-string text "[ \t]+" t))
      (let ((word-width (string-width word)) (start 0))
        (if (<= (+ current-width (if current 1 0) word-width) width)
            (setq current-width (+ current-width (if current 1 0) word-width)
                  current (if current (concat current " " word) word))
          (when current (push current lines))
          (while (> word-width width)
            (let* ((cut (emacsos-tables--cut word width start))
                   (line (substring word start cut)))
              (push line lines)
              (setq start cut
                    word-width (- word-width (string-width line)))))
          (setq current (substring word start)
                current-width word-width))))
    (when current (push current lines))
    (or (nreverse lines) (list ""))))

(defface emacsos-tables-fixed-pitch
  '((t :inherit fixed-pitch :family "DejaVu Sans Mono" :height 1.0))
  "Font for connected table rules and consistently sized cell text.
Install DejaVu Sans Mono for continuous rules; otherwise Emacs substitutes
an available font.  This face affects presented copies, not editable source."
  :group 'emacsos-tables)

(defconst emacsos-tables--face
  '(:inherit (fixed-pitch org-table) :inverse-video nil :overline nil :underline nil
    :box nil :strike-through nil)
  "Base face for wrapped tables.
A display string inherits the source face; explicit decoration values
keep table borders independent of inherited source styling. The fixed-pitch
base also gives header padding the same metrics as source-row padding.")

(defun emacsos-tables--border (margin left middle right fitted)
  "Return a border line: MARGIN, then LEFT, MIDDLE, and RIGHT around FITTED."
  (concat margin left
          (mapconcat (lambda (width) (make-string (+ width 2) ?─)) fitted middle)
          right))

(defun emacsos-tables--styled (string)
  "Style STRING with stable font metrics, retaining cell colors and emphasis.
Owned newlines ignore source font height and additional line spacing."
  (add-face-text-property 0 (length string) emacsos-tables--face t string)
  (add-face-text-property 0 (length string) 'emacsos-tables-fixed-pitch nil string)
  (put-text-property 0 (length string) 'line-height t string)
  string)

(defun emacsos-tables--row-lines (row fitted margin)
  "Return ROW's cells wrapped to FITTED widths, as boxed lines after MARGIN."
  (let* ((cells (cl-loop for width in fitted
                         for tail = row then (cdr tail)
                         collect (emacsos-tables--wrap (or (car tail) "") width)))
         (height (apply #'max (mapcar #'length cells))))
    (mapconcat
     (lambda (_)
       (apply #'concat margin "│"
              (cl-loop for cell-tail on cells
                       for width in fitted
                       for text = (or (caar cell-tail) "")
                       do (setcar cell-tail (cdar cell-tail))
                       append (list " " text
                                    (make-string (- width (string-width text)) ?\s)
                                    " │"))))
     (number-sequence 0 (1- height))
     "\n")))

(defun emacsos-tables--header-line (row fitted margin)
  "Return ROW as a one-line sticky header aligned with FITTED columns.
Cells that wrap in the table are shortened with an ellipsis."
  (let ((line (concat
               ;; Start at the text area's left edge, like the table itself.
               (propertize " " 'display '(space :align-to 0))
               margin "│"
               (cl-loop for width in fitted
                        for c from 0
                        concat (concat " "
                                       (truncate-string-to-width
                                        (or (nth c row) "") width nil ?\s "…")
                                       " │")))))
    ;; Header lines treat "%" as a format code; show it literally.
    (setq line (replace-regexp-in-string "%" "%%" line t t))
    (put-text-property 0 (length line) 'emacsos-tables-sticky t line)
    (emacsos-tables--styled line)))

(defun emacsos-tables--grid-layout (parsed available)
  "Return grid display strings for PARSED within AVAILABLE, or nil if too narrow.
PARSED is (INDENT . ROWS) as from `emacsos-tables--parse'; AVAILABLE
is the window width in table characters. Return one (DISPLAY BEFORE STICKY)
per table line, or nil when the grid
cannot be narrowed enough to fit.  BEFORE, when non-nil, is the top
border.  STICKY, for lines below a header row, is that header as one line
for the window's header line; a header is the data before the first rule.

Each line gets its own string so point can move row by row and a tall
table can scroll.  Box-drawing characters are used because a display
string's own `display' properties are ignored, so org-modern's pixel-wide
bars cannot be reused."
  (pcase-let* ((`(,indent . ,rows) parsed)
               (data (cl-remove 'rule rows))
               (columns (apply #'max 1 (mapcar #'length data)))
               (widths (let ((maxima (make-vector columns 0)))
                         (dolist (row data)
                           (cl-loop for cell in row for column from 0 do
                                    (aset maxima column
                                          (max (aref maxima column)
                                               (string-width cell)))))
                         (append maxima nil)))
               ;; Each column has a bar and a space either side of its text.
               (budget (- available indent 1 (* 3 columns)))
               (fitted (emacsos-tables--allocate widths budget)))
    (when (and fitted data)
      (let* ((margin (make-string indent ?\s))
             (top (emacsos-tables--border margin "┌" "┬" "┐" fitted))
             (separator (emacsos-tables--border margin "├" "┼" "┤" fitted))
             (bottom (emacsos-tables--border margin "└" "┴" "┘" fitted))
             (last-index (1- (length rows)))
             (first-data (cl-position-if-not (lambda (row) (eq row 'rule)) rows))
             (header-end (cl-position 'rule rows :start first-data))
             (sticky (and header-end
                          (emacsos-tables--header-line
                           (nth first-data rows) fitted margin))))
        (cl-loop
         for tail on rows
         for row = (car tail)
         for i from 0
         for next = (cadr tail)
         for below-header = (and sticky (>= i header-end) sticky)
         collect
         (if (eq row 'rule)
             ;; Source rule rows draw the table's edges and separators.
             (list (emacsos-tables--styled
                    (cond ((= i 0) top) ((= i last-index) bottom) (t separator)))
                   nil below-header)
           (list (emacsos-tables--styled
                  (concat (emacsos-tables--row-lines row fitted margin)
                          (cond ((= i last-index) (concat "\n" bottom))
                                ((eq next 'rule) "")
                                ;; Separate data rows so wrapped cells read as one row.
                                (t (concat "\n" separator)))))
                 (and (= i 0) (emacsos-tables--styled (concat top "\n")))
                 below-header)))))))

(defun emacsos-tables--layout (parsed available)
  "Lay out PARSED at AVAILABLE width, stacking cells when a grid cannot fit."
  (or (emacsos-tables--grid-layout parsed available)
      (let* ((width (max 2 (- available 4)))
             (rows (cdr parsed))
             (rule (make-string (+ width 4) ?─))
             (header (cl-find-if (lambda (row) (not (eq row 'rule))) rows))
             (header-end (cl-position 'rule rows))
             (sticky (and header header-end
                          (truncate-string-to-width (mapconcat #'identity header " │ ") available nil nil "…"))))
        (when sticky
          (setq sticky (replace-regexp-in-string "%" "%%" sticky t t))
          (put-text-property 0 (length sticky) 'emacsos-tables-sticky t sticky))
        (cl-loop for row in rows for index from 0 collect
                 (list (emacsos-tables--styled
                        (if (eq row 'rule) rule
                          (concat
                           (mapconcat
                            (lambda (cell)
                              (mapconcat (lambda (line) (concat "│ " line
                                                               (make-string (- width (string-width line)) ?\s) " │"))
                                         (emacsos-tables--wrap cell width) "\n"))
                            row "\n") "\n" rule)))
                       nil (and header-end (>= index header-end) sticky))))))

;;;; Overlays

(defun emacsos-tables--available (window)
  "Return how many table characters fit across WINDOW."
  (window-max-chars-per-line window 'emacsos-tables-fixed-pitch))

(defun emacsos-tables--overlays (&optional window beg end)
  "Return this mode's overlays, limited to WINDOW and BEG..END when given."
  (cl-remove-if-not
   (lambda (ov)
     (and (overlay-get ov 'emacsos-tables)
          (or (null window) (eq (overlay-get ov 'window) window))))
   (overlays-in (or beg (point-min)) (or end (point-max)))))

(defun emacsos-tables--clear (&optional window beg end)
  "Delete this mode's overlays for WINDOW within BEG..END.
Omitted bounds include narrowed-away source, so cleanup leaves no hidden copies."
  (save-restriction
    (widen)
    (mapc #'delete-overlay (emacsos-tables--overlays window beg end))))

(defun emacsos-tables--fontify (beg end)
  "Make sure BEG..END is fontified so hidden link targets are known."
  (if (bound-and-true-p jit-lock-mode)
      (jit-lock-fontify-now beg end)
    (font-lock-ensure beg end)))

(defun emacsos-tables--render (window beg end)
  "Draw BEG..END inline at graphical WINDOW width; leave TTY source native."
  (emacsos-tables--clear window beg end)
  (cond
   ((not (display-graphic-p (window-frame window))) nil)
   ((invisible-p beg) (push (copy-marker beg) emacsos-tables--hidden))
   (t
    (emacsos-tables--fontify beg end)
    (when-let ((specs (emacsos-tables--layout
                       (emacsos-tables--parse beg end)
                       (emacsos-tables--available window))))
      (save-excursion
        (goto-char beg)
        ;; One identity per drawn table, so an edit can drop all its lines.
        (let ((table (list beg)))
          (pcase-dolist (`(,display ,before ,sticky) specs)
            ;; Own the newline's font geometry without changing source properties.
            ;; Insertion at the next row belongs to that row, not this copy.
            (let* ((eol (line-end-position))
                   (newline (eq (char-after eol) ?\n))
                   (ov (make-overlay (line-beginning-position)
                                     (if newline (1+ eol) eol)
                                     nil nil (not newline))))
              (overlay-put ov 'emacsos-tables t)
              (overlay-put ov 'emacsos-tables-table table)
              (overlay-put ov 'window window)
              (overlay-put ov 'display
                           (if newline
                               (concat display (emacsos-tables--styled "\n"))
                             display))
              (overlay-put ov 'line-height t)
              (when before (overlay-put ov 'before-string before))
              (when sticky (overlay-put ov 'emacsos-tables-sticky sticky))
              (overlay-put ov 'keymap emacsos-tables-copy-map)
              (overlay-put ov 'evaporate t))
            (forward-line 1))))))))

(defun emacsos-tables--revealed-p (window beg)
  "Non-nil if the table starting at BEG is shown raw in WINDOW."
  (pcase emacsos-tables--revealed
    (`(,w ,start ,_) (and (eq w window) (= start beg)))))

(defun emacsos-tables--refresh-window (window)
  "Redraw every table for WINDOW, except one being edited there."
  (emacsos-tables--clear window)
  (dolist (bounds (emacsos-tables--tables))
    (unless (emacsos-tables--revealed-p window (car bounds))
      (emacsos-tables--render window (car bounds) (cdr bounds)))))

(defun emacsos-tables--release-hidden ()
  "Forget folded tables recorded during the previous redraw."
  (mapc (lambda (marker) (set-marker marker nil)) emacsos-tables--hidden)
  (setq emacsos-tables--hidden nil))

(defun emacsos-tables--refresh (&optional buffer)
  "Redraw BUFFER's tables in every window showing it."
  (with-current-buffer (or buffer (current-buffer))
    (setq emacsos-tables--timer nil)
    (when emacsos-tables-mode
      (save-match-data
        (emacsos-tables--sync)
        (emacsos-tables--release-hidden)
        (let ((windows (get-buffer-window-list nil nil t)))
          ;; Drop copies for windows that no longer show this buffer.
          (dolist (ov (emacsos-tables--overlays))
            (unless (memq (overlay-get ov 'window) windows)
              (delete-overlay ov)))
          (mapc #'emacsos-tables--refresh-window windows)
          (mapc #'emacsos-tables--update-sticky windows))))))

(defun emacsos-tables--schedule (&rest _)
  "Redraw this buffer's tables once Emacs has been idle briefly."
  (when (timerp emacsos-tables--timer)
    (cancel-timer emacsos-tables--timer))
  (setq emacsos-tables--timer
        (run-with-idle-timer
         ;; Measure from now, even if Emacs is already idle.
         (time-add (or (current-idle-time) 0) emacsos-tables-delay)
         nil #'emacsos-tables--refresh (current-buffer))))

(defun emacsos-tables--schedule-window (window)
  "Schedule a redraw of WINDOW's buffer after a window change."
  (with-current-buffer (window-buffer window)
    (emacsos-tables--schedule)))

;;;; Sticky header row

(defun emacsos-tables--sticky-p (value)
  "Non-nil if VALUE is a header line this mode set (or none at all)."
  (or (null value)
      (and (stringp value) (get-text-property 0 'emacsos-tables-sticky value))))

(defun emacsos-tables--update-sticky (window &optional start)
  "Show the table header in WINDOW's header line while the header is scrolled off.
START is WINDOW's new start, as passed by `window-scroll-functions'.
Existing window-specific header parameters are left alone. The table header
temporarily replaces a buffer header while its table is scrolled at the top."
  (when (and (window-live-p window)
             (emacsos-tables--sticky-p (window-parameter window 'header-line-format)))
    (let* ((start (or start (window-start window)))
           (header (with-current-buffer (window-buffer window)
                     ;; Redisplay may start at the newline before a wrapped row.
                     (when (eq (char-after start) ?\n)
                       (setq start (min (point-max) (1+ start))))
                     (and emacsos-tables-mode
                          (cl-some (lambda (ov)
                                     (and (eq (overlay-get ov 'window) window)
                                          (overlay-get ov 'emacsos-tables-sticky)))
                                   (overlays-in start (min (point-max) (1+ start))))))))
      (unless (eq header (window-parameter window 'header-line-format))
        (set-window-parameter window 'header-line-format header)))))

(defun emacsos-tables--update-frame-sticky (frame)
  "Refresh sticky headers in FRAME, clearing any left on other buffers."
  (dolist (window (window-list frame 'no-minibuf))
    (emacsos-tables--update-sticky window)))

;; Global, so a window that switches to another buffer drops a stale header.
(add-hook 'window-buffer-change-functions #'emacsos-tables--update-frame-sticky)

;;;; Editing: show a table raw on demand

(defcustom emacsos-tables-motion-commands
  '(next-line previous-line forward-char backward-char right-char left-char
    forward-word backward-word right-word left-word
    forward-paragraph backward-paragraph org-forward-paragraph
    org-backward-paragraph scroll-up-command scroll-down-command
    mouse-set-point mouse-drag-region)
  "Commands that move past wrapped tables without opening them.
Other commands that leave point inside an editable wrapped table, such as
search, reveal source so the match is visible. Read-only tables remain styled."
  :type '(repeat symbol))

(defun emacsos-tables--release-revealed ()
  "Forget the raw table without redrawing it."
  (pcase emacsos-tables--revealed
    (`(,_ ,start ,end) (set-marker start nil) (set-marker end nil)))
  (setq emacsos-tables--revealed nil
        emacsos-tables--markdown-editing nil))

(defun emacsos-tables--rewrap-revealed ()
  "Wrap the raw table again, if one is shown raw."
  (pcase emacsos-tables--revealed
    (`(,w ,start ,_)
     (let ((old (marker-position start)))
       (emacsos-tables--release-revealed)
       (when (and (window-live-p w) (eq (window-buffer w) (current-buffer)))
         (when-let ((bounds (emacsos-tables--bounds-at old)))
           (emacsos-tables--render w (car bounds) (cdr bounds))))))))

(defun emacsos-tables--reveal (window pos)
  "Show the table at POS raw in WINDOW, rewrapping any other raw table."
  (when-let ((bounds (and (not buffer-read-only)
                            (not (get-text-property pos 'read-only))
                            (emacsos-tables--bounds-at pos))))
    (unless (emacsos-tables--revealed-p window (car bounds))
      (emacsos-tables--rewrap-revealed)
      (setq emacsos-tables--revealed
            (list window (copy-marker (car bounds)) (copy-marker (cdr bounds) t)))
      (setq emacsos-tables--markdown-editing (not (derived-mode-p 'org-mode))))
    (emacsos-tables--clear window (car bounds) (cdr bounds))))

(defun emacsos-tables--copy-near-point (window)
  "Return WINDOW's copy containing point, or ending at an unterminated EOF."
  (cl-find-if (lambda (ov)
                (and (<= (overlay-start ov) (point))
                     (or (< (point) (overlay-end ov))
                         (and (= (point) (overlay-end ov) (point-max))
                              (not (eq (char-before) ?\n))))))
              (emacsos-tables--overlays
               window (max (point-min) (1- (point))) (min (point-max) (1+ (point))))))

(defun emacsos-tables-edit ()
  "Show the editable table at point as raw source, in the current row.
Point goes to that row's first cell.  The table is wrapped again when
point leaves it."
  (interactive)
  (when (or buffer-read-only (get-text-property (point) 'read-only))
    (user-error "This table is read-only"))
  (let ((ov (emacsos-tables--copy-near-point (selected-window))))
    (unless ov (user-error "No wrapped table at point"))
    (goto-char (overlay-start ov))
    (emacsos-tables--reveal (selected-window) (point))
    ;; A rule row has no cells; use the row after it, or else the one before.
    (when (emacsos-tables--rule-p)
      (forward-line 1)
      (unless (and (looking-at-p emacsos-tables--row-regexp)
                   (not (emacsos-tables--rule-p)))
        (forward-line -2)))
    (skip-chars-forward " \t")
    (when (eq (char-after) ?|) (forward-char 1))
    (skip-chars-forward " ")
    (message "Editing table; move out of it to wrap it again")))

(defvar emacsos-tables-copy-map
  (let ((map (make-sparse-keymap))
        (entry '(menu-item "" emacsos-tables-edit
                 :filter (lambda (command)
                           (and (emacsos-tables--copy-near-point (selected-window))
                                command)))))
    ;; An overlay's window property scopes display, but not its keymap.
    (dolist (key '("RET" "<return>" "TAB" "<tab>"))
      (define-key map (kbd key) entry))
    (define-key map [remap self-insert-command] entry)
    (define-key map [remap org-self-insert-command] entry)
    map)
  "Keys on the selected window's styled table; other views keep native keys.")

(defcustom emacsos-tables-line-commands
  '((next-line . 1) (previous-line . -1))
  "Line-motion commands, with their direction, that move row by row.
Next to or inside a wrapped table, each moves one table row, skipping
separator lines, instead of jumping over rows drawn as several lines."
  :type '(alist :key-type symbol :value-type integer))

(defun emacsos-tables--pre-command ()
  "Remember point so line motion near a wrapped table can be corrected."
  (setq emacsos-tables--pre-point (point)))

(defun emacsos-tables--on-copy-p (window pos)
  "Non-nil if POS is on a line drawn as a wrapped copy in WINDOW."
  (save-excursion
    (goto-char pos)
    (emacsos-tables--copy-near-point window)))

(defun emacsos-tables--row-motion ()
  "Make line motion into, through, or out of a wrapped table go row by row.
A row drawn as several screen lines is one buffer line, so plain line
motion can skip rows or the whole table."
  (let* ((window (selected-window))
         (old emacsos-tables--pre-point)
         (new (point))
         (direction (alist-get this-command emacsos-tables-line-commands)))
    (when (and old direction (/= old new)
               (eq (window-buffer window) (current-buffer))
               (or (emacsos-tables--on-copy-p window old)
                   (emacsos-tables--on-copy-p window new)
                   (emacsos-tables--overlays window (min old new) (max old new))))
      (let ((column (unless (emacsos-tables--on-copy-p window old)
                      (save-excursion (goto-char old) (current-column))))
            (rows (* direction (prefix-numeric-value current-prefix-arg))))
        (goto-char old)
        ;; Step a row at a time; separator lines have nothing to stop on.
        (let ((step (if (< rows 0) -1 1)))
          (dotimes (_ (abs rows))
            (forward-line step)
            (while (and (emacsos-tables--on-copy-p window (point))
                        (emacsos-tables--rule-p)
                        (zerop (forward-line step))))))
        (unless (emacsos-tables--on-copy-p window (point))
          (move-to-column (or column 0)))))))

(defun emacsos-tables--sync (&optional after-command)
  "Rewrap a raw table point has left.
With AFTER-COMMAND, also open a copy the command left point inside."
  (let* ((window (selected-window))
         (here-p (eq (window-buffer window) (current-buffer))))
    (pcase emacsos-tables--revealed
      (`(,w ,start ,end)
       (unless (and here-p (eq w window)
                    (<= start (point) end)
                    (save-excursion
                      (beginning-of-line)
                      (looking-at-p emacsos-tables--row-regexp)))
         (emacsos-tables--rewrap-revealed))))
    ;; Ordinary motion leaves point at a copy's corners.  Anything else that
    ;; lands inside, like a search match, needs the raw text to be seen.
    (when (and after-command here-p
               (not (memq this-command emacsos-tables-motion-commands)))
      (when-let ((ov (cl-find-if (lambda (ov) (< (overlay-start ov) (point) (overlay-end ov)))
                                 (emacsos-tables--overlays window (point) (1+ (point))))))
        (emacsos-tables--reveal window (overlay-start ov))))))

(defun emacsos-tables--after-change (beg end _length)
  "Drop tables an edit touched so the change is visible; open them afterward.
Opening is left to `post-command-hook' to keep redraws out of edits."
  (let ((tables nil))
    (dolist (ov (emacsos-tables--overlays
                 nil (max (point-min) (1- beg)) (min (point-max) (1+ end))))
      ;; The preceding copy owns its newline, but not edits after that newline.
      (when (or (> (overlay-end ov) beg)
                (and (= (overlay-end ov) beg)
                     (not (eq (char-before beg) ?\n))))
        (let ((table (overlay-get ov 'emacsos-tables-table)))
          (unless (memq table tables)
            (when (eq (overlay-get ov 'window) (selected-window))
              (push (copy-marker (overlay-start ov)) emacsos-tables--edited))
            (push table tables)))))
    (when tables
      (dolist (ov (emacsos-tables--overlays))
        (when (memq (overlay-get ov 'emacsos-tables-table) tables)
          (delete-overlay ov)))))
  (emacsos-tables--schedule))

(defun emacsos-tables--open-edited ()
  "Show tables touched by the last command raw in the selected window."
  (when emacsos-tables--edited
    (let ((edited emacsos-tables--edited))
      (setq emacsos-tables--edited nil)
      (dolist (marker edited)
        (when (eq (window-buffer (selected-window)) (current-buffer))
          (emacsos-tables--reveal (selected-window) marker))
        (set-marker marker nil)))))

(defun emacsos-tables--post-command ()
  "Keep raw/wrapped state and folding in step after each command."
  (when emacsos-tables-mode
    (emacsos-tables--row-motion)
    (emacsos-tables--sync t)
    (emacsos-tables--open-edited)
    (emacsos-tables--update-sticky (selected-window))
    ;; Folding changes visibility without editing text.
    (dolist (ov (emacsos-tables--overlays))
      (when (invisible-p (overlay-start ov))
        (push (copy-marker (overlay-start ov)) emacsos-tables--hidden)
        (delete-overlay ov)))
    (when (cl-some (lambda (marker) (not (invisible-p marker)))
                   emacsos-tables--hidden)
      (emacsos-tables--release-hidden)
      (emacsos-tables--schedule))))

(defun emacsos-tables--cancel-timer ()
  "Cancel this buffer's pending presentation work when it is killed."
  (when (timerp emacsos-tables--timer)
    (cancel-timer emacsos-tables--timer)
    (setq emacsos-tables--timer nil)))

(defun emacsos-tables--disable ()
  "Release presentation before a major mode discards buffer-local state."
  (emacsos-tables-mode -1))

;;;; Mode

;;;###autoload
(define-minor-mode emacsos-tables-mode
  "Present Org and registered Markdown tables inline without changing source.
Wide columns shrink and cells wrap over the unchanged source. When a grid
cannot fit, cells stack vertically. RET, TAB or typing reveals editable
source until point leaves; read-only tables remain styled. Missing graphical
glyphs use native width-preserving empty boxes throughout this buffer;
disabling the mode restores its previous missing-glyph display setting."
  :lighter nil
  (emacsos-tables--clear)
  (emacsos-tables--release-revealed)
  (emacsos-tables--release-hidden)
  (mapc (lambda (marker) (set-marker marker nil)) emacsos-tables--edited)
  (setq emacsos-tables--edited nil)
  (when (timerp emacsos-tables--timer)
    (cancel-timer emacsos-tables--timer)
    (setq emacsos-tables--timer nil))
  (let ((hooks '((kill-buffer-hook . emacsos-tables--cancel-timer)
                 (change-major-mode-hook . emacsos-tables--disable)
                 (after-change-functions . emacsos-tables--after-change)
                 (window-size-change-functions . emacsos-tables--schedule-window)
                 (window-buffer-change-functions . emacsos-tables--schedule-window)
                 (window-selection-change-functions . emacsos-tables--schedule-window)
                 (text-scale-mode-hook . emacsos-tables--schedule)
                 (window-scroll-functions . emacsos-tables--update-sticky)
                 (pre-command-hook . emacsos-tables--pre-command)
                 (post-command-hook . emacsos-tables--post-command))))
    (pcase-dolist (`(,hook . ,fn) hooks)
      (if emacsos-tables-mode
          (add-hook hook fn nil t)
        (remove-hook hook fn t))))
  (when emacsos-tables--glyphless-original
    (if (car emacsos-tables--glyphless-original)
        (setq glyphless-char-display (cdr emacsos-tables--glyphless-original))
      (kill-local-variable 'glyphless-char-display))
    (setq emacsos-tables--glyphless-original nil))
  (if emacsos-tables-mode
      (progn
        ;; Hex-code boxes have digit-based widths, not character-column widths.
        (setq emacsos-tables--glyphless-original
              (cons (local-variable-p 'glyphless-char-display)
                    glyphless-char-display))
        (setq-local glyphless-char-display (copy-sequence glyphless-char-display))
        (let ((method (char-table-extra-slot glyphless-char-display 0)))
          (set-char-table-extra-slot
           glyphless-char-display 0
           (cons 'empty-box (if (consp method) (cdr method) method))))
        (emacsos-tables--schedule))
    (dolist (window (get-buffer-window-list nil nil t))
      (emacsos-tables--update-sticky window))))

(provide 'emacsos-tables)
;;; emacsos-tables.el ends here
