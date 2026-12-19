;;; claude-queue-agents.el --- claude-queue driving real agents -*- lexical-binding: t -*-
;; SPDX-License-Identifier: MIT
;;; Commentary:
;; Run by the agent-sandbox-agents check in batch Emacs, against the
;; mock model API.  It queues tasks for the real Codex and OpenCode
;; commands of the home-manager configurations of the check, through
;; the dispatch of claude-queue, in a checkout under the sandbox
;; profile, and checks each task's end state, session and transcript.
;;
;; The environment names the commands (CQA_CODEX, CQA_OPENCODE,
;; CQA_OPENCODE2), the consent plugin of each OpenCode version
;; (CQA_PLUGIN, CQA_PLUGIN2), OpenCode's plugin directory
;; (CQA_PLUGIN_DIR) and the checkout (CQA_ROOT).
;;; Code:

(require 'claude-queue)

(defun cqa--use-plugin (variable)
  "Install the consent plugin named by environment VARIABLE."
  (let ((target (expand-file-name "workbench-consent.js" (cqa--env "CQA_PLUGIN_DIR"))))
    (make-directory (file-name-directory target) t)
    (copy-file (cqa--env variable) target t)
    (set-file-modes target #o644)))

(defun cqa--env (name)
  "The value of environment variable NAME, which must be set."
  (or (getenv name) (error "%s is not set" name)))

(defun cqa--run (agent root instruction &optional model)
  "Queue INSTRUCTION for AGENT in ROOT with MODEL; return the finished entry."
  (let ((before (length (claude-queue--registry))))
    (claude-queue--dispatch-now
     (list :status 'queued :agent agent :instruction instruction
           :prompt instruction :name instruction :model model
           :root root :time (float-time)))
    (unless (> (length (claude-queue--registry)) before)
      (error "Dispatch of %S to %s failed: %S" instruction agent
             (plist-get (car (last claude-queue--pending)) :error))))
  (let ((entry (car (claude-queue--registry)))
        (started (float-time)))
    (with-timeout (300 (error "%s task %S did not finish" agent instruction))
      (while (gethash (plist-get entry :id) claude-queue--managed-processes)
        (accept-process-output nil 0.1)))
    ;; OpenCode 1 with a plugin would wait about 70 s for an npm install
    ;; it cannot reach here, unless the opencode module marked the
    ;; package installed.
    (when (and (equal claude-queue-opencode-program (cqa--env "CQA_OPENCODE"))
               (eq agent 'opencode)
               (> (- (float-time) started) 45))
      (error "OpenCode 1 task %S took %.0f s" instruction (- (float-time) started)))
    (message "cqa: %s %S -> %s, session %s" agent instruction
             (claude-queue--managed-state entry) (plist-get entry :session))
    (message "cqa: transcript\n%s"
             (claude-queue--render-turns (claude-queue--managed-turns entry)))
    entry))

(defun cqa--expect-done (entry tool-output)
  "ENTRY ended done with a session, its transcript showing TOOL-OUTPUT."
  (unless (equal "done" (claude-queue--managed-state entry))
    (error "Task %s ended %s: %s" (plist-get entry :id)
           (claude-queue--managed-state entry) (plist-get entry :error)))
  (unless (plist-get entry :session)
    (error "Task %s named no session" (plist-get entry :id)))
  (unless (seq-find (lambda (turn)
                      (and (equal (car turn) "Tool")
                           (string-match-p (regexp-quote tool-output) (cdr turn))))
                    (claude-queue--managed-turns entry))
    (error "Task %s transcript lacks a tool turn with %S"
           (plist-get entry :id) tool-output)))

(let* ((claude-queue-registry-file (make-temp-file "cqa-registry"))
       (claude-queue--registry nil)
       (claude-queue-log-directory (make-temp-file "cqa-logs" t))
       (claude-queue-codex-program (cqa--env "CQA_CODEX"))
       (claude-queue-opencode-program (cqa--env "CQA_OPENCODE"))
       (root (file-name-as-directory (cqa--env "CQA_ROOT"))))
  (unless (claude-queue--sandboxed-p root)
    (error "claude-queue does not see the sandbox profile in %s"
           claude-queue-claude-settings-file))
  ;; Inside the profile: each agent reaches the stand-in Emacs MCP
  ;; server, served from outside the sandbox.
  (cqa--expect-done (cqa--run 'codex root "Call the tool mark.") "marked")
  (cqa--use-plugin "CQA_PLUGIN")
  (cqa--expect-done (cqa--run 'opencode root "Call the tool mark.") "marked")
  (cqa--use-plugin "CQA_PLUGIN2")
  (let ((claude-queue-opencode-program (cqa--env "CQA_OPENCODE2"))
        (claude-queue-opencode-standalone t))
    (cqa--expect-done (cqa--run 'opencode root "Call the tool mark.") "marked"))
  (message "cqa: all tasks behaved"))

;;; claude-queue-agents.el ends here
