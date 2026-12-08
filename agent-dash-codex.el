;;; agent-dash-codex.el --- Codex backend for agent-dash -*- lexical-binding: t; -*-

;;; Commentary:

;; `codex app-server' (JSON-RPC 2.0 on stdio) run by the generic holder.
;; The server chooses the thread id, recorded in the holder directory so
;; a later resume finds the live instance.  Attaching replays the whole
;; holder log: item ids are stable, so replay and live updates merge.

;;; Code:

(require 'agent-dash-core)
(require 'agent-dash-images)
(require 'agent-dash-holder)

(defgroup agent-dash-codex nil "Codex backend of `agent-dash'." :group 'agent-dash)

(defcustom agent-dash-codex-executable "codex"
  "Codex executable."
  :type 'string)

(defcustom agent-dash-codex-directory (or (getenv "CODEX_HOME") "~/.codex/")
  "Codex native history directory."
  :type 'directory)

(add-to-list 'agent-dash-backends 'codex t)

(defconst agent-dash-codex--client
  '(:clientInfo (:name "agent-dash" :version "0.1.0"))
  "Initialize parameters.")

(cl-defmethod agent-dash-backend-capabilities ((_ (eql codex)))
  "Codex implementation of `agent-dash-backend-capabilities'."
  (list :quit 'stop :steer t :images t :models t))

(defvar agent-dash-codex--windows-command-cache nil
  "Discovered command for the native Windows Codex App Server.")

(defconst agent-dash-codex--windows-discovery
  (concat "$app=Get-AppxPackage -Name OpenAI.Codex; "
          "$codex=if ($app) { Join-Path $app.InstallLocation 'app/resources/codex.exe' } "
          "else { (Get-Command codex.exe -ErrorAction SilentlyContinue).Source }; ")
  "PowerShell code locating Windows Codex for the current Windows user.")

(defun agent-dash-codex--windows-command ()
  "Find the Windows Codex App Server under WSL's default Codex settings."
  (when (and (equal agent-dash-codex-executable "codex")
             (equal agent-dash-codex-directory "~/.codex/")
             (not (getenv "CODEX_HOME"))
             (executable-find "wslpath"))
    (or agent-dash-codex--windows-command-cache
        (when-let* ((powershell (agent-dash-wsl-powershell)))
          (with-temp-buffer
            (when (eql 0 (process-file
                          powershell nil '(t nil) nil "-NoProfile" "-NonInteractive" "-Command"
                          (concat "[Console]::OutputEncoding=[Text.Encoding]::UTF8; "
                                  agent-dash-codex--windows-discovery "$codex")))
              (let ((path (string-trim (string-remove-prefix "\ufeff" (buffer-string)))))
                (when (string-match-p "\\`[a-zA-Z]:[\\\\/][^\r\n]+\\.exe\\'" path)
                  (setq agent-dash-codex--windows-command-cache
                        (list powershell "-NoProfile" "-NonInteractive" "-Command"
                              (concat agent-dash-codex--windows-discovery
                                      "if (!$codex) { exit 127 }; "
                                      "& $codex app-server; exit $LASTEXITCODE")))))))))))

(defun agent-dash-codex--command ()
  "Return the app-server command line."
  (or (agent-dash-codex--windows-command)
      (list (or (executable-find agent-dash-codex-executable)
                (user-error "Cannot find `%s'" agent-dash-codex-executable))
            "app-server")))

;;;; Records

(defun agent-dash-codex--input-text (content)
  "Return the text of UserInput list CONTENT."
  (mapconcat (lambda (i)
               (if (equal (agent-dash-jget i "type") "text") (agent-dash-jget i "text") ""))
             content ""))

(defun agent-dash-codex--tool-status (status)
  "Map Codex item STATUS to a tool status."
  (pcase status
    ("completed" 'success)
    ((or "failed" "declined") 'error)
    (_ 'running)))

(defun agent-dash-codex--message-time (item params field)
  "Return a timestamp plist from millisecond FIELD of ITEM or PARAMS."
  (let ((ms (or (agent-dash-jget item field) (agent-dash-jget params field))))
    (when (and (numberp ms) (>= ms 0))
      (list :timestamp (/ ms 1000.0)))))

(defun agent-dash-codex--item (session item &optional method params)
  "Emit Codex thread ITEM for SESSION.
METHOD and PARAMS describe a live notification when supplied."
  (let ((id (agent-dash-jget item "id")))
    (pcase (agent-dash-jget item "type")
      ("userMessage"
       (agent-dash-emit
        session (append (list :type 'user :id id
                              :text (agent-dash-codex--input-text
                                     (agent-dash-jget item "content"))
                              :images (agent-dash-images-from-blocks
                                       (agent-dash-jget item "content") t))
                        (agent-dash-codex--message-time item params "startedAtMs"))))
      ("agentMessage"
       (let ((phase (agent-dash-jget item "phase"))
             (final (not (equal method "item/started"))))
         (agent-dash-emit
          session (append (list :type 'assistant :id id :final final
                                :text (or (agent-dash-jget item "text") ""))
                          (when final
                            (agent-dash-codex--message-time item params "completedAtMs"))
                          (pcase phase
                            ((or "commentary" "partial_answer")
                             '(:intermediate t :reply nil))
                            ("final_answer" (when final '(:intermediate nil :reply t))))))))
      ("imageGeneration"
       (let* ((path (agent-dash-jget item "savedPath"))
              (result (agent-dash-jget item "result"))
              (data-url (and (stringp result)
                             (string-match
                              "\\`data:\\(image/[^;,]+\\);base64,\\(.*\\)\\'" result)))
              (data (if data-url (match-string 2 result) result))
              (mime (if data-url (match-string 1 result) "image/png"))
              (image (or (and path (not (file-remote-p path))
                              (file-in-directory-p path (agent-dash-session-root session))
                              (condition-case nil (agent-dash-image-from-file path) (error nil)))
                         (list :data data :mime-type mime
                               :file path :ask-file (and path t) :name "generated image"))))
         (agent-dash-emit
          session (append (list :type 'assistant :id id :text "" :final t :images (list image))
                          (agent-dash-codex--message-time item params "completedAtMs")))))
      ("reasoning"
       (let ((text (string-join (or (agent-dash-jget item "summary")
                                    (agent-dash-jget item "content"))
                                "\n")))
         (unless (string-empty-p text)
           (agent-dash-emit session (list :type 'assistant :id id :text "" :thinking text
                                          :final t)))))
      ("commandExecution"
       (agent-dash-emit session (list :type 'tool :id id :name "bash"
                                      :args (agent-dash-jget item "command")
                                      :output (agent-dash-jget item "aggregatedOutput")
                                      :status (agent-dash-codex--tool-status
                                               (agent-dash-jget item "status")))))
      ("fileChange"
       (agent-dash-emit session (list :type 'tool :id id :name "edit"
                                      :args (mapconcat (lambda (c)
                                                         (or (agent-dash-jget c "path") ""))
                                                       (agent-dash-jget item "changes") " ")
                                      :status (agent-dash-codex--tool-status
                                               (agent-dash-jget item "status")))))
      ("mcpToolCall"
       (agent-dash-emit session (list :type 'tool :id id
                                      :name (format "%s.%s" (agent-dash-jget item "server")
                                                    (agent-dash-jget item "tool"))
                                      :args (format "%s" (or (agent-dash-jget item "arguments") ""))
                                      :images (agent-dash-images-from-blocks
                                               (agent-dash-jget item "result" "content"))
                                      :output (or (agent-dash-jget item "error" "message")
                                                  (agent-dash-json-text
                                                   (agent-dash-jget item "result" "content")))
                                      :status (agent-dash-codex--tool-status
                                               (agent-dash-jget item "status")))))
      ("contextCompaction"
       (agent-dash-emit session (list :type 'notice :id id :text "earlier context compacted")))
      ;; plans, web searches and subagents are not shown.
      (_ nil))))

(defun agent-dash-codex--thread (session thread)
  "Adopt THREAD from a thread/start, /resume or /read result for SESSION."
  (unless (agent-dash-data session :sid)
    (agent-dash-holder-set-sid session (agent-dash-jget thread "id")))
  (when-let* ((name (agent-dash-jget thread "name")))
    (agent-dash-emit session (list :type 'meta :title name)))
  (dolist (turn (agent-dash-jget thread "turns"))
    (let ((agent-dash-replaying t))
      (dolist (item (agent-dash-jget turn "items"))
        (agent-dash-codex--item session item)))))

(defun agent-dash-codex--append (session key params)
  "Append the delta in PARAMS to SESSION's text KEY of its item.
Return (ITEM-ID . WHOLE-TEXT)."
  (let ((table (or (agent-dash-data session key)
                   (agent-dash-set-data session key (make-hash-table :test #'equal))))
        (id (agent-dash-jget params "itemId")))
    (cons id (puthash id (concat (gethash id table "") (agent-dash-jget params "delta")) table))))

(defun agent-dash-codex--server-request (session record)
  "Turn server request RECORD of SESSION into a request event, or refuse it."
  (let ((id (agent-dash-jget record "id"))
        (params (agent-dash-jget record "params")))
    (pcase (agent-dash-jget record "method")
      ((or "item/commandExecution/requestApproval" "item/fileChange/requestApproval")
       (agent-dash-emit session
                        (list :type 'request :id id :kind 'permission
                              :title (format "Codex wants to %s%s"
                                             (or (agent-dash-jget params "command") "change files")
                                             (if-let* ((r (agent-dash-jget params "reason")))
                                                 (format " (%s)" r) "")))))
      ("item/tool/requestUserInput"
       (let ((questions (agent-dash-jget params "questions")))
         (agent-dash-set-data session :questions
                              (cons (cons id questions) (agent-dash-data session :questions)))
         (agent-dash-emit session
                          (list :type 'request :id id :kind 'questions :title "Codex asks"
                                :questions
                                (mapcar (lambda (q)
                                          (list :question (agent-dash-jget q "question")
                                                :options (agent-dash-labels
                                                          (agent-dash-jget q "options"))))
                                        questions)))))
      (method (agent-dash-holder-reply session id nil
                                       (format "%s is not supported by agent-dash" method))))))

(defun agent-dash-codex--record (session record)
  "Translate app-server RECORD into events of SESSION."
  (let ((method (agent-dash-jget record "method"))
        (params (agent-dash-jget record "params")))
    (cond
     ((equal (agent-dash-jget record "type") "agent_dash_exit")
      (agent-dash-emit session '(:type run :state dead))
      (agent-dash-emit session (list :type 'notice :level 'warning
                                     :text (format "Codex exited (code %s); C-c C-r resumes"
                                                   (agent-dash-jget record "code")))))
     ;; A response: ours, or one from the replayed log that carries a thread.
     ((not method)
      (unless (agent-dash-holder-settle session record)
        (when-let* ((thread (agent-dash-jget record "result" "thread")))
          (agent-dash-codex--thread session thread))))
     ((agent-dash-jget record "id") (agent-dash-codex--server-request session record))
     (t
      (pcase method
        ("turn/started"
         (agent-dash-set-data session :turn (agent-dash-jget params "turn" "id"))
         (agent-dash-emit session '(:type run :state running)))
        ("turn/completed"
         (when (or (agent-dash-jget params "turn" "error")
                   (when-let* ((status (agent-dash-jget params "turn" "status")))
                     (not (equal status "completed"))))
           (agent-dash-delivery-result session (agent-dash-data session :queue-inflight) nil))
         (when-let* ((error (agent-dash-jget params "turn" "error" "message")))
           (agent-dash-emit session (list :type 'notice :level 'error :text error)))
         (agent-dash-emit session
                          (list :type 'run :state 'idle
                                :outcome (cond
                                          ((equal (agent-dash-jget params "turn" "status")
                                                  "interrupted") 'cancelled)
                                          ((or (agent-dash-jget params "turn" "error")
                                               (equal (agent-dash-jget params "turn" "status")
                                                      "failed")) 'error)
                                          (t 'ended)))))
        ((or "item/started" "item/completed")
         (agent-dash-codex--item session (agent-dash-jget params "item") method params))
        ("item/agentMessage/delta"
         (let ((text (agent-dash-codex--append session :texts params)))
           (agent-dash-emit session (list :type 'assistant :id (car text) :text (cdr text)))))
        ((or "item/reasoning/summaryTextDelta" "item/reasoning/textDelta")
         (let ((text (agent-dash-codex--append session :thoughts params)))
           (agent-dash-emit session (list :type 'assistant :id (car text) :text ""
                                          :thinking (cdr text)))))
        ("item/commandExecution/outputDelta"
         (let ((text (agent-dash-codex--append session :outputs params)))
           (agent-dash-emit session (list :type 'tool :id (car text) :output (cdr text)))))
        ("serverRequest/resolved"
         (agent-dash-emit session (list :type 'request-done
                                        :id (agent-dash-jget params "requestId"))))
        ("thread/name/updated"
         (agent-dash-emit session (list :type 'meta :title (agent-dash-jget params "name"))))
        ("error"
         (agent-dash-emit session (list :type 'notice :level 'error
                                        :text (or (agent-dash-jget params "error" "message")
                                                  "Codex error"))))
        ;; Token usage, diffs, plans, account and MCP status: not shown.
        (_ nil))))))

;;;; Backend methods

(cl-defmethod agent-dash-backend-start ((_ (eql codex)) session &optional resume-id)
  "Codex `agent-dash-backend-start' for SESSION and RESUME-ID."
  (let ((live (and resume-id (agent-dash-holder-find 'codex resume-id))))
    (if live
        (agent-dash-holder-attach session live #'agent-dash-codex--record t)
      (let ((dir (agent-dash-holder-dir 'codex (agent-dash-uuid))))
        (agent-dash-holder-start dir (agent-dash-session-root session)
                                 (agent-dash-codex--command))
        (agent-dash-holder-attach session dir #'agent-dash-codex--record t)
        (agent-dash-holder-request session "initialize" agent-dash-codex--client)
        (agent-dash-holder-notify session "initialized" nil)
        (if resume-id
            (agent-dash-holder-request session "thread/resume" (list :threadId resume-id))
          (agent-dash-holder-request session "thread/start"
                                     (list :cwd (agent-dash-codex--host-root
                                                 (agent-dash-session-root session)))))))))

(defun agent-dash-codex--report (session &optional images queue-id)
  "Return a callback for SESSION, recovering IMAGES or settling QUEUE-ID."
  (let ((token (agent-dash-data session :image-draft-token)))
    (lambda (_result error)
      (agent-dash-delivery-result session queue-id (not error))
      (when error
        (if (and images (not queue-id)) (agent-dash-image-send-failed session token error)
          (agent-dash-emit session (list :type 'notice :level 'error :text error)))))))

(cl-defmethod agent-dash-backend-send ((_ (eql codex)) session text images mode)
  "Codex `agent-dash-backend-send' for SESSION, TEXT, IMAGES and MODE."
  (let ((sid (or (agent-dash-data session :sid) (user-error "Codex has no thread yet")))
        (report (agent-dash-codex--report session images (agent-dash-data session :queue-sending)))
        (input (vconcat (unless (string-empty-p text) (list (list :type "text" :text text)))
                        (mapcar (lambda (image) (list :type "image"
                                                      :url (agent-dash-image-data-url image)))
                                images))))
    (if (eq mode 'steer)
        (agent-dash-holder-request session "turn/steer"
                                   (list :threadId sid :input input
                                         :expectedTurnId (agent-dash-data session :turn))
                                   report)
      (agent-dash-holder-request session "turn/start"
                                 (append (list :threadId sid :input input)
                                         (when-let* ((model (agent-dash-data session :model)))
                                           (list :model model)))
                                 report))))

(cl-defmethod agent-dash-backend-cancel ((_ (eql codex)) session)
  "Codex `agent-dash-backend-cancel' for SESSION."
  (agent-dash-holder-request session "turn/interrupt"
                             (list :threadId (agent-dash-data session :sid)
                                   :turnId (agent-dash-data session :turn))
                             (agent-dash-codex--report session)))

(cl-defmethod agent-dash-backend-quit ((_ (eql codex)) session)
  "Codex `agent-dash-backend-quit' for SESSION."
  (agent-dash-holder-stop session))

(cl-defmethod agent-dash-backend-detach ((_ (eql codex)) session)
  "Codex `agent-dash-backend-detach' for SESSION."
  (agent-dash-holder-detach session))

(cl-defmethod agent-dash-backend-respond ((_ (eql codex)) session request answer)
  "Codex `agent-dash-backend-respond' for SESSION, REQUEST and ANSWER."
  (let ((id (plist-get request :id)))
    (agent-dash-holder-reply
     session id
     (if (eq (plist-get request :kind) 'permission)
         (list :decision (if (eq answer 'allow) "accept" "decline"))
       (let ((answers (make-hash-table :test #'equal)))
         (cl-loop for q in (cdr (assoc id (agent-dash-data session :questions)))
                  for a in (unless (eq answer :cancelled) answer)
                  do (puthash (agent-dash-jget q "id")
                              (list :answers (vconcat (if (listp a) a (list a))))
                              answers))
         (list :answers answers))))))

(cl-defmethod agent-dash-backend-models ((_ (eql codex)) _session)
  "Codex `agent-dash-backend-models'."
  (mapcar (lambda (m) (agent-dash-jget m "id"))
          (agent-dash-jget (agent-dash-holder-oneshot
                            (agent-dash-codex--command)
                            `(("initialize" . ,agent-dash-codex--client) ("model/list")))
                           "data")))

(cl-defmethod agent-dash-backend-set-model ((_ (eql codex)) session model)
  "Codex `agent-dash-backend-set-model' for SESSION and MODEL: used from the next turn."
  (agent-dash-set-data session :model model)
  (agent-dash-emit session (list :type 'meta :model model)))

(defconst agent-dash-codex--injected
  "\\`\\(?:<environment_context>\\|<user_instructions>\\|# AGENTS\\.md\\)"
  "Start of context Codex injects as a user message.")

(defun agent-dash-codex--host-root (root)
  "Return local ROOT in the active Codex App Server's path syntax."
  (let ((path (directory-file-name root)))
    (if (agent-dash-codex--windows-command)
        (or (agent-dash-wslpath "-w" path)
            (user-error "Cannot map %s to a Windows Codex path" path))
      path)))

(defun agent-dash-codex--rollout-file (file)
  "Resolve FILE locally, using its compressed sibling if needed."
  (setq file (agent-dash-wsl-local-path file))
  (if (and (stringp file) (not (file-readable-p file))
           (file-readable-p (concat file ".zst")))
      (concat file ".zst")
    file))

(defun agent-dash-codex--saved-text (payload &optional type)
  "Extract text blocks from saved PAYLOAD, optionally restricted to TYPE."
  (let ((content (agent-dash-jget payload "content")))
    (if (listp content)
        (mapconcat (lambda (block)
                     (let ((text (agent-dash-jget block "text")))
                       (if (and (stringp text)
                                (or (not type) (equal (agent-dash-jget block "type") type)))
                           text "")))
                   content "")
      "")))

(defun agent-dash-codex--saved-user-text (payload &optional type)
  "Return user text of TYPE in PAYLOAD after filtering injected context."
  (let ((text (string-trim (agent-dash-codex--saved-text payload type))))
    (unless (or (string-empty-p text) (string-match-p agent-dash-codex--injected text))
      text)))

(defun agent-dash-codex--prompt-record (line)
  "Return (TEXT . TIMESTAMP) if LINE is a real Codex user message."
  (when (string-match-p "\"role\"[ \t]*:[ \t]*\"user\"" line)
    (when-let* ((record (ignore-errors (agent-dash-json-read line)))
                (payload (agent-dash-jget record "payload"))
                ((equal (agent-dash-jget payload "role") "user"))
                (text (agent-dash-codex--saved-user-text payload)))
      (cons text (agent-dash-jget record "timestamp")))))

(defun agent-dash-codex--insert-compressed (file)
  "Insert compressed rollout FILE into the current buffer if zstd is available."
  (if-let* ((zstd (executable-find "zstd")))
      (progn
        (unless (eq 0 (call-process zstd nil t nil "-dc" "--" file))
          (error "Cannot decompress Codex rollout %s" file))
        t)
    (push "Codex: zstd is needed to read compressed rollouts" agent-dash-history-warnings)
    nil))

(defun agent-dash-codex--bootstrap-record (line)
  "Classify LINE as session metadata or another known setup record."
  (when-let* ((record (ignore-errors (agent-dash-json-read line)))
              (payload (agent-dash-jget record "payload")))
    (pcase (agent-dash-jget record "type")
      ("session_meta" 'metadata)
      ("event_msg"
       (when (equal (agent-dash-jget payload "type") "thread_settings_applied") 'setup))
      ("response_item"
       (let* ((content (agent-dash-jget payload "content"))
              (block (car-safe content))
              (text (agent-dash-jget block "text")))
         (when (and (equal (agent-dash-jget payload "type") "message")
                    (equal (agent-dash-jget payload "role") "user")
                    (null (cdr-safe content))
                    (equal (agent-dash-jget block "type") "input_text")
                    (stringp text)
                    (string-match-p agent-dash-codex--injected (string-trim text)))
           'setup))))))

(defun agent-dash-codex--rollout-info (file)
  "Return FILE's last prompt and whether its complete rollout contains only setup."
  (setq file (agent-dash-codex--rollout-file file))
  (when (and (stringp file) (file-readable-p file))
    (let ((setup-only t) metadata complete last)
      (cl-labels ((scan (line)
                    (or (agent-dash-codex--prompt-record line)
                        (progn
                          (when setup-only
                            (pcase (agent-dash-codex--bootstrap-record line)
                              ('metadata (setq metadata t))
                              ('setup nil)
                              (_ (setq setup-only nil))))
                          nil))))
        (if (string-suffix-p ".zst" file)
            (with-temp-buffer
              (when (agent-dash-codex--insert-compressed file)
                (goto-char (point-max))
                (setq complete (bolp))
                (unless complete (beginning-of-line))
                (while (and (not last) (> (point) (point-min)))
                  (forward-line -1)
                  (setq last (scan (buffer-substring-no-properties (point) (line-end-position)))))))
          (let ((size (file-attribute-size (file-attributes file))))
            (setq last (agent-dash-file-find-last file #'scan))
            (when (and (not last) setup-only metadata (> size 0))
              (with-temp-buffer
                (insert-file-contents-literally file nil (1- size) size)
                (setq complete (and (equal (buffer-string) "\n")
                                    (= (file-attribute-size (file-attributes file)) size))))))))
      (list :last last :empty (and (not last) complete setup-only metadata)))))

(defun agent-dash-codex--last-prompt (file)
  "Return (TEXT . TIMESTAMP) of the latest user prompt in rollout FILE, or nil."
  (plist-get (agent-dash-codex--rollout-info file) :last))

(defun agent-dash-codex--index ()
  "Return the latest versioned native state index, or nil."
  (let ((base (expand-file-name agent-dash-codex-directory)))
    (when (file-directory-p base)
      (car (sort (directory-files base t "\\`state_[0-9]+\\.sqlite\\'")
                 (lambda (a b)
                   (> (string-to-number (substring (file-name-base a) 6))
                      (string-to-number (substring (file-name-base b) 6)))))))))

(defun agent-dash-codex--indexed-sessions (file root)
  "Read every native Codex session from FILE, optionally scoped to ROOT."
  (mapcar
   (lambda (thread)
     (let* ((path (agent-dash-codex--rollout-file
                   (agent-dash-jget thread "rollout_path")))
            (history (agent-dash-codex--rollout-info path))
            (last (plist-get history :last))
            (first (agent-dash-jget thread "first_user_message"))
            (time (agent-dash-iso-seconds (cdr last)))
            (source (or (agent-dash-jget thread "source") ""))
            (case-fold-search t))
       (list :id (agent-dash-jget thread "id") :root (agent-dash-jget thread "cwd")
             :file path :title (agent-dash-jget thread "title")
             :first first :last (car last)
             :empty (and (plist-get history :empty) (string-blank-p (or first "")))
             :time (or time (agent-dash-jget thread "updated_at") 0) :exact (and time t)
             :archived (equal (agent-dash-jget thread "archived") 1)
             :subagent (and (stringp source) (string-match-p "subagent" source))
             :metadata-only (not (and path (file-readable-p path)))
             :running (and (agent-dash-holder-find 'codex (agent-dash-jget thread "id")) t))))
   (agent-dash-sqlite-rows
    file (concat "SELECT * FROM threads"
                 (when root (concat " WHERE cwd=" (agent-dash-sqlite-quote
                                                   (directory-file-name
                                                    (expand-file-name root)))))))))

(defun agent-dash-codex--listed-threads (root)
  "List all source kinds and archived states, following every page for ROOT."
  (let ((windows (agent-dash-codex--windows-command))
        (want (and root (directory-file-name (expand-file-name root))))
        threads)
    (dolist (archived '(:false t))
      (let (cursor seen done)
        (while (not done)
          (let* ((params (append
                          (list :limit 100 :modelProviders [] :useStateDbOnly t
                                :sourceKinds ["cli" "vscode" "exec" "appServer" "subAgent"
                                              "subAgentReview" "subAgentCompact"
                                              "subAgentThreadSpawn" "subAgentOther" "unknown"]
                                :archived archived)
                          (when (and want (not windows)) (list :cwd want))
                          (when cursor (list :cursor cursor))))
                 (reply (agent-dash-holder-oneshot
                         (agent-dash-codex--command)
                         `(("initialize" . ,agent-dash-codex--client) ("thread/list" . ,params)))))
            (dolist (thread (agent-dash-jget reply "data"))
              (puthash "archived" (eq archived t) thread))
            (setq threads (append threads (agent-dash-jget reply "data"))
                  cursor (agent-dash-jget reply "nextCursor")
                  done (not cursor))
            (when (member cursor seen) (error "Codex repeated a history page cursor"))
            (when cursor (push cursor seen))))))
    (if (and want windows)
        (seq-filter (lambda (thread)
                      (let ((cwd (agent-dash-wsl-local-path (agent-dash-jget thread "cwd"))))
                        (and cwd (or (equal (directory-file-name cwd) want)
                                     (file-equal-p cwd want)))))
                    threads)
      threads)))

(cl-defmethod agent-dash-backend-sessions ((_ (eql codex)) root)
  "Codex `agent-dash-backend-sessions' for ROOT."
  (if-let* ((index (unless (agent-dash-codex--windows-command) (agent-dash-codex--index))))
      (agent-dash-codex--indexed-sessions index root)
    (mapcar (lambda (thread)
              (let* ((id (agent-dash-jget thread "id"))
                     (file (agent-dash-codex--rollout-file
                            (agent-dash-jget thread "path")))
                     (history (agent-dash-codex--rollout-info file))
                     (last (plist-get history :last))
                     (first (agent-dash-jget thread "preview"))
                     (time (agent-dash-iso-seconds (cdr last)))
                     (case-fold-search t))
                (list :id id :root (agent-dash-wsl-local-path (agent-dash-jget thread "cwd"))
                      :file file
                      :archived (agent-dash-jget thread "archived")
                      :subagent (and (string-match-p
                                      "subagent" (format "%s" (agent-dash-jget thread "source"))) t)
                      :first first
                      :empty (and (plist-get history :empty) (string-blank-p (or first "")))
                      :title (agent-dash-jget thread "name")
                      :last (car last)
                      :time (or time (agent-dash-jget thread "updatedAt")) :exact (and time t)
                      :running (and (agent-dash-holder-find 'codex id) t))))
            (agent-dash-codex--listed-threads root))))

(defun agent-dash-codex--dialogue-file (id thread)
  "Find the saved rollout for ID using native THREAD metadata or the index."
  (let ((file (agent-dash-codex--rollout-file (agent-dash-jget thread "path"))))
    (if (and file (file-readable-p file)) file
      (when-let* ((index (unless (agent-dash-codex--windows-command) (agent-dash-codex--index))))
        (agent-dash-codex--rollout-file
         (agent-dash-jget (car (agent-dash-sqlite-rows
                                index (concat "SELECT rollout_path FROM threads WHERE id="
                                              (agent-dash-sqlite-quote id))))
                          "rollout_path"))))))

(defun agent-dash-codex--rollout-dialogue (file id)
  "Recover plain dialogue for ID from a complete, uncompacted rollout FILE."
  (when (and file (file-readable-p file))
    (with-temp-buffer
      (when (if (string-suffix-p ".zst" file)
                (agent-dash-codex--insert-compressed file)
              (insert-file-contents file))
        (goto-char (point-min))
        (let (dialogue metadata user-message unsafe)
          (while (and (not unsafe) (not (eobp)))
            (let* ((start (point))
                   (record (when (search-forward "\n" nil t)
                             (ignore-errors (agent-dash-json-read
                                             (buffer-substring-no-properties start (1- (point)))))))
                   (type (agent-dash-jget record "type"))
                   (payload (agent-dash-jget record "payload"))
                   (kind (agent-dash-jget payload "type")))
              (cond
               ((equal type "session_meta")
                (setq metadata (equal (agent-dash-jget payload "id") id)
                      unsafe (not metadata)))
               ;; An append-only read would include superseded or removed messages.
               ((or (not record) (equal type "compacted")
                    (and (equal type "response_item") (equal kind "compaction"))
                    (and (equal type "event_msg")
                         (member kind '("thread_rolled_back" "context_compacted"))))
                (setq unsafe t))
               ((and (equal type "response_item") (equal kind "message"))
                (pcase (agent-dash-jget payload "role")
                  ("user"
                   (when-let* ((text (agent-dash-codex--saved-user-text payload "input_text")))
                     (setq user-message t)
                     (push (cons 'user text) dialogue)))
                  ("assistant"
                   (let ((text (agent-dash-codex--saved-text payload "output_text")))
                     (unless (string-blank-p text)
                       (push (cons 'assistant text) dialogue)))))))))
          (when (and metadata user-message (not unsafe)) (nreverse dialogue)))))))

(defun agent-dash-codex--dialogue (id &optional session)
  "Read ID's dialogue, populating SESSION with images when supplied."
  (let* ((agent-dash-replaying t)
         (command (agent-dash-codex--command))
         read-error
         (thread (condition-case err
                     (agent-dash-jget (agent-dash-holder-oneshot
                                       command `(("initialize" . ,agent-dash-codex--client)
                                                 ("thread/read" . (:threadId ,id :includeTurns t))))
                                      "thread")
                   (error
                    ;; Old app-servers reject thread/read with this protocol error.
                    (if (and (not session)
                             (equal (cdr err) (list (format "%s: Invalid request" (car command)))))
                        (progn (setq read-error err) nil)
                      (signal (car err) (cdr err))))))
         turns)
    (dolist (turn (agent-dash-jget thread "turns"))
      (dolist (item (agent-dash-jget turn "items"))
        (let ((type (agent-dash-jget item "type")))
          (if session
              (when (member type '("userMessage" "agentMessage" "imageGeneration"))
                (agent-dash-codex--item session item))
            (pcase type
              ("userMessage" (push (cons 'user (agent-dash-codex--input-text
                                                (agent-dash-jget item "content"))) turns))
              ("agentMessage" (push (cons 'assistant (agent-dash-jget item "text")) turns)))))))
    (if session session
      (or (nreverse turns)
          ;; Older rollouts can contain response messages absent from thread/read.
          (cond
           (read-error
            (or (ignore-errors
                  (agent-dash-codex--rollout-dialogue (agent-dash-codex--dialogue-file id nil) id))
                (signal (car read-error) (cdr read-error))))
           ((equal (agent-dash-jget thread "id") id)
            (agent-dash-codex--rollout-dialogue
             (agent-dash-codex--dialogue-file id thread) id)))))))

(cl-defmethod agent-dash-backend-transcript ((_ (eql codex)) id)
  "Read dialogue text for saved session ID."
  (agent-dash-codex--dialogue id))

(cl-defmethod agent-dash-backend-history-items ((_ (eql codex)) row)
  "Read saved dialogue and images for ROW."
  (let ((root (or (plist-get row :root) default-directory)))
    (agent-dash-codex--dialogue (plist-get row :id) (agent-dash-session-create 'codex root))))

(provide 'agent-dash-codex)
;;; agent-dash-codex.el ends here
