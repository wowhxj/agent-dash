;;; agent-dash-dsh-cache-test.el --- DSH projection cache tests -*- lexical-binding: t; -*-

;;; Commentary:

;; Temporary fixtures only: no real Host, bridge credentials or model calls.

;;; Code:

(require 'ert)
(require 'agent-dash-dsh)

(defun agent-dash-dsh-test-with-cache (version prompts callback)
  "Call CALLBACK with a temporary cache file of VERSION and PROMPTS."
  (let* ((directory (make-temp-file "agent-dash-dsh-test-" t))
         (coding-system-for-write 'utf-8-unix)
         (agent-dash-dsh-bridge-file
          (expand-file-name "bridge.json" directory))
         (file (expand-file-name
                "storages/session_projcache/sessions/fixture.json"
                directory)))
    (unwind-protect
        (progn
          (make-directory (file-name-directory file) t)
          (with-temp-file file
            (set-buffer-multibyte t)
            (insert
             (json-serialize
              (list :record
                    (list :rows
                          (list :sessionListMetadata '(:ver 1 :val (:lastPromptAt 8250))
                                :turnOutline
                                (list :ver version
                                      :val
                                      (list :turns
                                            (vconcat
                                             (mapcar
                                              (lambda (prompt)
                                                (list :prompt prompt))
                                              prompts))))))))))
          (funcall callback file))
      (delete-directory directory t))))

(ert-deftest agent-dash-dsh-prompts-version-two ()
  "Read version two prompts in their original order."
  (agent-dash-dsh-test-with-cache
   2 '("First question" "最后一句")
   (lambda (_file)
     (should (equal (plist-get (agent-dash-dsh--cached-projections "fixture") :prompts)
                    '("First question" "最后一句"))))))

(ert-deftest agent-dash-dsh-prompts-missing-file ()
  "Missing projection files produce no prompts."
  (agent-dash-dsh-test-with-cache
   2 '("First")
   (lambda (file)
     (delete-file file)
     (should-not (plist-get (agent-dash-dsh--cached-projections "fixture") :prompts)))))

(ert-deftest agent-dash-dsh-prompts-unsupported-version ()
  "Do not trust an unsupported projection format."
  (agent-dash-dsh-test-with-cache
   1 '("First")
   (lambda (_file)
     (should-not (plist-get (agent-dash-dsh--cached-projections "fixture") :prompts)))))

(ert-deftest agent-dash-dsh-prompts-ignore-empty-values ()
  "Filter empty, whitespace-only and non-string prompts."
  (agent-dash-dsh-test-with-cache
   2 '("" " \n\t" nil 42 "Keep me" "")
   (lambda (_file)
     (should (equal (plist-get (agent-dash-dsh--cached-projections "fixture") :prompts)
                    '("Keep me"))))))

(ert-deftest agent-dash-dsh-inventory-rechecks-stale-list-projections ()
  "Re-read a session when its synced disk checkpoint is newer than the list."
  (agent-dash-dsh-test-with-cache
   2 '("Cached prompt")
   (lambda (_file)
     (cl-letf (((symbol-function 'agent-dash-dsh--call)
                (lambda (method args)
                  (should (equal method "session/projections"))
                  (should (equal args '(:request (:sessionId "fixture"))))
                  (agent-dash-json-read
                   (concat "{\"kind\":\"sequenced\",\"values\":{"
                           "\"sessionListMetadata\":{\"lastPromptAt\":8300},"
                           "\"turnOutline\":[{\"prompt\":\"Latest\"}]}}")))))
       (let ((row (agent-dash-dsh--session-row
                   (agent-dash-json-read
                    (concat "{\"sessionId\":\"fixture\",\"projections\":{\"values\":{"
                            "\"sessionListMetadata\":{\"lastPromptAt\":6000}}}}")) nil)))
         (should (equal (plist-get row :last) "Latest"))
         (should (= (plist-get row :time) 8.3))
         (should (plist-get row :exact)))))))

(provide 'agent-dash-dsh-cache-test)
;;; agent-dash-dsh-cache-test.el ends here
