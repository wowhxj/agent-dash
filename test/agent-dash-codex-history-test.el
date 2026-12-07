;;; agent-dash-codex-history-test.el --- Codex history regressions -*- lexical-binding: t; -*-

;;; Commentary:

;; Cover the native rollout formats used to list Codex history.

;;; Code:

(require 'ert)
(require 'agent-dash-codex)

(ert-deftest agent-dash-codex-history-test-only-complete-setup-is-empty ()
  (let ((file (make-temp-file "agent-dash-codex-history-" nil ".jsonl"))
        (setup (concat "{\"type\":\"session_meta\",\"payload\":{}}\n"
                       "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\","
                       "\"role\":\"user\",\"content\":[{\"type\":\"input_text\","
                       "\"text\":\"<environment_context>example\"}]}}\n")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-dash-sqlite-rows)
                   (lambda (&rest _)
                     (list (agent-dash-json-read
                            (json-serialize (list :id "test" :rollout_path file :updated_at 1))))))
                  ((symbol-function 'agent-dash-holder-find) #'ignore))
          (with-temp-file file (insert setup))
          (let ((row (car (agent-dash-codex--indexed-sessions "unused" nil))))
            (should (plist-get row :empty))
            (should-not (plist-get row :last)))
          (dolist (record (list (concat "{\"type\":\"event_msg\","
                                        "\"payload\":{\"type\":\"user_message\"}}\n")
                                (concat "{\"type\":\"response_item\",\"payload\":{"
                                        "\"type\":\"message\",\"role\":\"user\","
                                        "\"content\":[{\"type\":\"input_image\"}]}}\n")
                                "{\"type\":\"response_item\""
                                "{\"role\":\"user\",invalid\n"))
            (with-temp-file file (insert setup record))
            (let ((row (car (agent-dash-codex--indexed-sessions "unused" nil))))
              (should-not (plist-get row :empty))
              (should-not (plist-get row :last)))))
      (delete-file file))))

(ert-deftest agent-dash-codex-history-test-compressed-empty-requires-zstd ()
  (skip-unless (executable-find "zstd"))
  (let* ((dir (make-temp-file "agent-dash-codex-compressed-" t))
         (file (expand-file-name "rollout.jsonl" dir)))
    (unwind-protect
        (progn
          (with-temp-file file (insert "{\"type\":\"session_meta\",\"payload\":{}}\n"))
          (should (eq 0 (call-process "zstd" nil nil nil "-q" file)))
          (delete-file file)
          (should (plist-get (agent-dash-codex--rollout-info file) :empty))
          (cl-letf (((symbol-function 'executable-find) #'ignore))
            (let (agent-dash-history-warnings)
              (should-not (plist-get (agent-dash-codex--rollout-info file) :empty))
              (should agent-dash-history-warnings)))
          (should-not (agent-dash-codex--rollout-info (expand-file-name "missing.jsonl" dir))))
      (delete-directory dir t))))

(ert-deftest agent-dash-codex-history-test-native-dialogue-fallback ()
  (let* ((file (make-temp-file "agent-dash-codex-dialogue-" nil ".jsonl"))
         (thread (make-hash-table :test #'equal))
         (rpc-result (make-hash-table :test #'equal))
         (dialogue (concat "{\"type\":\"session_meta\",\"payload\":{\"id\":\"test\"}}\n"
                           "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\","
                           "\"role\":\"user\",\"content\":[{\"type\":\"input_text\","
                           "\"text\":\"<environment_context>injected\"}]}}\n"
                           "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\","
                           "\"role\":\"user\",\"content\":[{\"type\":\"input_text\","
                           "\"text\":\"question\"}]}}\n"
                           "{\"type\":\"response_item\",\"payload\":{"
                           "\"type\":\"function_call_output\",\"output\":\"tool output\"}}\n"
                           "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\","
                           "\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\","
                           "\"text\":\"answer\"}]}}\n")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-dash-codex--command) #'ignore)
                  ((symbol-function 'agent-dash-holder-oneshot) (lambda (&rest _) rpc-result)))
          (puthash "thread" thread rpc-result)
          (puthash "id" "test" thread)
          (puthash "path" file thread)
          (with-temp-file file (insert dialogue))
          (should (equal (agent-dash-backend-transcript 'codex "test")
                         '((user . "question") (assistant . "answer"))))
          (remhash "path" thread)
          (cl-letf (((symbol-function 'agent-dash-codex--index) (lambda () "synthetic.sqlite"))
                    ((symbol-function 'agent-dash-sqlite-rows)
                     (lambda (_index query)
                       (should (string-suffix-p "WHERE id='test'" query))
                       (list (agent-dash-json-read (json-serialize (list :rollout_path file)))))))
            (should (equal (agent-dash-backend-transcript 'codex "test")
                           '((user . "question") (assistant . "answer")))))
          (puthash "path" file thread)
          (should-not (agent-dash-codex--rollout-dialogue file "wrong-id"))
          (dolist (record (list (concat "{\"type\":\"event_msg\","
                                        "\"payload\":{\"type\":\"thread_rolled_back\"}}\n")
                                "{\"type\":\"compacted\",\"payload\":{}}\n"
                                "{\"type\":\"session_meta\""))
            (with-temp-file file (insert dialogue record))
            (should-not (agent-dash-backend-transcript 'codex "test")))
          (puthash "turns" (agent-dash-json-read
                            (concat "[{\"items\":[{\"type\":\"agentMessage\","
                                    "\"text\":\"native answer\"}]}]"))
                   thread)
          (should (equal (agent-dash-backend-transcript 'codex "test")
                         '((assistant . "native answer")))))
      (delete-file file))))

(ert-deftest agent-dash-codex-history-test-old-app-server-rejection ()
  (let ((rpc-message "Codex: Invalid request")
        (recovered '((user . "question")))
        attempts)
    (cl-letf (((symbol-function 'agent-dash-codex--command) (lambda () '("Codex" "app-server")))
              ((symbol-function 'agent-dash-holder-oneshot)
               (lambda (&rest _) (signal 'error (list rpc-message))))
              ((symbol-function 'agent-dash-codex--dialogue-file) (lambda (_id _thread) "indexed"))
              ((symbol-function 'agent-dash-codex--rollout-dialogue)
               (lambda (file id)
                 (push (list file id) attempts)
                 recovered)))
      (should (equal (agent-dash-backend-transcript 'codex "test") recovered))
      (should (equal attempts '(("indexed" "test"))))
      (setq attempts nil)
      (should (equal (should-error (agent-dash-codex--dialogue
                                    "test" (agent-dash-session-create 'codex default-directory)))
                     '(error "Codex: Invalid request")))
      (should-not attempts)
      (setq recovered nil)
      (should (equal (should-error (agent-dash-backend-transcript 'codex "test"))
                     '(error "Codex: Invalid request")))
      (setq attempts nil
            rpc-message "Codex did not answer thread/read")
      (should (equal (should-error (agent-dash-backend-transcript 'codex "test"))
                     '(error "Codex did not answer thread/read")))
      (should-not attempts))))

(provide 'agent-dash-codex-history-test)
;;; agent-dash-codex-history-test.el ends here
