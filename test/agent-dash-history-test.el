;;; agent-dash-history-test.el --- Native history discovery -*- lexical-binding: t; -*-

;;; Commentary:
;; Temporary fixtures and stubbed protocols only.  Never read real histories.

;;; Code:
(require 'ert)
(require 'agent-dash)
(require 'agent-dash-fake)

(defun agent-dash-history-test--pi-file (base path id root &optional parent-session)
  "Write a minimal session ID under BASE/PATH with metadata ROOT and PARENT-SESSION."
  (let ((file (expand-file-name path base)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (insert (json-serialize (append (list :type "session" :id id :cwd root)
                                      (when parent-session
                                        (list :parentSession parent-session)))) "\n")
      (insert (json-serialize (list :type "message" :id "u" :parentId nil
                                    :timestamp "2026-01-01T00:00:00Z"
                                    :message '(:role "user" :content "prompt"))) "\n"))
    file))

(defun agent-dash-history-test--database (file sql)
  "Create fixture FILE with SQL, independently of the read-only production reader."
  (unless (executable-find "sqlite3") (ert-skip "SQLite3 is not installed"))
  (should (zerop (process-file "sqlite3" nil nil nil file sql))))

(ert-deftest agent-dash-history-test-pi-all-layouts-and-root-metadata ()
  (let* ((base (make-temp-file "dash-history-" t))
         (agent-dash-pi-sessions-directory base)
         (agent-dash-history-warnings nil))
    (unwind-protect
        (progn
          (agent-dash-history-test--pi-file base "flat.jsonl" "flat" "/tmp/project")
          (agent-dash-history-test--pi-file base "--old--/date_legacy.jsonl"
                                            "legacy" "/tmp/project")
          (agent-dash-history-test--pi-file base "--old--/parent/child/run-0/session.jsonl"
                                            "child" "/tmp/other" "parent")
          (with-temp-file (expand-file-name "broken.jsonl" base) (insert "not JSON\n"))
          (with-temp-file (expand-file-name "events.jsonl" base) (insert "{\"type\":\"event\"}\n"))
          (should (= (length (agent-dash-backend-sessions 'pi nil)) 3))
          (should (= (length agent-dash-history-warnings) 1))
          (should (= (length (agent-dash-backend-sessions 'pi "/tmp/project/")) 2))
          (let ((child (car (agent-dash-backend-sessions 'pi "/tmp/other"))))
            (should (equal (plist-get child :id) "child"))
            (should (plist-get child :subagent))
            (should (equal (agent-dash-summary-skip-reason child) "子代理")))
          (dolist (id '("flat" "legacy" "child"))
            (should (agent-dash-pi--file id))
            (should (equal (agent-dash-backend-transcript 'pi id) '((user . "prompt")))))
          ;; A malformed complete user record cannot discard the valid session.
          (write-region "{\"message\":{\"role\":\"user\"}\n" nil
                        (expand-file-name "flat.jsonl" base) t 'silent)
          (should (= (length (agent-dash-backend-sessions 'pi nil)) 3)))
      (delete-directory base t))))

(ert-deftest agent-dash-history-test-pi-ignores-verysync-archives ()
  (let* ((base (make-temp-file "dash-history-" t))
         (agent-dash-pi-sessions-directory base))
    (unwind-protect
        (let ((active (agent-dash-history-test--pi-file base "date_shared.jsonl"
                                                        "shared" "/tmp/project")))
          (agent-dash-history-test--pi-file base ".verysync/Archive/date_shared.jsonl"
                                            "shared" "/tmp/project")
          (agent-dash-history-test--pi-file base "project/.verysync/Archive/old.jsonl"
                                            "archive-only" "/tmp/project")
          (should (equal (mapcar (lambda (row) (plist-get row :file))
                                 (agent-dash-backend-sessions 'pi nil))
                         (list active)))
          (should (equal (agent-dash-pi--file "shared") active))
          (should-not (agent-dash-pi--file "archive-only")))
      (delete-directory base t))))

(ert-deftest agent-dash-history-test-find-first-stops-at-first-window ()
  "Do not read a large tool-heavy session in full when its first prompt is early."
  (let ((file (make-temp-file "dash-first-window-"))
        (reader (symbol-function 'agent-dash-file-lines))
        limits)
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "header\nfirst\n" (make-string (* 3 1024 1024) ?x) "\nlast\n"))
          (cl-letf (((symbol-function 'agent-dash-file-lines)
                     (lambda (path &optional limit)
                       (push limit limits)
                       (funcall reader path limit))))
            (should (equal (agent-dash-file-find-first
                            file (lambda (line) (and (equal line "first") line)))
                           "first")))
          (should (equal limits (list (* 256 1024)))))
      (delete-file file))))

(ert-deftest agent-dash-history-test-find-first-ignores-unfinished-records ()
  "An empty file or unfinished final record has no complete match."
  (let ((file (make-temp-file "dash-first-incomplete-")))
    (unwind-protect
        (progn
          (should-not (agent-dash-file-find-first file #'identity))
          (with-temp-file file (insert "header\npartial"))
          (should-not (agent-dash-file-find-first
                       file (lambda (line) (and (equal line "partial") line))))
          (should (equal (agent-dash-file-find-first file #'identity) "header")))
      (delete-file file))))

(ert-deftest agent-dash-history-test-first-prompts-beyond-initial-window ()
  "Large setup records and large user messages must not hide the first prompt."
  (dolist (backend '(pi claude))
    (dolist (large '(setup prompt))
      (let ((file (make-temp-file "dash-first-prompt-" nil ".jsonl"))
            (first (concat "首条用户消息"
                           (when (eq large 'prompt) (make-string (* 300 1024) ?x))))
            (last "第二条用户消息")
            (agent-dash-summary--cache (make-hash-table :test #'equal))
            (agent-dash-summary--loaded t))
        (unwind-protect
            (progn
              (with-temp-file file
                (when (eq backend 'pi)
                  (insert "{\"type\":\"session\",\"id\":\"first-prompt-test\",\"cwd\":\"/tmp/project\"}\n"))
                (when (eq large 'setup)
                  (insert (json-encode
                           (list :type "message" :message
                                 (list :role "system" :content (make-string (* 800 1024) ?x))))
                          "\n"))
                (dolist (text (list first last))
                  (insert (json-encode
                           (list :type (if (eq backend 'pi) "message" "user")
                                 :cwd "/tmp/project" :timestamp "2026-01-01T00:00:00Z"
                                 :message (list :role "user" :content text)))
                          "\n")))
              (let ((row (funcall (if (eq backend 'pi) #'agent-dash-pi--session-info
                                    #'agent-dash-claude--session-info)
                                  file)))
                (should (equal (plist-get row :first) first))
                (should (equal (plist-get row :last) last))
                (should-not (plist-get row :empty))
                (should (equal (agent-dash-hub--summary-text row) first))))
          (delete-file file))))))

(ert-deftest agent-dash-history-test-codex-last-prompt-compressed-and-plain ()
  (unless (executable-find "zstd") (ert-skip "zstd is not installed"))
  (let* ((base (make-temp-file "dash-rollout-" t))
         (file (expand-file-name "rollout.jsonl" base))
         (compressed (concat file ".zst"))
         (expected '("latest 用户消息" . "2026-01-02T00:00:00Z")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"timestamp\":\"2026-01-01T00:00:00Z\",\"payload\":{\"role\":\"user\",\"content\":[{\"text\":\"first\"}]}}\n")
            (insert "{\"timestamp\":\"2026-01-02T00:00:00Z\",\"payload\":{\"role\": \"user\",\"content\":[{\"text\":\"latest 用户消息\"}]}}\n")
            (insert "{\"payload\":{\"role\":\"user\",\"content\":[{\"text\":\"<environment_context>injected\"}]}}\n")
            (insert "{\"payload\":{\"role\":\"assistant\",\"content\":[{\"text\":\"answer\"}]}}\n"))
          (should (equal (agent-dash-codex--last-prompt file) expected))
          (should (eq 0 (call-process "zstd" nil nil nil "-q" file "-o" compressed)))
          ;; Prefer the original when both exist; resolve stale index paths otherwise.
          (should (equal (agent-dash-codex--rollout-file file) file))
          (delete-file file)
          (should (equal (agent-dash-codex--rollout-file file) compressed))
          (should (equal (agent-dash-codex--last-prompt file) expected))
          (should (equal (agent-dash-codex--last-prompt compressed) expected))
          (cl-letf (((symbol-function 'executable-find) (lambda (_) nil)))
            (let (agent-dash-history-warnings)
              (should-not (agent-dash-codex--last-prompt file))
              (should agent-dash-history-warnings)))
          (should-not (agent-dash-codex--last-prompt nil))
          (should-not (agent-dash-codex--last-prompt (concat base "/missing"))))
      (delete-directory base t))))

(ert-deftest agent-dash-history-test-sqlite-readonly-and-quoting ()
  (let ((file (make-temp-file "dash-history-" nil ".sqlite")))
    (unwind-protect
        (progn
          (agent-dash-history-test--database
           file "CREATE TABLE items(id TEXT); INSERT INTO items VALUES('a''b');")
          (let ((before (with-temp-buffer (insert-file-contents-literally file)
                                          (secure-hash 'sha256 (current-buffer)))))
            (should (= (length (agent-dash-sqlite-rows
                                file (concat "SELECT * FROM items WHERE id="
                                             (agent-dash-sqlite-quote "a'b")))) 1))
            (should-error (agent-dash-sqlite-rows file "DELETE FROM items"))
            (should (equal before (with-temp-buffer
                                    (insert-file-contents-literally file)
                                    (secure-hash 'sha256 (current-buffer)))))))
      (delete-file file))))

(ert-deftest agent-dash-history-test-sqlite-wal-without-sidecars ()
  "Read a closed WAL database even when the system CLI cannot create sidecars."
  (unless (executable-find "python3") (ert-skip "Python3 is not installed"))
  (let* ((base (make-temp-file "dash-wal-readonly-" t))
         (file (expand-file-name "history.sqlite" base)))
    (unwind-protect
        (progn
          (should (zerop
                   (process-file
                    "python3" nil nil nil "-I" "-c"
                    (concat "import sqlite3,sys; db=sqlite3.connect(sys.argv[1]); "
                            "db.executescript(sys.argv[2]); db.close()")
                    file "PRAGMA journal_mode=WAL; CREATE TABLE items(id INTEGER, title TEXT);
INSERT INTO items VALUES(1, '用户会话');")))
          (should-not (file-exists-p (concat file "-wal")))
          (should-not (file-exists-p (concat file "-shm")))
          (let* ((before (with-temp-buffer (insert-file-contents-literally file)
                                           (secure-hash 'sha256 (current-buffer))))
                 (row (car (agent-dash-sqlite-rows file "SELECT * FROM items"))))
            (should (= (agent-dash-jget row "id") 1))
            (should (equal (agent-dash-jget row "title") "用户会话"))
            (should-error (agent-dash-sqlite-rows file "DELETE FROM items"))
            (should (equal before (with-temp-buffer (insert-file-contents-literally file)
                                                    (secure-hash 'sha256 (current-buffer)))))))
      (delete-directory base t))))

(ert-deftest agent-dash-history-test-sqlite-fallback-keeps-active-wal-and-readonly ()
  "The compatibility reader sees committed WAL frames and refuses writes."
  (unless (and (executable-find "python3")
               (fboundp 'sqlite-available-p) (sqlite-available-p))
    (ert-skip "Python3 and native SQLite are needed for this fixture"))
  (let* ((base (make-temp-file "dash-wal-live-" t))
         (file (expand-file-name "history.sqlite" base))
         (sqlite (executable-find "sqlite3"))
         (original (symbol-function 'process-file))
         writer)
    (unwind-protect
        (progn
          (agent-dash-history-test--database
           file "PRAGMA journal_mode=WAL; CREATE TABLE items(id INTEGER);
INSERT INTO items VALUES(1); PRAGMA wal_checkpoint(TRUNCATE);")
          (setq writer (sqlite-open file nil))
          (sqlite-execute writer "PRAGMA wal_autocheckpoint=0")
          (sqlite-execute writer "INSERT INTO items VALUES(2)")
          (let* ((wal (concat file "-wal"))
                 (before (mapcar (lambda (path)
                                   (with-temp-buffer (insert-file-contents-literally path)
                                                     (secure-hash 'sha256 (current-buffer))))
                                 (list file wal)))
                 (system-type 'darwin)
                 (python-calls 0))
            ;; Force the failing CLI path, including on non-Apple test hosts.
            (cl-letf (((symbol-function 'process-file)
                       (lambda (program &rest args)
                         (if (equal program sqlite)
                             (progn
                               (with-temp-file (cadr (nth 1 args))
                                 (insert "unable to open database file (14)"))
                               1)
                           (cl-incf python-calls)
                           (apply original program args)))))
              (should (equal (mapcar (lambda (row) (agent-dash-jget row "id"))
                                     (agent-dash-sqlite-rows file "SELECT * FROM items ORDER BY id"))
                             '(1 2)))
              (let ((failure (should-error (agent-dash-sqlite-rows file "DELETE FROM items"))))
                (should (string-match-p "python3 exit 1" (error-message-string failure)))
                (should (string-match-p "readonly database" (error-message-string failure))))
              (should (= python-calls 2)))
            (should (equal before
                           (mapcar (lambda (path)
                                     (with-temp-buffer (insert-file-contents-literally path)
                                                       (secure-hash 'sha256 (current-buffer))))
                                   (list file wal))))))
      (when writer (sqlite-close writer))
      (delete-directory base t))))

(ert-deftest agent-dash-history-test-sqlite-errors-include-original-reason ()
  "A failed query must report SQLite's reason, not just the database path."
  (let ((file (make-temp-file "dash-sqlite-error-" nil ".sqlite")))
    (unwind-protect
        (progn
          (agent-dash-history-test--database file "CREATE TABLE present(id TEXT);")
          (let ((failure (should-error (agent-dash-sqlite-rows file "SELECT * FROM missing"))))
            (should (string-match-p "Cannot read history index" (error-message-string failure)))
            (should (string-match-p "no such table: missing" (error-message-string failure)))))
      (delete-file file))))

(ert-deftest agent-dash-history-test-sqlite-uses-emacs-without-cli ()
  (unless (and (sqlite-available-p) (= (cdr (func-arity #'sqlite-open)) 3))
    (ert-skip "This fixture needs Emacs with read-only SQLite"))
  (let ((file (make-temp-file "dash-sqlite-native-")))
    (unwind-protect
        (progn
          (agent-dash-history-test--database
           file "CREATE TABLE items(id); INSERT INTO items VALUES(1);")
          (cl-letf (((symbol-function 'executable-find) #'ignore))
            (should (= (agent-dash-jget (car (agent-dash-sqlite-rows file "SELECT * FROM items"))
                                        "id") 1))
            (ignore-errors (agent-dash-sqlite-rows file "DELETE FROM items"))
            (should (= (length (agent-dash-sqlite-rows file "SELECT * FROM items")) 1))
            (should-error (agent-dash-sqlite-rows file "SELECT * FROM missing"))))
      (delete-file file))))

(ert-deftest agent-dash-history-test-codex-wsl-reads-native-windows-threads ()
  (cl-letf (((symbol-function 'agent-dash-codex--windows-command) (lambda () '("windows")))
            ((symbol-function 'agent-dash-codex--index)
             (lambda () (ert-fail "Windows history must use App Server")))
            ((symbol-function 'agent-dash-wslpath)
             (lambda (flag path)
               (should (equal flag "-u"))
               (should (equal path "D:\\repo"))
               "/mnt/d/repo"))
            ((symbol-function 'agent-dash-holder-oneshot)
             (lambda (command requests &rest _)
               (should (equal command '("windows")))
               (pcase (car (cadr requests))
                 ("thread/read" (agent-dash-json-read
                                 (concat "{\"thread\":{\"id\":\"one\",\"turns\":[{\"items\":["
                                         "{\"type\":\"agentMessage\",\"text\":\"reply\"}]}]}}")))
                 ("thread/list"
                  (unless (eq (plist-get (cdadr requests) :archived) t)
                    (agent-dash-json-read
                     (concat "{\"data\":[{\"id\":\"one\",\"cwd\":\"\\\\\\\\?\\\\D:\\\\repo\","
                             "\"preview\":\"prompt\",\"updatedAt\":42}]}"))))))))
    (let ((row (car (agent-dash-backend-sessions 'codex "/mnt/d/repo"))))
      (should (equal (plist-get row :root) "/mnt/d/repo"))
      (should (equal (agent-dash-backend-transcript 'codex "one") '((assistant . "reply")))))))

(ert-deftest agent-dash-history-test-codex-native-index-includes-metadata-only ()
  (let* ((base (make-temp-file "dash-codex-" t))
         (agent-dash-codex-directory base)
         (new (expand-file-name "state_12.sqlite" base)))
    (unwind-protect
        (progn
          (agent-dash-history-test--database (expand-file-name "state_2.sqlite" base)
                                             "CREATE TABLE irrelevant(id TEXT);")
          (agent-dash-history-test--database
           new (concat "CREATE TABLE threads(id TEXT,cwd TEXT,title TEXT,"
                       "first_user_message TEXT,updated_at INTEGER,archived INTEGER,source TEXT,"
                       "rollout_path TEXT);"
                       "INSERT INTO threads VALUES('old','/tmp/project','title','real prompt',"
                       "1,1,'subAgent','/missing/rollout.jsonl');"))
          (cl-letf (((symbol-function 'agent-dash-holder-oneshot)
                     (lambda (&rest _) (ert-fail "Native index should not start Codex"))))
            (should (equal (agent-dash-codex--index) new))
            (let ((row (car (agent-dash-backend-sessions 'codex nil))))
              (should (equal (plist-get row :first) "real prompt"))
              (should (plist-get row :archived))
              (should (plist-get row :subagent))
              (should (plist-get row :metadata-only)))
            (should (= (length (agent-dash-backend-sessions 'codex "/tmp/project/")) 1))
            (should-not (agent-dash-backend-sessions 'codex "/tmp/x' OR 1=1 --"))))
      (delete-directory base t))))

(ert-deftest agent-dash-history-test-codex-protocol-pagination-and-archives ()
  (let (requests)
    (cl-letf (((symbol-function 'agent-dash-codex--command) (lambda () '("unused")))
              ((symbol-function 'agent-dash-holder-oneshot)
               (lambda (_command calls &rest _)
                 (let ((params (cdr (assoc "thread/list" calls))))
                   (push params requests)
                   (agent-dash-json-read
                    (cond ((eq (plist-get params :archived) t)
                           "{\"data\":[{\"id\":\"archived\"}]}")
                          ((plist-get params :cursor) "{\"data\":[{\"id\":\"second\"}]}")
                          (t "{\"data\":[{\"id\":\"first\"}],\"nextCursor\":\"next\"}")))))))
      (let ((rows (agent-dash-codex--listed-threads nil)))
        (should (= (length rows) 3))
        (should-not (agent-dash-jget (car rows) "archived"))
        (should (agent-dash-jget (car (last rows)) "archived")))
      (should (= (length requests) 3))
      (dolist (params requests)
        (should (member "subAgent" (append (plist-get params :sourceKinds) nil)))
        (should (equal (plist-get params :modelProviders) []))))))

(ert-deftest agent-dash-history-test-hermes-cli-dialogue-and-empty-sessions ()
  (let* ((base (make-temp-file "dash-hermes-" t))
         (agent-dash-hermes-directory base)
         (file (expand-file-name "state.db" base)))
    (unwind-protect
        (progn
          (agent-dash-history-test--database
           file (concat
                 "CREATE TABLE sessions(id TEXT,cwd TEXT,title TEXT,source TEXT,"
                 "model_config TEXT,started_at REAL,archived INTEGER);"
                 "CREATE TABLE messages(session_id TEXT,role TEXT,content TEXT,timestamp REAL,"
                 "active INTEGER,compacted INTEGER,display_kind TEXT,_compressed_summary INTEGER);"
                 "INSERT INTO sessions VALUES('s','/tmp/p','CLI session','cli','{}',1,0);"
                 "INSERT INTO sessions VALUES('empty','/tmp/p',NULL,'subagent','{}',1,1);"
                 "INSERT INTO messages VALUES('s','user','discarded',1,0,0,NULL,0);"
                 "INSERT INTO messages VALUES('s','user','[CONTEXT SUMMARY]: old',2,1,0,NULL,0);"
                 "INSERT INTO messages VALUES('s','user','synthetic summary',2,1,0,NULL,1);"
                 "INSERT INTO messages VALUES('s','user','"
                 "[{\"type\":\"text\",\"text\":\"hello\"}]',"
                 "3,1,0,NULL,0);"
                 "INSERT INTO messages VALUES('s','assistant','reply',4,1,0,'',0);"
                 "INSERT INTO messages VALUES('s','user','last',5,1,0,NULL,0);"))
          (cl-letf (((symbol-function 'agent-dash-holder-oneshot)
                     (lambda (&rest _) (ert-fail "Native history should not start Hermes"))))
            (let* ((rows (agent-dash-backend-sessions 'hermes nil)) (row (car rows)))
              (should (= (length rows) 2))
              (should (equal (plist-get row :first) "hello"))
              (should (equal (plist-get row :last) "last"))
              (should (plist-get (cadr rows) :empty))
              (should (plist-get (cadr rows) :subagent)))
            (should (equal (agent-dash-backend-transcript 'hermes "s")
                           '((user . "hello") (assistant . "reply") (user . "last"))))))
      (delete-directory base t))))

(ert-deftest agent-dash-history-test-agy-uses-replayed-user-prompts ()
  (let ((agent-dash-history-warnings nil) calls)
    (cl-letf (((symbol-function 'agent-dash-agy--sessions)
               (lambda (_root)
                 (list (list :id "valid" :root temporary-file-directory)
                       '(:id "missing" :root nil)
                       '(:id "broken" :root nil)
                       '(:id "empty" :empty t))))
              ((symbol-function 'agent-dash-agy--command) (lambda () '("fake-agy")))
              ((symbol-function 'agent-dash-acp-transcript)
               (lambda (_command id root &optional timeout)
                 (should (equal root temporary-file-directory))
                 (push (list id timeout) calls)
                 (when (equal id "broken") (error "Unavailable"))
                 '((user . "first") (assistant . "reply") (user . " ")
                   (user . "last\nline") (assistant . "latest assistant")))))
      (let ((rows (agent-dash-backend-sessions 'agy nil)))
        (should (equal (mapcar (lambda (row) (plist-get row :last)) rows)
                       '("last\nline" "last\nline" nil nil)))
        (should (equal (plist-get (car rows) :first) "first"))
        (should (equal calls '(("broken" 8) ("missing" 8) ("valid" 8))))
        (should (equal agent-dash-history-warnings '("Antigravity broken: Unavailable"))))
      (setq calls nil)
      (should (equal (car (agent-dash-backend-transcript 'agy "valid")) '(user . "first")))
      (should (equal calls '(("valid" nil)))))))

(ert-deftest agent-dash-history-test-agy-listing-bounds-acp-fallback ()
  (let ((agent-dash-history-warnings nil) (now 0) calls)
    (cl-letf (((symbol-function 'agent-dash-agy--sessions)
               (lambda (_) '((:id "legacy") (:id "unreplayed") (:id "native"))))
              ((symbol-function 'agent-dash-agy--command) (lambda () '("fake-agy")))
              ((symbol-function 'agent-dash-holder-find) #'ignore)
              ((symbol-function 'float-time) (lambda () now))
              ((symbol-function 'agent-dash-agy--native-prompts)
               (lambda (id text-only)
                 (should text-only)
                 (when (equal id "native")
                   (agent-dash-json-read "[{\"text\":\"first\"},{\"text\":\"last\"}]"))))
              ((symbol-function 'agent-dash-acp-transcript)
               (lambda (_command id _root timeout)
                 (push (list id timeout) calls)
                 (setq now 12)
                 '((user . "legacy prompt")))))
      (let ((rows (agent-dash-backend-sessions 'agy nil)))
        (should (equal calls '(("legacy" 8))))
        (should (equal (mapcar (lambda (row) (plist-get row :last)) rows)
                       '("legacy prompt" nil "last")))
        (should (equal (plist-get (car (last rows)) :first) "first"))
        (should (string-prefix-p "Antigravity unreplayed:" (car agent-dash-history-warnings)))))))

(ert-deftest agent-dash-history-test-agy-live-holder-bypasses-acp-load ()
  (let* ((holder (make-temp-file "agent-dash-agy-holder-" t))
         (row (list :id "live" :root temporary-file-directory))
         (live t)
         loads)
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "out.jsonl" holder)
            (insert "{\"type\":\"agent_dash_user\",\"id\":\"u\",\"text\":\"prompt\"}\n"
                    "{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":"
                    "\"agent_message_chunk\",\"content\":{\"text\":\"reply\"}}}}\n"
                    "{\"type\":\"agent_dash_user\",\"text\":\"partial"))
          (cl-letf (((symbol-function 'agent-dash-holder-find)
                     (lambda (backend id) (and live (eq backend 'agy) (equal id "live") holder)))
                    ((symbol-function 'agent-dash-agy--command) (lambda () '("fake-agy")))
                    ((symbol-function 'agent-dash-agy--sessions) (lambda (_) (list row)))
                    ((symbol-function 'agent-dash-agy--native-prompts) #'ignore)
                    ((symbol-function 'agent-dash-acp-load-history)
                     (lambda (_session _command id _cwd) (push (cons 'details id) loads)))
                    ((symbol-function 'agent-dash-acp-transcript)
                     (lambda (_command id _cwd &optional _) (push (cons 'transcript id) loads))))
            (let ((history (agent-dash-backend-history-items 'agy row)))
              (should (equal (mapcar (lambda (item) (plist-get item :text))
                                     (agent-dash-session-items history))
                             '("prompt" "reply"))))
            (should (equal (agent-dash-backend-transcript 'agy "live")
                           '((user . "prompt") (assistant . "reply"))))
            (should (equal (plist-get (car (agent-dash-backend-sessions 'agy nil)) :first)
                           "prompt"))
            (should-not loads)
            (setq live nil)
            (agent-dash-backend-history-items 'agy row)
            (agent-dash-backend-transcript 'agy "live")
            (should (equal loads '((transcript . "live") (details . "live"))))))
      (delete-directory holder t))))

(ert-deftest agent-dash-history-test-dsh-counts-empty-but-does-not-read-it ()
  (let (prompts-read)
    (cl-letf (((symbol-function 'agent-dash-dsh--inventory-modes) (lambda () '(desktop)))
              ((symbol-function 'agent-dash-dsh--call)
               (lambda (_method _params)
                 (agent-dash-json-read
                  (concat "{\"items\":[{\"sessionId\":\"empty\",\"cwd\":\"/tmp/p\",\"blank\":true},"
                          "{\"sessionId\":\"chat\",\"cwd\":\"/tmp/p\",\"blank\":false}]}"))))
              ((symbol-function 'agent-dash-dsh--cached-projections)
               (lambda (id) (push id prompts-read) '(:prompts ("first" "last")))))
      (let* ((rows (agent-dash-backend-sessions 'dsh nil))
             (empty (seq-find (lambda (row) (equal (plist-get row :id) "empty")) rows)))
        (should (= (length rows) 2))
        (should (plist-get empty :empty))
        (should (equal prompts-read '("chat")))))))

(ert-deftest agent-dash-history-test-user-background-covers-message-only ()
  (let* ((session (agent-dash-session-create 'fake temporary-file-directory))
         (text (agent-dash--item-body session '(:type user :text "one\ntwo"))))
    (should (equal text "\nYou: one\ntwo\n"))
    (should-not (get-text-property 0 'face text))
    (should (eq (get-text-property 1 'face text) 'agent-dash-user-face))
    (should-not (text-property-not-all 1 (length text) 'face 'agent-dash-user-face text))))

(ert-deftest agent-dash-history-test-partial-source-keeps-healthy-rows ()
  (let ((agent-dash-hub--sources (make-hash-table))
        (agent-dash-backends '(fake)))
    (cl-letf (((symbol-function 'agent-dash-backend-sessions)
               (lambda (&rest _)
                 (push "bad file" agent-dash-history-warnings)
                 '((:id "healthy" :root "/tmp" :time 1))))
              ((symbol-function 'agent-dash-summary-register) #'ignore)
              ((symbol-function 'agent-dash-history-request) #'agent-dash-fake-history-request))
      (agent-dash-hub--load 'fake)
      (let ((source (gethash 'fake agent-dash-hub--sources)))
        (should (eq (plist-get source :status) 'ok))
        (should (= (length (plist-get source :rows)) 1))
        (should (equal (plist-get source :warnings) '("bad file")))
        (should (string-search "读取警告" (agent-dash-hub--status-line nil)))))))

(ert-deftest agent-dash-history-test-archived-summaries-are-preserved-but-not-scheduled ()
  (cl-letf (((symbol-function 'agent-dash-summary-entry)
             (lambda (_) '(:summary "kept"))))
    (should (equal (agent-dash-summary-skip-reason '(:archived t)) "归档"))
    (should (equal (agent-dash-summary-text '(:archived t)) "kept"))
    (should-not (agent-dash-summary-skip-reason '(:archived nil)))))

(provide 'agent-dash-history-test)
;;; agent-dash-history-test.el ends here
