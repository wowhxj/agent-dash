;;; agent-dash-pi-commands.el --- Pi native command routing -*- lexical-binding: t; -*-

;;; Commentary:
;; Pi's RPC catalog omits TUI builtins.  Read the installed Pi catalog, and
;; use a no-inference control channel for the optional authentication bridge.

;;; Code:
(require 'agent-dash-core)
(require 'agent-dash-holder)
(require 'subr-x)
(defvar agent-dash-pi-executable)
(declare-function agent-dash-pi--request "agent-dash-pi")
(declare-function agent-dash-pi-reload "agent-dash-pi")
(declare-function agent-dash-pi--refresh-stats "agent-dash-pi")
(declare-function agent-dash-pi--on-state "agent-dash-pi")
(declare-function agent-dash-pi--load-history "agent-dash-pi")
(declare-function agent-dash-refresh-chat "agent-dash-ui")
(declare-function agent-dash-queue-managed-p "agent-dash-queue")
(declare-function agent-dash-backend-commands "agent-dash-core")

(defconst agent-dash-pi-bridge-file
  (expand-file-name "agent-dash-pi-bridge.mjs"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "Extension shipped alongside the Pi client.")

(defconst agent-dash-pi--reserved-commands
  '("settings" "model" "tree" "thinking" "scoped-models" "export" "import"
    "share" "bug" "copy" "name" "session" "changelog" "hotkeys" "fork" "clone"
    "trust" "login" "logout" "new" "compact" "resume" "reload" "quit")
  "Fail-closed reserve when the installed Pi directory cannot be read.")

(defun agent-dash-pi-native-commands (session)
  "Return native commands for SESSION, preferring the running Pi's catalog."
  (or (agent-dash-data session :pi-native-commands)
      (agent-dash-data session :pi-local-native-commands)
      (let ((commands
             (condition-case nil
                 (with-temp-buffer
                   (let ((coding-system-for-read 'utf-8-unix))
                     (when (eq 0 (process-file
                                  "node" nil (list (current-buffer) nil) nil
                                  agent-dash-pi-bridge-file "--catalog"
                                  (or (executable-find agent-dash-pi-executable)
                                      agent-dash-pi-executable)))
                       (agent-dash-command-entries
                        (agent-dash-json-read (buffer-string))))))
               (error nil))))
        (setq commands (cons '("attach" . "Open a Pi background shell in Emacs")
                             (or commands
                                 (mapcar (lambda (name)
                                           (cons name "Pi native command (catalog unavailable)"))
                                         agent-dash-pi--reserved-commands))))
        (agent-dash-set-data session :pi-local-native-commands commands)
        commands)))

(defun agent-dash-pi-native-command-p (session text)
  "Whether TEXT starts a native command for SESSION."
  (and (string-match "\\`/\\([^[:space:]]+\\)" text)
       (assoc (match-string 1 text) (agent-dash-pi-native-commands session))))

(defun agent-dash-pi-command-catalog (session entries)
  "Merge native commands into RPC ENTRIES for SESSION; hide the bridge entry."
  (let (ordinary)
    (agent-dash-set-data session :pi-bridge nil)
    (agent-dash-set-data session :pi-native-commands nil)
    (dolist (entry entries)
      (let ((name (agent-dash-jget entry "name"))
            (description (or (agent-dash-jget entry "description") "")))
        (if (equal name "agent-dash-native")
            (when (string-prefix-p "agent-dash-native-v1:" description)
              (condition-case nil
                  (let ((commands (agent-dash-command-entries
                                   (agent-dash-json-read (substring description 21)))))
                    (when commands
                      (agent-dash-set-data session :pi-native-commands
                                           (cons '("attach" . "Open a Pi background shell in Emacs")
                                                 commands))
                      (agent-dash-set-data session :pi-bridge t)))
                (json-error nil)))
          (push entry ordinary))))
    (append (mapcar (lambda (entry)
                      (cons (car entry)
                            (concat (if (equal (car entry) "reload")
                                        "Restart Pi and resume saved session (asks first)"
                                      (cdr entry))
                                    (unless (member (car entry)
                                                    '("attach" "model" "thinking" "export" "copy"
                                                      "hotkeys" "name" "session" "login" "logout"
                                                      "fork" "clone" "tree" "changelog"
                                                      "new" "compact" "resume" "reload" "quit"))
                                      " [Pi terminal UI; never sent to a model]"))))
                    (agent-dash-pi-native-commands session))
            (assoc-delete-all "attach" (agent-dash-command-entries (nreverse ordinary))))))

(defun agent-dash-pi--native-timeout (session id)
  "Report a missing bridge acknowledgement for SESSION operation ID."
  (when (equal id (car (agent-dash-data session :pi-native-pending)))
    (agent-dash-set-data session :pi-native-pending nil)
    (agent-dash-set-data session :pi-native-timer nil)
    (agent-dash-emit session
                     '(:type notice :level error
                             :text "Pi bridge unavailable; stop/resume Pi. Nothing was resent."))))

(defun agent-dash-pi--native-refresh (session)
  "Refresh native SESSION metadata after a command, without inference."
  (agent-dash-pi--request session '(:type "get_state")
                          (apply-partially #'agent-dash-pi--on-state session))
  (agent-dash-pi--refresh-stats session))

(defvar agent-dash-pi-shell-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map [remap self-insert-command] #'agent-dash-pi-shell-send-key)
    (dolist (key '("RET" "TAB" "DEL" "<return>" "<tab>" "<backspace>"
                   "<up>" "<down>" "<left>" "<right>" "<escape>"))
      (define-key map (kbd key) #'agent-dash-pi-shell-send-key))
    (define-key map (kbd "C-c C-c") #'agent-dash-pi-shell-send-key)
    (define-key map (kbd "C-c C-d") #'agent-dash-pi-shell-send-key)
    (define-key map (kbd "C-c C-o") #'browse-url-at-point)
    (define-key map (kbd "C-c C-q") #'kill-current-buffer)
    map)
  "Keymap for an attached Pi background shell.")

(define-derived-mode agent-dash-pi-shell-mode fundamental-mode "Pi Shell"
  "Display an attached Pi shell and forward typed keys.
\\<agent-dash-pi-shell-mode-map>Use \\[kill-current-buffer] to detach and
\\[browse-url-at-point] to open the URL at point."
  (setq-local buffer-read-only t)
  (setq-local truncate-lines t)
  (buffer-disable-undo))

(defun agent-dash-pi-shell-send-key ()
  "Send the keyboard event to the attached shell."
  (interactive)
  (let ((process (get-buffer-process (current-buffer)))
        (text (pcase last-command-event
                ((or 'return 13) "\r")
                ((or 'tab 9) "\t")
                ((or 'backspace 127) "\177")
                ('up "\e[A") ('down "\e[B") ('right "\e[C") ('left "\e[D")
                ('escape "\e")
                ((and (pred characterp) event) (char-to-string event)))))
    (unless (and process (process-live-p process)) (user-error "Pi shell disconnected"))
    (when text (process-send-string process (concat (json-serialize text) "\n")))))

(defun agent-dash-pi--shell-filter (process chunk)
  "Display the last complete shell screen from PROCESS output CHUNK."
  (when-let* ((buffer (process-buffer process)) ((buffer-live-p buffer)))
    (let* ((text (concat (process-get process 'pending) chunk))
           (lines (split-string text "\n"))
           (partial (car (last lines)))
           (frame (car (last lines 2))))
      (process-put process 'pending partial)
      (when (cdr lines)
        (let* ((screen (agent-dash-json-read frame))
               (rows (agent-dash-jget screen "lines")))
          (with-current-buffer buffer
            (let ((inhibit-read-only t) (line (line-number-at-pos)) (column (current-column)))
              (erase-buffer)
              (insert (string-join rows "\n"))
              (goto-char (point-min))
              (forward-line (1- line))
              (move-to-column column))
            (when (agent-dash-jget screen "exited")
              (process-put process 'exited t)
              (setq header-line-format "Shell exited.  C-c C-q closes this view."))))))))

(defun agent-dash-pi--open-shell (terminal)
  "Open the private socket described by TERMINAL in a shell buffer."
  (let* ((path (agent-dash-jget terminal "path"))
         (id (agent-dash-jget terminal "sessionId"))
         (buffer (generate-new-buffer (format "*Pi Shell: %s*" id))))
    (condition-case err
        (progn
          (with-current-buffer buffer
            (agent-dash-pi-shell-mode)
            (setq header-line-format "RET sends Enter.  C-c C-o opens URL.  C-c C-q detaches.")
            (let ((process
                   (make-network-process
                    :name "agent-dash-pi-shell" :buffer buffer :family 'local
                    :service path :coding 'utf-8-unix :noquery t
                    :filter #'agent-dash-pi--shell-filter
                    :sentinel (lambda (proc _event)
                                (when-let* (((not (or (process-live-p proc)
                                                      (process-get proc 'exited))))
                                            (buf (process-buffer proc)) ((buffer-live-p buf)))
                                  (with-current-buffer buf
                                    (setq header-line-format
                                          "Shell disconnected.  C-c C-q closes this view.")))))))
              (add-hook 'kill-buffer-hook (lambda () (delete-process process)) nil t)))
          (pop-to-buffer buffer))
      (error (kill-buffer buffer) (signal (car err) (cdr err))))))

(defun agent-dash-pi-native-record (session record)
  "Handle a private native-command RECORD for SESSION, without storing input."
  (let ((id (agent-dash-jget record "id"))
        (kind (agent-dash-jget record "type")))
    (when (and (stringp id)
               (member kind '("agent_dash_native_started" "agent_dash_native_result"))
               (equal id (car (agent-dash-data session :pi-native-pending))))
      (when-let* ((timer (agent-dash-data session :pi-native-timer)))
        (cancel-timer timer)
        (agent-dash-set-data session :pi-native-timer nil))
      (when (equal kind "agent_dash_native_result")
        (agent-dash-set-data session :pi-native-pending nil)
        (agent-dash-set-data session :command-catalog nil)
        (agent-dash-set-data session :commands-loaded nil)
        (when (and (equal (agent-dash-jget record "command") "tree")
                   (agent-dash-jget record "success"))
          (setf (agent-dash-session-items session) nil
                (agent-dash-session-index session) (make-hash-table :test #'equal))
          (when-let* ((buffer (agent-dash-session-buffer session)) ((buffer-live-p buffer)))
            (with-current-buffer buffer (agent-dash-refresh-chat)))
          (agent-dash-pi--load-history session))
        (if (equal (agent-dash-jget record "command") "attach")
            (condition-case err
                (if-let* ((terminal (agent-dash-jget record "terminal")))
                    (agent-dash-pi--open-shell terminal)
                  (agent-dash-emit session (list :type 'notice :level 'error
                                                 :text (agent-dash-jget record "message"))))
              (error (agent-dash-emit session (list :type 'notice :level 'error
                                                    :text (error-message-string err)))))
          (agent-dash-emit session
                           (list :type 'notice
                                 :level (if (agent-dash-jget record "success") 'info 'error)
                                 :text (or (agent-dash-jget record "message")
                                           "Pi command finished")))
          (agent-dash-pi--native-refresh session))))))

(defun agent-dash-pi--bridge-command (session name args)
  "Execute NAME and ARGS in SESSION through the non-model bridge channel."
  (unless (agent-dash-data session :pi-bridge)
    (agent-dash-backend-commands 'pi session))
  (unless (agent-dash-data session :pi-bridge)
    (user-error "Pi bridge is not loaded: /quit, then restore from Hub (not sent)"))
  (when (agent-dash-data session :pi-native-pending)
    (user-error "A Pi native command is already pending"))
  (let* ((id (agent-dash-uuid))
         (payload (base64-encode-string
                   (encode-coding-string (json-serialize (list :id id :command name :args args))
                                         'utf-8-unix) t)))
    (agent-dash-set-data session :pi-native-pending (cons id name))
    (agent-dash-set-data session :pi-native-timer
                         (run-at-time 5 nil #'agent-dash-pi--native-timeout session id))
    (condition-case err
        (agent-dash-holder-write
         session (list :type "extension_ui_response"
                       :id (concat "agent-dash-native:" id) :value payload))
      (error
       (cancel-timer (agent-dash-data session :pi-native-timer))
       (agent-dash-set-data session :pi-native-pending nil)
       (agent-dash-set-data session :pi-native-timer nil)
       (signal (car err) (cdr err))))))

(defun agent-dash-pi-native-reset (session)
  "Forget bridge operation state after SESSION's process exits."
  (when-let* ((timer (agent-dash-data session :pi-native-timer))) (cancel-timer timer))
  (dolist (key (list :pi-native-pending :pi-native-timer :pi-switch-pending
                     :pi-bridge :commands-loaded :command-catalog))
    (agent-dash-set-data session key nil)))

(defun agent-dash-pi--native-query (session request)
  "Read REQUEST from SESSION, or fail without sending a model prompt."
  (let (done result failure)
    (agent-dash-pi--request session request
                            (lambda (ok data error)
                              (setq done t result data failure (unless ok error))))
    (let ((deadline (+ (float-time) 3)))
      (while (and (not done) (< (float-time) deadline))
        (accept-process-output nil 0.02)))
    (unless done (user-error "Pi query timed out; command not sent to a model"))
    (when failure (user-error "Pi: %s" failure))
    result))

(defun agent-dash-pi--tree-choices (nodes &optional depth)
  "Flatten tree NODES into completion choices, indenting at DEPTH."
  (let ((depth (or depth 0)) result)
    (dolist (node nodes)
      (let* ((entry (agent-dash-jget node "entry"))
             (id (agent-dash-jget entry "id"))
             (role (or (agent-dash-jget entry "message" "role")
                       (agent-dash-jget entry "type") "entry"))
             (text (agent-dash-json-text (agent-dash-jget entry "message" "content"))))
        (when (stringp id)
          (push (cons (format "%s%s %s: %s" (make-string (* depth 2) ?\s) id role
                              (truncate-string-to-width
                               (replace-regexp-in-string "[\n\r]+" " " text) 80 nil nil t))
                      id) result))
        (let ((children (agent-dash-pi--tree-choices
                         (agent-dash-jget node "children") (1+ depth))))
          (setq result (nconc (nreverse children) result)))))
    (nreverse result)))

(defun agent-dash-pi--navigate-tree (session args)
  "Select and navigate a tree node ARGS for SESSION."
  (when (or (agent-dash-data session :pi-native-pending)
            (agent-dash-session-requests session)
            (and (fboundp 'agent-dash-queue-managed-p) (agent-dash-queue-managed-p session)))
    (user-error "Finish pending requests and queued messages before navigating"))
  (unless (agent-dash-data session :pi-bridge)
    (agent-dash-backend-commands 'pi session))
  (unless (agent-dash-data session :pi-bridge)
    (user-error "Pi bridge unavailable; /tree was not sent"))
  (let* ((data (agent-dash-pi--native-query session '(:type "get_tree")))
         (choices (agent-dash-pi--tree-choices (agent-dash-jget data "tree")))
         (target (if (string-empty-p args)
                     (cdr (assoc (completing-read "Pi tree: " choices nil t) choices)) args)))
    (unless (member target (mapcar #'cdr choices)) (user-error "Unknown tree entry"))
    (let* ((id (agent-dash-uuid))
           (payload (base64-encode-string
                     (encode-coding-string
                      (json-serialize (list :id id :command "tree" :args target)) 'utf-8-unix) t)))
      (agent-dash-set-data session :pi-native-pending (cons id "tree"))
      (agent-dash-pi--request
       session (list :type "prompt" :message (concat "/agent-dash-native " payload))
       (lambda (ok _data error)
         (unless ok
           (agent-dash-set-data session :pi-native-pending nil)
           (agent-dash-emit session (list :type 'notice :level 'error :text error))))))))

(defun agent-dash-pi--switch-complete (session ok state error)
  "Reconcile SESSION after a Pi session change; use STATE when OK, else ERROR."
  (if (not ok)
      (agent-dash-emit session (list :type 'notice :level 'error
                                     :text (format "Pi session changed; state unavailable: %s"
                                                   error)))
    (let ((sid (agent-dash-jget state "sessionId")))
      (if (not (and (stringp sid) (not (string-empty-p sid))))
          (agent-dash-emit session (list :type 'notice :level 'error
                                         :text "Pi session changed; missing new session ID"))
        (condition-case err
            (progn
              (agent-dash-holder-set-sid session sid)
              (setf (agent-dash-session-items session) nil
                    (agent-dash-session-index session) (make-hash-table :test #'equal)
                    (agent-dash-session-meta session) nil)
              (agent-dash-set-data session :history-loaded nil)
              (when-let* ((buffer (agent-dash-session-buffer session)) ((buffer-live-p buffer)))
                (with-current-buffer buffer (agent-dash-refresh-chat)))
              (agent-dash-pi--on-state session t state nil)
              (agent-dash-pi--load-history session)
              (agent-dash-set-data session :pi-switch-pending nil)
              (run-hook-with-args 'agent-dash-session-change-functions session))
          (error (agent-dash-emit session (list :type 'notice :level 'error
                                                :text (format "Pi session changed: %s"
                                                              (error-message-string err))))))))))

(defun agent-dash-pi--switch-command (session request)
  "Run a session-changing RPC REQUEST for SESSION, then reload its history."
  (when (or (agent-dash-data session :pi-switch-pending)
            (agent-dash-data session :pi-native-pending)
            (agent-dash-session-requests session)
            (and (fboundp 'agent-dash-queue-managed-p) (agent-dash-queue-managed-p session)))
    (user-error "Finish pending requests and queued messages before switching sessions"))
  (agent-dash-set-data session :pi-switch-pending t)
  (condition-case err
      (agent-dash-pi--request
       session request
       (lambda (ok data error)
         (cond
          ((not ok)
           (agent-dash-set-data session :pi-switch-pending nil)
           (agent-dash-emit session (list :type 'notice :level 'error :text error)))
          ((agent-dash-jget data "cancelled")
           (agent-dash-set-data session :pi-switch-pending nil)
           (agent-dash-emit session '(:type notice :text "Pi session change cancelled")))
          (t (agent-dash-pi--request
              session '(:type "get_state")
              (apply-partially #'agent-dash-pi--switch-complete session))))))
    (error (agent-dash-set-data session :pi-switch-pending nil)
           (signal (car err) (cdr err)))))

(defun agent-dash-pi-native-execute (session name args)
  "Execute native NAME with ARGS for SESSION, or refuse it without inference."
  (unless (or (equal name "attach") (eq (agent-dash-session-state session) 'idle))
    (user-error "Wait for Pi to become idle before /%s" name))
  (when (agent-dash-data session :pi-switch-pending)
    (user-error "Wait for the Pi session change to finish"))
  (when (and (member name '("login" "logout"))
             (not (string-match-p "\\`[a-zA-Z0-9_.-]*\\'" args)))
    (user-error "Use /%s [provider-id]; enter credentials only in the secure dialog" name))
  (pcase name
    ((or "attach" "login" "logout") (agent-dash-pi--bridge-command session name args))
    ("tree" (agent-dash-pi--navigate-tree session args))
    ("clone"
     (unless (string-empty-p args) (user-error "Use /clone without arguments"))
     (agent-dash-pi--switch-command session '(:type "clone")))
    ("fork"
     (let* ((data (agent-dash-pi--native-query session '(:type "get_fork_messages")))
            (messages (agent-dash-jget data "messages"))
            (choices (mapcar (lambda (entry)
                               (let ((id (agent-dash-jget entry "entryId"))
                                     (text (agent-dash-jget entry "text")))
                                 (cons (format "%s  %s" id (truncate-string-to-width
                                                            (or text "") 100 nil nil t)) id)))
                             messages))
            (id (if (string-empty-p args)
                    (cdr (assoc (completing-read "Fork before message: " choices nil t) choices))
                  args)))
       (unless (member id (mapcar #'cdr choices)) (user-error "Unknown fork message"))
       (agent-dash-pi--switch-command session (list :type "fork" :entryId id))))
    ("reload"
     (unless (string-empty-p args) (user-error "Use /reload without arguments"))
     (agent-dash-pi-reload session))
    ("model"
     (let ((model (if (string-empty-p args)
                      (completing-read "Pi model: " (agent-dash-backend-models 'pi session) nil t)
                    args)))
       (unless (string-match-p "\\`[^/]+/.+\\'" model)
         (user-error "Use /model provider/model-id"))
       (agent-dash-backend-set-model 'pi session model)))
    ("name"
     (when (string-empty-p args) (user-error "Use /name <session name>"))
     (agent-dash-pi--native-query session (list :type "set_session_name" :name args))
     (agent-dash-pi--native-refresh session))
    ("session"
     (let ((stats (agent-dash-pi--native-query session '(:type "get_session_stats"))))
       (agent-dash-emit session
                        (list :type 'notice :level 'info
                              :text (format "Session: %s\nFile: %s\nUsers: %s · Assistants: %s"
                                            (agent-dash-jget stats "sessionId")
                                            (agent-dash-jget stats "sessionFile")
                                            (agent-dash-jget stats "userMessages")
                                            (agent-dash-jget stats "assistantMessages"))))))
    ("copy"
     (let ((text (agent-dash-jget (agent-dash-pi--native-query
                                   session '(:type "get_last_assistant_text")) "text")))
       (unless (and (stringp text) (not (string-empty-p text)))
         (user-error "No Pi assistant reply to copy"))
       (kill-new text)
       (message "Copied Pi's last reply")))
    ("hotkeys" (describe-mode))
    ("changelog"
     (unless (string-empty-p args) (user-error "Use /changelog without arguments"))
     (let* ((executable (or (executable-find agent-dash-pi-executable)
                            (user-error "Cannot find Pi executable")))
            (dir (file-name-directory (file-truename executable)))
            (file (seq-find #'file-readable-p
                            (mapcar (lambda (path) (expand-file-name path dir))
                                    '("../CHANGELOG.md" "CHANGELOG.md")))))
       (unless file (user-error "Pi changelog unavailable for this installation"))
       (view-file file)))
    ("thinking"
     (let* ((levels (agent-dash-jget (agent-dash-pi--native-query
                                      session '(:type "get_available_thinking_levels")) "levels"))
            (level (if (string-empty-p args)
                       (completing-read "Thinking: " levels nil t) args)))
       (unless (member level levels)
         (user-error "Unknown Pi thinking level"))
       (agent-dash-pi--request session (list :type "set_thinking_level" :level level)
                               (lambda (ok _data error)
                                 (if ok (agent-dash-pi--native-refresh session)
                                   (agent-dash-emit session (list :type 'notice :level 'error
                                                                  :text error)))))))
    ("export"
     (if (equal (file-name-extension args) "jsonl")
         (let* ((state (agent-dash-pi--native-query session '(:type "get_state")))
                (entries (agent-dash-pi--native-query session '(:type "get_entries")))
                (source (agent-dash-jget state "sessionFile"))
                (leaf (agent-dash-jget entries "leafId"))
                (target (expand-file-name args (agent-dash-session-root session)))
                (by-id (make-hash-table :test #'equal)) header branch)
           (unless (and (stringp source) (file-readable-p source))
             (user-error "The current Pi session has no readable session file"))
           (with-temp-buffer
             (insert-file-contents source)
             (goto-char (point-min))
             (setq header (buffer-substring-no-properties (line-beginning-position)
                                                          (line-end-position)))
             (forward-line 1)
             (while (not (eobp))
               (let* ((line (buffer-substring-no-properties (line-beginning-position)
                                                            (line-end-position)))
                      (entry (agent-dash-json-read line)))
                 (puthash (agent-dash-jget entry "id") (cons entry line) by-id))
               (forward-line 1)))
           (let ((seen (make-hash-table :test #'equal)))
             (while leaf
               (when (gethash leaf seen) (user-error "Cycle in Pi session history"))
               (puthash leaf t seen)
               (let ((entry (gethash leaf by-id)))
                 (unless entry (user-error "Pi session history changed; retry export"))
                 (push (cdr entry) branch)
                 (setq leaf (agent-dash-jget (car entry) "parentId")))))
           (with-temp-buffer
             (insert header "\n" (mapconcat #'identity branch "\n"))
             (when branch (insert "\n"))
             (write-region (point-min) (point-max) target nil 'silent nil 'excl))
           (agent-dash-emit session (list :type 'notice :level 'info
                                          :text (format "Exported: %s" target))))
       (when (and (not (string-empty-p args))
                  (not (member (file-name-extension args) '("html" "htm"))))
         (user-error "Use /export [file.html|file.jsonl]"))
       (agent-dash-pi--request
        session (append '(:type "export_html")
                        (unless (string-empty-p args)
                          (list :outputPath
                                (expand-file-name args (agent-dash-session-root session)))))
        (lambda (ok data error)
          (agent-dash-emit session (list :type 'notice :level (if ok 'info 'error)
                                         :text (if ok (format "Exported: %s"
                                                              (agent-dash-jget data "path"))
                                                 error)))))))
    (_ (user-error "/%s needs the Pi terminal UI; it was not sent to a model" name))))

(provide 'agent-dash-pi-commands)
;;; agent-dash-pi-commands.el ends here
