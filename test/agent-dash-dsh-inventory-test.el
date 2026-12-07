;;; agent-dash-dsh-inventory-test.el --- DSH inventory recovery tests -*- lexical-binding: t; -*-

;;; Commentary:

;; Exercise the passive projection fallback with synthetic Host replies.

;;; Code:

(require 'ert)
(require 'agent-dash-dsh)

(ert-deftest agent-dash-dsh-inventory-recovers-missing-cold-projections ()
  "Recover and sort by the cold session's last prompt time."
  (let ((calls nil))
    (cl-letf (((symbol-function 'agent-dash-dsh--live-directory)
               (lambda () "/dev/null"))
              ((symbol-function 'agent-dash-dsh--cached-projections)
               (lambda (id) (when (equal id "cached") '(:prompts ("Cached prompt") :time 6000))))
              ((symbol-function 'agent-dash-dsh--call)
               (lambda (method args)
                 (push method calls)
                 (pcase method
                   ("session/list"
                    (agent-dash-json-read
                     (concat "{\"items\":["
                             "{\"sessionId\":\"cached\",\"cwd\":\"/project\",\"updatedAt\":6000,"
                             "\"projections\":{\"values\":{"
                             "\"sessionListMetadata\":{\"lastPromptAt\":6000}}}},"
                             "{\"sessionId\":\"cold\",\"cwd\":\"/project\",\"updatedAt\":1000},"
                             "{\"sessionId\":\"other-project\",\"cwd\":\"/elsewhere\"}]}")))
                   ("session/projections"
                    (should (equal args '(:request (:sessionId "cold"))))
                    (agent-dash-json-read
                     (concat "{\"kind\":\"sequenced\",\"asOfSeq\":18,\"values\":{"
                             "\"sessionListMetadata\":{\"lastPromptAt\":8250},"
                             "\"turnOutline\":[{\"prompt\":\"First\"},{\"prompt\":\" \"},"
                             "{\"prompt\":\"Latest\"}]}}")))
                   (_ (ert-fail method))))))
      (let* ((rows (agent-dash-backend-sessions 'dsh "/project"))
             (cold (car rows)))
        (should (equal (mapcar (lambda (row) (plist-get row :id)) rows) '("cold" "cached")))
        (should (equal (plist-get cold :first) "First"))
        (should (equal (plist-get cold :last) "Latest"))
        (should (= (plist-get cold :time) 8.25))
        (should (eq (plist-get cold :exact) t))
        (should (equal calls '("session/projections" "session/list")))))))

(ert-deftest agent-dash-dsh-inventory-keeps-rows-when-projections-unavailable ()
  "Keep partial rows and avoid passive reads for blank and subagent sessions."
  (let ((reads nil))
    (cl-letf (((symbol-function 'agent-dash-dsh--live-directory)
               (lambda () "/dev/null"))
              ((symbol-function 'agent-dash-dsh--cached-projections) #'ignore)
              ((symbol-function 'agent-dash-dsh--call)
               (lambda (method args)
                 (pcase method
                   ("session/list"
                    (agent-dash-json-read
                     (concat "{\"items\":["
                             "{\"sessionId\":\"unavailable\",\"updatedAt\":4000},"
                             "{\"sessionId\":\"empty-projection\",\"updatedAt\":3000},"
                             "{\"sessionId\":\"blank\",\"blank\":true,\"updatedAt\":2000},"
                             "{\"sessionId\":\"subagent\",\"origin\":\"subagent\","
                             "\"updatedAt\":1000},"
                             "{\"sessionId\":\"legacy\","
                             "\"formatStatus\":\"migration-required\"}]}")))
                   ("session/projections"
                    (let ((id (plist-get (plist-get args :request) :sessionId)))
                      (push id reads)
                      (if (equal id "unavailable")
                          (error "Fixture lookup failed")
                        (agent-dash-json-read
                         "{\"kind\":\"sequenced\",\"values\":{\"turnOutline\":[]}}"))))
                   (_ (ert-fail method))))))
      (let ((rows (agent-dash-backend-sessions 'dsh nil)))
        (should (equal (mapcar (lambda (row) (plist-get row :time)) rows)
                       '(4.0 3.0 2.0 1.0 0.0)))
        (should-not (seq-some (lambda (row)
                                (or (plist-get row :last) (plist-get row :exact)))
                              rows))
        (should (equal reads '("empty-projection" "unavailable")))))))

(ert-deftest agent-dash-dsh-inventory-tolerates-corrupt-cache ()
  "A corrupt on-disk projection leaves the passive preview path available."
  (let ((agent-dash-dsh-bridge-file "/fixture/bridge.json"))
    (cl-letf (((symbol-function 'file-readable-p) (lambda (_file) t))
              ((symbol-function 'insert-file-contents) (lambda (&rest _) (insert "invalid JSON")))
              ((symbol-function 'agent-dash-dsh--call)
               (lambda (method _args)
                 (should (equal method "session/projections"))
                 (agent-dash-json-read
                  (concat "{\"kind\":\"sequenced\",\"values\":{"
                          "\"turnOutline\":[{\"prompt\":\"Recovered\"}]}}")))))
      (let ((row (agent-dash-dsh--session-row
                  (agent-dash-json-read "{\"sessionId\":\"corrupt\",\"updatedAt\":1000}") nil)))
        (should (equal (plist-get row :last) "Recovered"))
        (should (= (plist-get row :time) 1.0))
        (should-not (plist-get row :exact))))))

(provide 'agent-dash-dsh-inventory-test)
;;; agent-dash-dsh-inventory-test.el ends here
