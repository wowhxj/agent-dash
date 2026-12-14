;;; agent-dash-dsh-reconnect-test.el --- DSH reconnect tests -*- lexical-binding: t; -*-

;;; Commentary:

;; No Host or inference: exercise both disconnected channels with fake sockets.

;;; Code:

(require 'ert)
(require 'agent-dash)
(require 'agent-dash-fake)

(ert-deftest agent-dash-dsh-reconnect-follow-close-and-detach ()
  (let ((session (agent-dash-session-create 'dsh "/tmp"))
        (agent-dash-dsh--session-list nil)
        on-close on-item)
    (agent-dash-set-data session :sid "S")
    (cl-letf (((symbol-function 'agent-dash-dsh--load-default-model) #'ignore)
              ((symbol-function 'agent-dash-dsh--socket)
               (lambda (_open item &optional close)
                 (setq on-close close on-item item) 'socket))
              ((symbol-function 'websocket-openp) #'always)
              ((symbol-function 'websocket-close) (lambda (ws) (funcall on-close ws))))
      (agent-dash-dsh--follow session)
      (agent-dash-emit session '(:type run :state running))
      ;; A delayed close from an obsolete connection must not affect the new one.
      (funcall on-close 'old-socket)
      (should (eq (agent-dash-session-state session) 'running))
      (funcall on-close 'socket)
      (should (eq (agent-dash-session-state session) 'dead))
      (let ((timer (agent-dash-data session :reconnect-timer)))
        (unwind-protect
            (progn
              (should (timerp timer))
              (funcall on-close 'socket)
              (should (eq timer (agent-dash-data session :reconnect-timer)))
              (funcall on-item (agent-dash-json-read
                                (concat "{\"streamId\":\"agent-dash-state\",\"type\":\"item\","
                                        "\"value\":{\"running\":false}}")))
              (should (eq (agent-dash-session-state session) 'idle))
              (funcall on-item (agent-dash-json-read
                                (concat "{\"streamId\":\"agent-dash-state\",\"type\":\"item\","
                                        "\"value\":{\"running\":true}}")))
              (should (eq (agent-dash-session-state session) 'running))
              (agent-dash-backend-detach 'dsh session)
              (should-not (agent-dash-data session :reconnect-timer))
              (should-not (memq timer timer-list))
              (should (agent-dash-data session :detached)))
          (cancel-timer timer))))))

(ert-deftest agent-dash-dsh-auto-prefers-desktop-and-resumes-managed-chat ()
  (agent-dash-test-with-holders
    (let* ((agent-dash-dsh-connection 'auto)
           (agent-dash-dsh-bridge-file (expand-file-name "bridge.json" agent-dash-directory))
           (agent-dash-dsh--host nil)
           (agent-dash-dsh--links nil)
           (agent-dash-dsh--session-list nil)
           (agent-dash-dsh-permission nil)
           (web (agent-dash-session-create 'dsh "/tmp"))
           (desktop (agent-dash-session-create 'dsh "/tmp"))
           prompts)
      (cl-letf (((symbol-function 'agent-dash-dsh--ensure-events) #'ignore)
                ((symbol-function 'agent-dash-dsh--follow) #'ignore)
                ((symbol-function 'agent-dash-dsh--desktop-launch)
                 (lambda (_) (list :launch "http://127.0.0.1:1234/?token=fixture")))
                ((symbol-function 'agent-dash-dsh--managed-launch)
                 (lambda () "http://127.0.0.1:2345/?token=fixture"))
                ((symbol-function 'agent-dash-dsh--retrieve)
                 (lambda (url &optional _method body _cookie)
                   (if (not body)
                       (list 303 (format "Set-Cookie: %s-%s-%s=x;" "dsh" "auth" "fixture") "")
                     (let* ((rpc (agent-dash-json-read body))
                            (method (agent-dash-jget rpc "method"))
                            (managed (string-prefix-p "http://127.0.0.1:2345/" url))
                            (sid (if managed "W" "D")))
                       (when (equal method "session/prompt")
                         (push (cons managed (agent-dash-jget rpc "payload" "args" "request"
                                                              "sessionId")) prompts))
                       (list 200 "" (json-serialize
                                     (list :rpcId (agent-dash-jget rpc "rpcId")
                                           :result (list :ok t :value (list :sessionId sid))))))))))
        (agent-dash-backend-start 'dsh web)
        (should (eq (agent-dash-dsh--resume-mode "W") 'managed))
        ;; Desktop appears before the next Emacs starts.  Discard all connection state.
        (write-region "" nil agent-dash-dsh-bridge-file nil 'silent)
        (setq agent-dash-dsh--links nil agent-dash-dsh--session-list nil)
        (setq web (agent-dash-session-create 'dsh "/tmp"))
        (agent-dash-backend-start 'dsh desktop)
        (agent-dash-backend-start 'dsh web "W")
        (should (eq (agent-dash-dsh--resume-mode "D") 'desktop))
        (agent-dash-backend-send 'dsh desktop "New" nil nil)
        (agent-dash-backend-send 'dsh web "Continue" nil nil)
        (should (equal prompts '((t . "W") (nil . "D"))))
        (let ((agent-dash-dsh--link (agent-dash-data desktop :dsh-link)))
          (agent-dash-dsh--events-item
           (agent-dash-json-read
            "{\"type\":\"item\",\"value\":{\"type\":\"ready\",\"clientId\":\"desktop\"}}")))
        (let ((agent-dash-dsh--link (agent-dash-data web :dsh-link)))
          (agent-dash-dsh--set-event-state '(:socket web :client "managed"))
          (cl-letf (((symbol-function 'agent-dash-dsh--disconnected)
                     (lambda (session) (should (eq session web)))))
            (agent-dash-dsh--events-closed 'web))
          (should-not (agent-dash-dsh--event-state)))
        (let ((agent-dash-dsh--link (agent-dash-data desktop :dsh-link)))
          (should (equal (plist-get (agent-dash-dsh--event-state) :client) "desktop")))))))

(ert-deftest agent-dash-dsh-resume-keeps-host-with-explicit-connection ()
  (agent-dash-test-with-holders
    (let ((agent-dash-dsh-connection 'desktop)
          (agent-dash-dsh--links nil)
          (agent-dash-dsh--session-list nil)
          (session (agent-dash-session-create 'dsh "/tmp")))
      (agent-dash-dsh--remember-chat "W" 'managed)
      (cl-letf (((symbol-function 'agent-dash-dsh--ensure-events) #'ignore)
                ((symbol-function 'agent-dash-dsh--follow) #'ignore))
        (agent-dash-backend-start 'dsh session "W")
        (should (eq (agent-dash-dsh--link-mode (agent-dash-data session :dsh-link))
                    'managed))
        (should (eq (agent-dash-dsh--resume-mode "W") 'managed))
        (agent-dash-backend-detach 'dsh session)
        (should-not (file-exists-p (agent-dash-dsh--chat-marker "W")))
        (should (eq (agent-dash-dsh--resume-mode "W") 'managed))
        (should (eq (agent-dash-dsh--default-mode) 'desktop))))))

(ert-deftest agent-dash-dsh-open-rechecks-writer-before-resuming ()
  (agent-dash-test-with-holders
    (let ((agent-dash-dsh-connection 'auto)
          (agent-dash-dsh--open-mode 'desktop)
          (agent-dash-dsh--links nil)
          (agent-dash-dsh--session-list nil)
          (session (agent-dash-session-create 'dsh "/tmp"))
          (writers (make-hash-table :test #'equal))
          reconnected)
      (cl-letf (((symbol-function 'agent-dash-dsh--inventory-modes)
                 (lambda () '(desktop managed)))
                ((symbol-function 'agent-dash-dsh--writer-snapshot) (lambda (_) writers))
                ((symbol-function 'agent-dash-dsh--ensure-events) #'ignore)
                ((symbol-function 'agent-dash-dsh--follow) #'ignore)
                ((symbol-function 'agent-dash-dsh--reconnect)
                 (lambda (s) (setq reconnected (agent-dash-data s :dsh-link)))))
        (agent-dash-dsh--remember-chat "S" 'desktop)
        (puthash "S" 'managed writers)
        (agent-dash-backend-start 'dsh session "S")
        (should (eq (agent-dash-dsh--resume-mode "S") 'managed))
        (puthash "S" 'desktop writers)
        (agent-dash-emit session '(:type run :state running))
        (agent-dash-dsh--check-chat-host session)
        (should-not reconnected)
        (agent-dash-emit session '(:type run :state idle))
        (agent-dash-dsh--check-chat-host session)
        (should (eq (agent-dash-dsh--link-mode reconnected) 'desktop))
        (should (eq (agent-dash-dsh--resume-mode "S") 'desktop))
        (remhash "S" writers)
        (should-not (agent-dash-dsh--current-writer "S"))
        (setq writers nil)
        (should-not (agent-dash-dsh--current-writer "S"))))))

(ert-deftest agent-dash-dsh-reconnect-retry-is-passive ()
  (let ((session (agent-dash-session-create 'dsh "/tmp"))
        (agent-dash-dsh--host 'old) calls)
    (cl-letf (((symbol-function 'agent-dash-dsh--ensure-events)
               (lambda () (push 'events calls)))
              ((symbol-function 'agent-dash-dsh--follow)
               (lambda (s) (should (eq s session)) (push 'follow calls)))
              ((symbol-function 'agent-dash-dsh--call)
               (lambda (&rest _) (ert-fail "Reconnect must not send an RPC command"))))
      (agent-dash-dsh--reconnect session)
      (should-not agent-dash-dsh--host)
      (should (equal (reverse calls) '(events follow)))
      (agent-dash-set-data session :detached t)
      (agent-dash-dsh--reconnect session)
      (should (= (length calls) 2)))))

(ert-deftest agent-dash-dsh-reconnect-failure-backs-off ()
  (let ((session (agent-dash-session-create 'dsh "/tmp")))
    (cl-letf (((symbol-function 'agent-dash-dsh--ensure-events)
               (lambda () (error "Host offline"))))
      (unwind-protect
          (progn
            (agent-dash-set-data session :reconnect-delay 30)
            (agent-dash-dsh--reconnect session)
            (should (eq (agent-dash-session-state session) 'dead))
            (should (equal (agent-dash-data session :reconnect-delay) 30))
            (should (timerp (agent-dash-data session :reconnect-timer)))
            (should (equal (plist-get (agent-dash-item session "dsh-reconnect-error") :text)
                           "Host offline")))
        (cancel-timer (agent-dash-data session :reconnect-timer))))))

(defun agent-dash-dsh-reconnect-test-question ()
  "Return a forwarded question fixture."
  (agent-dash-json-read
   (concat "{\"type\":\"item\",\"value\":{\"type\":\"waterfall\",\"eventId\":\"Q\","
           "\"agentId\":\"S\",\"event\":\"user-questions/request\",\"request\":{"
           "\"questions\":[{\"id\":\"q\",\"question\":\"Pick\","
           "\"options\":[{\"label\":\"A\"}]}]}}}")))

(ert-deftest agent-dash-dsh-reconnect-events-replays-pending-question ()
  (let* ((session (agent-dash-session-create 'dsh "/tmp"))
         (buffer (generate-new-buffer " dsh-reconnect"))
         (agent-dash-dsh--session-list (list session))
         (agent-dash-dsh--waiting (make-hash-table :test #'equal))
         (agent-dash-dsh--events nil)
         on-item on-close)
    (setf (agent-dash-session-buffer session) buffer)
    (agent-dash-set-data session :sid "S")
    (unwind-protect
        (cl-letf (((symbol-function 'agent-dash-dsh--socket)
                   (lambda (_open item &optional close)
                     (setq on-item item on-close close) 'events-socket)))
          (agent-dash-dsh--ensure-events)
          (funcall on-item (agent-dash-json-read
                            (concat "{\"type\":\"item\",\"value\":{\"type\":\"ready\","
                                    "\"clientId\":\"old-client\"}}")))
          (funcall on-item (agent-dash-dsh-reconnect-test-question))
          (should (= (length (agent-dash-session-requests session)) 1))
          (funcall on-close 'events-socket)
          (should (eq (agent-dash-session-state session) 'dead))
          (should-not agent-dash-dsh--events)
          (should-not (agent-dash-session-requests session))
          (should (= (hash-table-count agent-dash-dsh--waiting) 0))
          (agent-dash-dsh--ensure-events)
          (funcall on-item (agent-dash-json-read
                            (concat "{\"type\":\"item\",\"value\":{\"type\":\"ready\","
                                    "\"clientId\":\"new-client\"}}")))
          (funcall on-item (agent-dash-dsh-reconnect-test-question))
          (should (equal (plist-get agent-dash-dsh--events :client) "new-client"))
          (should (= (length (agent-dash-session-requests session)) 1))
          (should (eq (plist-get (agent-dash-item session '(request . "Q")) :status)
                      'pending)))
      (when-let* ((timer (agent-dash-data session :reconnect-timer))) (cancel-timer timer))
      (kill-buffer buffer))))

(ert-deftest agent-dash-dsh-reconnect-snapshot-catches-up-without-duplicates ()
  (let ((session (agent-dash-session-create 'dsh "/tmp")))
    (agent-dash-dsh--event session (agent-dash-json-read
                                    "{\"seq\":1,\"type\":\"turn/start\",\"data\":{}}"))
    (let ((snapshot (agent-dash-json-read
                     (concat "{\"type\":\"item\",\"value\":{\"type\":\"snapshot\",\"records\":["
                             "{\"event\":{\"seq\":1,\"type\":\"turn/start\",\"data\":{}}},"
                             "{\"event\":{\"seq\":2,\"type\":\"assistant/message\",\"data\":{"
                             "\"message\":{\"id\":\"M\",\"content\":[{\"type\":\"text\","
                             "\"text\":\"Missed reply\"}]}}}},"
                             "{\"event\":{\"seq\":3,\"type\":\"turn/end\","
                             "\"data\":{\"reason\":{\"kind\":\"completed\"}}}}]}}"))))
      (agent-dash-dsh--item session snapshot)
      (agent-dash-dsh--item session snapshot)
      (should (eq (agent-dash-session-state session) 'idle))
      (should (= (length (agent-dash-session-items session)) 1))
      (should (equal (plist-get (agent-dash-item session "M") :text) "Missed reply")))))

(ert-deftest agent-dash-dsh-remember-open-chat-across-restart ()
  (let ((agent-dash-directory (make-temp-file "agent-dash-dsh-live-" t))
        (agent-dash-dsh--session-list nil)
        (agent-dash--sessions nil)
        (session (agent-dash-session-create 'dsh "/tmp")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-dash-dsh--inventory-modes) (lambda () '(desktop)))
                  ((symbol-function 'agent-dash-dsh--ensure-events) #'ignore)
                  ((symbol-function 'agent-dash-dsh--follow) #'ignore)
                  ((symbol-function 'agent-dash-dsh--call)
                   (lambda (method _args)
                     (should (equal method "session/list"))
                     (agent-dash-json-read
                      (concat "{\"items\":["
                              "{\"sessionId\":\"open\",\"blank\":true,\"running\":false},"
                              "{\"sessionId\":\"active\",\"blank\":true,\"running\":true},"
                              "{\"sessionId\":\"saved\",\"blank\":true,\"running\":false}]}")))))
          (agent-dash-backend-start 'dsh session "open")
          (let* ((agent-dash-dsh--session-list nil)
                 (rows (agent-dash-backend-sessions 'dsh nil)))
            (should (equal (mapcar (lambda (row) (plist-get row :id))
                                   (seq-filter #'agent-dash-hub-live-p rows))
                           '("open" "active"))))
          (agent-dash-backend-quit 'dsh session)
          (should (equal (mapcar (lambda (row) (plist-get row :id))
                                 (seq-filter #'agent-dash-hub-live-p
                                             (agent-dash-backend-sessions 'dsh nil)))
                         '("active"))))
      (delete-directory agent-dash-directory t))))

(ert-deftest agent-dash-dsh-permission-only-new-sessions ()
  (dolist (permission '("auto" nil))
    (let ((agent-dash-dsh-permission permission)
          (agent-dash-dsh--session-list nil) commands)
      (cl-letf (((symbol-function 'agent-dash-dsh--remember-chat) #'ignore)
                ((symbol-function 'agent-dash-dsh--call)
                 (lambda (method _args &rest _)
                   (agent-dash-json-read
                    (if (equal method "workspace/create")
                        "{\"workspace\":{\"workspaceId\":\"W\"}}" "{\"sessionId\":\"S\"}"))))
                ((symbol-function 'agent-dash-backend-send)
                 (lambda (_backend s text _images _mode)
                   (should (equal (agent-dash-data s :sid) "S")) (push text commands)))
                ((symbol-function 'agent-dash-dsh--ensure-events) #'ignore)
                ((symbol-function 'agent-dash-dsh--follow) #'ignore))
        (agent-dash-backend-start 'dsh (agent-dash-session-create 'dsh "/tmp"))
        (should (equal commands (when permission '("/permission auto"))))
        (setq commands nil)
        (agent-dash-backend-start 'dsh (agent-dash-session-create 'dsh "/tmp") "existing")
        (should-not commands)))))

(ert-deftest agent-dash-dsh-windows-bridge-uses-dpapi-and-validates-loopback ()
  (let ((file (make-temp-file "dash-bridge-"))
        (launch "http://127.0.0.1:1234/?token=fixture"))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert (concat "{\"version\":1,\"launch\":{\"encoding\":\"dpapi-current-user\","
                            "\"value\":\"sealed\"}}")))
          (cl-letf (((symbol-function 'agent-dash-dsh--powershell)
                     (lambda (_script input)
                       (should (equal input "sealed"))
                       launch)))
            (should (equal (agent-dash-dsh--desktop-launch file)
                           (list :launch launch :windows t)))
            (setq launch "http://192.0.2.1:1234/?token=fixture")
            (should-error (agent-dash-dsh--desktop-launch file))))
      (delete-file file))))

(provide 'agent-dash-dsh-reconnect-test)
;;; agent-dash-dsh-reconnect-test.el ends here
