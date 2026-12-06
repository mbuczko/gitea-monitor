;;; gitea-monitor.el --- Emacs integration with gitea actions -*- lexical-binding: t; -*-
;;
;; Copyright (C) 2026 Michał Buczko
;;
;; Author: Michał Buczko <michal@buczko.pl>
;; Maintainer: Michał Buczko <michal@buczko.pl>
;; Created: December 06, 2026
;; Modified: December 06, 2026
;; Version: 0.1.0
;; Keywords: tools vc convenience
;; Homepage: https://github.com/mbuczko/gitea-monitor
;; Package-Requires: ((emacs "27.1"))
;;
;; This file is not part of GNU Emacs.
;;
;;; Commentary:
;;
;; Monitor Gitea Actions (workflow runs, jobs and steps) from Emacs.
;;
;; `M-x gitea-monitor' lists the repositories known to your Gitea
;; instance and asks which one to monitor.  The monitor buffer shows
;; the workflow runs of the repository, most recent first.  Press RET
;; (or click with the mouse) on a run to reveal its jobs, and on a job
;; to reveal its steps.  Runs and jobs that are still running are
;; polled and animated with a spinner; press `g' to refresh manually
;; and `o' to open the run or job in a browser.
;;
;; Credentials are looked up in authinfo (see `auth-sources'): the
;; first entry whose login ends with "^gitea-monitor" is used, and the
;; host, the login (with the suffix stripped) and the password (the
;; API token) are taken from that same entry, e.g.:
;;
;;   machine gitea.example.com login michal^gitea-monitor password <token>
;;
;; The token needs at least the read:repository scope.
;;
;;; Code:

(require 'auth-source)
(require 'cl-lib)
(require 'iso8601)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'url)

(defvar url-http-end-of-headers)
(defvar url-http-response-status)

(declare-function evil-define-key* "evil-core")

(defgroup gitea-monitor nil
  "Monitor Gitea Actions."
  :group 'tools
  :prefix "gitea-monitor-")

(defcustom gitea-monitor-scheme "https"
  "Scheme used to reach the Gitea instance."
  :type 'string)

(defcustom gitea-monitor-poll-interval 5
  "Seconds between status polls while runs or jobs are still running."
  :type 'number)

(defcustom gitea-monitor-max-runs 50
  "Maximum number of workflow runs shown for a repository."
  :type 'integer)

(defcustom gitea-monitor-spinner-frames
  ["◐" "◓" "◑" "◒"]
  "Frames used to animate runs, jobs and steps that are still running."
  :type '(vector string))

(defcustom gitea-monitor-icon-success "✓"
  "Icon for successful runs, jobs and steps."
  :type 'string)

(defcustom gitea-monitor-icon-failure "✕"
  "Icon for failed runs, jobs and steps."
  :type 'string)

(defcustom gitea-monitor-icon-cancelled "⊘"
  "Icon for cancelled runs, jobs and steps."
  :type 'string)

(defcustom gitea-monitor-icon-pending "○"
  "Icon for pending, queued or skipped runs, jobs and steps."
  :type 'string)

(defface gitea-monitor-success-face
  '((t :inherit success))
  "Face for successful runs, jobs and steps.")

(defface gitea-monitor-failure-face
  '((t :inherit error))
  "Face for failed runs, jobs and steps.")

(defface gitea-monitor-running-face
  '((t :inherit warning))
  "Face for runs, jobs and steps that are still running.")

(defface gitea-monitor-pending-face
  '((t :inherit shadow))
  "Face for pending, queued or skipped runs, jobs and steps.")

(defface gitea-monitor-title-face
  '((t :weight bold))
  "Face for run titles and job names.")

(defface gitea-monitor-meta-face
  '((t :inherit shadow))
  "Face for secondary information.")

(defconst gitea-monitor--login-suffix "^gitea-monitor"
  "Suffix of the authinfo login used to find Gitea credentials.")

(defconst gitea-monitor--page-size 50
  "Number of items requested per API page.")

(cl-defstruct (gitea-monitor--conn (:constructor gitea-monitor--conn-create))
  "Connection to a Gitea instance: HOST, PORT, LOGIN and API TOKEN."
  host port login token)

(defvar-local gitea-monitor--conn nil
  "Connection used by the current monitor buffer.")

(defvar-local gitea-monitor--repo nil
  "Repository monitored by the current buffer, as \"owner/name\".")

(defvar-local gitea-monitor--workflows nil
  "List of workflow objects of the monitored repository.")

(defvar-local gitea-monitor--runs nil
  "List of workflow run objects, most recent first.")

(defvar-local gitea-monitor--jobs nil
  "Hash table mapping expanded run ids to their job lists.")

(defvar-local gitea-monitor--expanded-runs nil
  "Hash table of run ids whose jobs are shown.")

(defvar-local gitea-monitor--expanded-jobs nil
  "Hash table of job ids whose steps are shown.")

(defvar-local gitea-monitor--loading nil
  "Non-nil while a refresh is in flight.")

(defvar-local gitea-monitor--error nil
  "Error message of the last refresh, or nil.")

(defvar-local gitea-monitor--last-updated nil
  "Time of the last successful refresh.")

(defvar-local gitea-monitor--poll-timer nil
  "Timer used to poll the status of running runs and jobs.")

(defvar-local gitea-monitor--spin-timer nil
  "Timer used to animate the spinner of running runs and jobs.")

(defvar-local gitea-monitor--spinner-frame 0
  "Index of the spinner frame currently displayed.")


;;; Credentials

(defun gitea-monitor--credentials ()
  "Return a `gitea-monitor--conn' for the configured Gitea instance.

The credentials are read from the authinfo entry whose login ends
with \"^gitea-monitor\"; the suffix is stripped from the login.
Return nil when there is no such entry."
  (let ((entry
         (seq-find (lambda (candidate)
                     (string-match-p
                      (concat (regexp-quote gitea-monitor--login-suffix) "\\'")
                      (format "%s" (or (plist-get candidate :user) ""))))
                   (auth-source-search :max 100))))
    (when entry
      (let ((secret (plist-get entry :secret)))
        (gitea-monitor--conn-create
         :host (plist-get entry :host)
         :port (plist-get entry :port)
         :login (string-remove-suffix gitea-monitor--login-suffix
                                      (format "%s" (plist-get entry :user)))
         :token (if (functionp secret) (funcall secret) secret))))))


;;; HTTP

(defun gitea-monitor--url (conn path)
  "Return the API URL of PATH on the instance CONN points to."
  (let ((port (gitea-monitor--conn-port conn)))
    (format "%s://%s%s/api/v1%s"
            gitea-monitor-scheme
            (gitea-monitor--conn-host conn)
            (if (and port (not (member (format "%s" port) '("443" "80"))))
                (format ":%s" port)
              "")
            path)))

(defun gitea-monitor--get (conn path callback)
  "GET PATH from the Gitea instance CONN points to.

CALLBACK is called with two arguments, the parsed JSON data and an
error message, exactly one of which is nil.  It is called in the
buffer that was current when this function was called, or not at
all when that buffer has been killed in the meantime."
  (let ((origin (current-buffer))
        (url-request-extra-headers
         (list (cons "Authorization"
                     (concat "token " (gitea-monitor--conn-token conn)))
               (cons "Accept" "application/json")))
        (url-show-status nil))
    (url-retrieve
     (gitea-monitor--url conn path)
     (lambda (status)
       (let ((response (current-buffer))
             (data nil)
             (err nil))
         (unwind-protect
             (condition-case exception
                 (let ((http-status (and (numberp
                                          (bound-and-true-p
                                           url-http-response-status))
                                         url-http-response-status)))
                   (when (bound-and-true-p url-http-end-of-headers)
                     (goto-char url-http-end-of-headers)
                     (let ((json-object-type 'alist)
                           (json-array-type 'list)
                           (json-key-type 'symbol)
                           (json-false nil)
                           (json-null nil))
                       (setq data (ignore-errors (json-read)))))
                   (cond ((and http-status (>= http-status 400))
                          (setq err (format "HTTP %d: %s"
                                            http-status
                                            (or (alist-get 'message data)
                                                "request failed"))
                                data nil))
                         ((plist-get status :error)
                          (setq err (format "%s"
                                            (plist-get status :error))
                                data nil))))
               (error (setq err (error-message-string exception))))
           (kill-buffer response))
         (when (buffer-live-p origin)
           (with-current-buffer origin
             (funcall callback data err)))))
     nil t t)))

(defun gitea-monitor--get-paged (conn make-path key max-items callback)
  "Fetch up to MAX-ITEMS items spread over consecutive API pages.

MAKE-PATH is called with a page number and must return the API
path of that page on the instance CONN points to.  KEY is the key
under which each response carries the list of items.  CALLBACK is
called with the accumulated items and an error message, exactly
one of which is nil."
  (let ((acc nil)
        (page 1))
    (cl-labels
        ((fetch ()
           (gitea-monitor--get
            conn (funcall make-path page)
            (lambda (data err)
              (if err
                  (funcall callback nil err)
                (let ((items (alist-get key data)))
                  (setq acc (append acc items))
                  (if (and (< (length acc) max-items)
                           (>= (length items) gitea-monitor--page-size))
                      (progn
                        (setq page (1+ page))
                        (fetch))
                    (funcall callback (seq-take acc max-items) nil))))))))
      (fetch))))


;;; API paths

(defun gitea-monitor--api-repos-path (page)
  "Return the API path of page PAGE of the repository search."
  (format "/repos/search?limit=%d&page=%d" gitea-monitor--page-size page))

(defun gitea-monitor--api-workflows-path (repo)
  "Return the API path listing the workflows of REPO."
  (format "/repos/%s/actions/workflows" repo))

(defun gitea-monitor--api-runs-path (repo page)
  "Return the API path of page PAGE of the workflow runs of REPO."
  (format "/repos/%s/actions/runs?limit=%d&page=%d"
          repo gitea-monitor--page-size page))

(defun gitea-monitor--api-jobs-path (repo run-id)
  "Return the API path listing the jobs of run RUN-ID of REPO."
  (format "/repos/%s/actions/runs/%s/jobs" repo run-id))


;;; Data helpers

(defun gitea-monitor--hash-keys (table)
  "Return a list of the keys of hash table TABLE."
  (let (keys)
    (maphash (lambda (key _) (push key keys)) table)
    keys))

(defun gitea-monitor--parse-time (string)
  "Parse ISO 8601 STRING into a time value, or return nil.

Gitea uses \"0001-01-01T00:00:00Z\" and the epoch to mean \"no
time\", e.g. for the completion time of a running run."
  (when (stringp string)
    (ignore-errors
      (let ((time (encode-time (iso8601-parse string))))
        (and time (> (float-time time) 0) time)))))

(defun gitea-monitor--format-time (time)
  "Format TIME as a short local date-time string."
  (format-time-string "%Y-%m-%d %H:%M" time))

(defun gitea-monitor--duration (start end)
  "Return a human readable duration between START and END, or nil."
  (when (and start end)
    (let ((secs (max 0 (round (float-time (time-subtract end start))))))
      (cond ((< secs 60) (format "%ds" secs))
            ((< secs 3600) (format "%dm %02ds" (/ secs 60) (% secs 60)))
            (t (format "%dh %02dm" (/ secs 3600) (% (/ secs 60) 60)))))))

(defun gitea-monitor--completed-p (object)
  "Non-nil when run, job or step OBJECT has completed."
  (equal (alist-get 'status object) "completed"))

(defun gitea-monitor--running-p (object)
  "Non-nil when run, job or step OBJECT is currently running."
  (member (alist-get 'status object) '("in_progress" "running")))

(defun gitea-monitor--active-p (object)
  "Non-nil when OBJECT has not finished yet and is worth polling."
  (and (alist-get 'status object)
       (not (gitea-monitor--completed-p object))))

(defun gitea-monitor--spinner-char ()
  "Return the current spinner frame."
  (aref gitea-monitor-spinner-frames
        (mod gitea-monitor--spinner-frame
             (length gitea-monitor-spinner-frames))))

(defun gitea-monitor--icon (object)
  "Return the status icon of run, job or step OBJECT."
  (let ((status (alist-get 'status object))
        (conclusion (alist-get 'conclusion object)))
    (cond
     ((equal status "completed")
      (pcase conclusion
        ("success"
         (propertize gitea-monitor-icon-success
                     'face 'gitea-monitor-success-face))
        ((or "failure" "timed_out" "action_required")
         (propertize gitea-monitor-icon-failure
                     'face 'gitea-monitor-failure-face))
        ("cancelled"
         (propertize gitea-monitor-icon-cancelled
                     'face 'gitea-monitor-failure-face))
        (_
         (propertize gitea-monitor-icon-pending
                     'face 'gitea-monitor-pending-face))))
     ((gitea-monitor--running-p object)
      (propertize (gitea-monitor--spinner-char)
                  'face 'gitea-monitor-running-face
                  'gitea-monitor-spinner t))
     (t
      (propertize gitea-monitor-icon-pending
                  'face 'gitea-monitor-pending-face)))))

(defun gitea-monitor--status-text (object)
  "Return the status of run, job or step OBJECT as a short string."
  (let ((status (alist-get 'status object)))
    (cond ((equal status "completed")
           (or (alist-get 'conclusion object) "completed"))
          ((equal status "in_progress") "running")
          (t (or status "unknown")))))

(defun gitea-monitor--status-face (object)
  "Return the face matching the status of OBJECT."
  (cond ((equal (alist-get 'conclusion object) "success")
         'gitea-monitor-success-face)
        ((member (alist-get 'conclusion object)
                 '("failure" "timed_out" "cancelled" "action_required"))
         'gitea-monitor-failure-face)
        ((gitea-monitor--running-p object)
         'gitea-monitor-running-face)
        (t 'gitea-monitor-pending-face)))

(defun gitea-monitor--workflow-name (path)
  "Resolve the display name of the workflow behind run PATH.

PATH looks like \"deploy.yml@refs/tags/v0.0.44\".  The name is
taken from the workflows of the repository, falling back to the
workflow file name."
  (let* ((file (car (split-string (or path "") "@")))
         (workflow (seq-find (lambda (candidate)
                               (equal (alist-get 'id candidate) file))
                             gitea-monitor--workflows)))
    (or (alist-get 'name workflow)
        (file-name-sans-extension
         (file-name-nondirectory (or file "?"))))))

(defun gitea-monitor--run-tag (run)
  "Return the tag RUN was started for, or nil when it is not a tag."
  (let ((ref (cadr (split-string (or (alist-get 'path run) "") "@"))))
    (when (and ref (string-prefix-p "refs/tags/" ref))
      (string-remove-prefix "refs/tags/" ref))))

(defun gitea-monitor--run-duration (run)
  "Return the duration of RUN, still ticking when it is running."
  (gitea-monitor--duration
   (gitea-monitor--parse-time (alist-get 'started_at run))
   (or (gitea-monitor--parse-time (alist-get 'completed_at run))
       (and (gitea-monitor--active-p run) (current-time)))))

(defun gitea-monitor--job-duration (job)
  "Return the duration of JOB, still ticking when it is running."
  (gitea-monitor--duration
   (gitea-monitor--parse-time (alist-get 'started_at job))
   (or (gitea-monitor--parse-time (alist-get 'completed_at job))
       (and (gitea-monitor--active-p job) (current-time)))))

(defun gitea-monitor--job-active-p (job)
  "Non-nil when JOB or any of its steps is still active."
  (or (gitea-monitor--active-p job)
      (seq-some #'gitea-monitor--active-p (alist-get 'steps job))))

(defun gitea-monitor--any-active-p ()
  "Non-nil when any shown run, job or step is still active."
  (or (seq-some #'gitea-monitor--active-p gitea-monitor--runs)
      (let ((active nil))
        (maphash
         (lambda (_run-id jobs)
           (when (seq-some #'gitea-monitor--job-active-p jobs)
             (setq active t)))
         gitea-monitor--jobs)
        active)))


;;; Rendering

(defun gitea-monitor--insert (text &rest props)
  "Insert TEXT followed by a newline, applying PROPS to the line.

The newline does not get the `mouse-face' property, so hover
highlighting stays on this line instead of spilling over the
following lines."
  (gitea-monitor--insert-line text nil props))

(defun gitea-monitor--insert-continued (text &rest props)
  "Insert TEXT like `gitea-monitor--insert', but keep PROPS on the newline.

Use this for lines that continue a block, so that hover
highlighting spans the whole block instead of a single line."
  (gitea-monitor--insert-line text t props))

(defun gitea-monitor--insert-line (text continued props)
  "Insert TEXT, a newline and apply PROPS to both.

When CONTINUED is non-nil, the newline keeps the `mouse-face'
property too, joining this line and the next one into a single
hover-highlight region."
  (let ((start (point)))
    (insert text "\n")
    (when props
      (add-text-properties start (1- (point)) props)
      (add-text-properties (1- (point)) (point)
                           (if continued
                               props
                             (gitea-monitor--drop-mouse-face props))))))

(defun gitea-monitor--drop-mouse-face (props)
  "Return a copy of PROPS, a plist, without the `mouse-face' entry."
  (let (result)
    (while props
      (unless (eq (car props) 'mouse-face)
        (push (car props) result)
        (push (cadr props) result))
      (setq props (cddr props)))
    (nreverse result)))

(defun gitea-monitor--insert-header ()
  "Insert the header of the monitor buffer."
  (gitea-monitor--insert
   (propertize (format "Gitea Actions · %s" gitea-monitor--repo)
               'face 'bold))
  (gitea-monitor--insert
   (propertize (format "%s://%s/%s/actions"
                       gitea-monitor-scheme
                       (gitea-monitor--conn-host gitea-monitor--conn)
                       gitea-monitor--repo)
               'face 'gitea-monitor-meta-face))
  (gitea-monitor--insert
   (propertize
    (concat
     (when gitea-monitor--last-updated
       (format "updated %s  "
               (format-time-string "%H:%M:%S" gitea-monitor--last-updated)))
     (if (gitea-monitor--any-active-p)
         (format "polling every %ss  " gitea-monitor-poll-interval)
       "")
     "g: refresh · RET: expand · o: open in browser")
    'face 'gitea-monitor-meta-face))
  (insert "\n"))

(defun gitea-monitor--insert-run (run)
  "Insert the block of lines describing workflow RUN."
  (let* ((id (alist-get 'id run))
         (expanded (gethash id gitea-monitor--expanded-runs))
         (twistie (if expanded "▾" "▸"))
         (title (or (alist-get 'display_title run) "(no title)"))
         (sha (alist-get 'head_sha run))
         (author (or (alist-get 'login (alist-get 'actor run)) "?"))
         (tag (gitea-monitor--run-tag run))
         (finished (gitea-monitor--parse-time (alist-get 'completed_at run)))
         (duration (gitea-monitor--run-duration run))
         (url (alist-get 'html_url run))
         (props (list 'gitea-monitor-kind 'run
                      'gitea-monitor-id id
                      'gitea-monitor-url url
                      'mouse-face 'highlight
                      'help-echo "mouse-1/RET: expand or collapse"))
         ;; When the run is collapsed, the third line joins the block
         ;; region; when expanded, it must not leak into the job lines.
         (last-line-inserter (if expanded
                                 #'gitea-monitor--insert
                               #'gitea-monitor--insert-continued)))
    (apply #'gitea-monitor--insert-continued
           (concat twistie " " (gitea-monitor--icon run) " "
                   (propertize title 'face 'gitea-monitor-title-face))
           props)
    (apply #'gitea-monitor--insert-continued
           (concat "    "
                   (propertize (if (and sha (>= (length sha) 10))
                                   (substring sha 0 10)
                                 (or sha "?"))
                               'face 'gitea-monitor-meta-face)
                   " pushed by "
                   (propertize author 'face 'gitea-monitor-meta-face)
                   (when tag
                     (concat " "
                             (propertize (format "[%s]" tag)
                                         'face 'gitea-monitor-meta-face))))
           props)
    (apply last-line-inserter
           (concat "    "
                   (propertize (format "%s #%s"
                                       (gitea-monitor--workflow-name
                                        (alist-get 'path run))
                                       (alist-get 'run_number run))
                               'face 'gitea-monitor-meta-face)
                   " · "
                   (propertize (gitea-monitor--status-text run)
                               'face (gitea-monitor--status-face run))
                   (when finished
                     (concat " · finished "
                             (gitea-monitor--format-time finished)))
                   (when duration
                     (concat " · " duration)))
           props)
    (when expanded
      (let ((jobs (gethash id gitea-monitor--jobs :loading)))
        (cond
         ((eq jobs :loading)
          (apply #'gitea-monitor--insert "      loading jobs…" props))
         ((null jobs)
          (apply #'gitea-monitor--insert "      no jobs (yet)" props))
         (t
          (dolist (job jobs)
            (gitea-monitor--insert-job job))))))
    (insert "\n")))

(defun gitea-monitor--insert-job (job)
  "Insert the block of lines describing workflow JOB."
  (let* ((id (alist-get 'id job))
         (expanded (gethash id gitea-monitor--expanded-jobs))
         (twistie (if expanded "▾" "▸"))
         (duration (gitea-monitor--job-duration job))
         (runner (alist-get 'runner_name job))
         (url (alist-get 'html_url job))
         (props (list 'gitea-monitor-kind 'job
                      'gitea-monitor-id id
                      'gitea-monitor-url url
                      'mouse-face 'highlight
                      'help-echo "mouse-1/RET: expand or collapse")))
    (apply #'gitea-monitor--insert
           (concat "      " twistie " " (gitea-monitor--icon job) " "
                   (propertize (or (alist-get 'name job) "(unnamed)")
                               'face 'gitea-monitor-title-face)
                   " · "
                   (propertize (gitea-monitor--status-text job)
                               'face (gitea-monitor--status-face job))
                   (when duration
                     (concat " · " duration))
                   (when (and runner (not (gitea-monitor--completed-p job)))
                     (concat " · on " runner)))
           props)
    (when expanded
      (dolist (step (alist-get 'steps job))
        (gitea-monitor--insert-step step id url)))))

(defun gitea-monitor--insert-step (step job-id job-url)
  "Insert the line describing STEP of the job JOB-ID with JOB-URL."
  (let* ((started (gitea-monitor--parse-time (alist-get 'started_at step)))
         (completed (gitea-monitor--parse-time (alist-get 'completed_at step)))
         (duration (gitea-monitor--duration
                    started
                    (or completed
                        (and (gitea-monitor--active-p step) (current-time))))))
    (gitea-monitor--insert
     (concat "          " (gitea-monitor--icon step) " "
             (propertize (or (alist-get 'name step) "(unnamed)")
                         'face 'gitea-monitor-meta-face)
             (when duration
               (propertize (concat " · " duration)
                           'face 'gitea-monitor-meta-face)))
     'gitea-monitor-kind 'step
     'gitea-monitor-id job-id
     'gitea-monitor-url job-url
     'mouse-face 'highlight
     'help-echo "mouse-1/RET: collapse job")))

(defun gitea-monitor--position-candidates ()
  "Return (KIND . ID) candidates describing the position of point."
  (let ((kind (get-text-property (point) 'gitea-monitor-kind))
        (id (get-text-property (point) 'gitea-monitor-id)))
    (when kind
      (if (eq kind 'step)
          (list (cons 'step id) (cons 'job id))
        (list (cons kind id))))))

(defun gitea-monitor--restore-position (candidates)
  "Move point to the first line matching one of CANDIDATES."
  (let ((found nil))
    (while (and candidates (not found))
      (let ((kind (caar candidates))
            (id (cdar candidates))
            (pos (point-min)))
        (while (and (not found)
                    (setq pos (text-property-any
                               pos (point-max) 'gitea-monitor-kind kind)))
          (when (eql (get-text-property pos 'gitea-monitor-id) id)
            (setq found pos))
          (setq pos (1+ pos))))
      (setq candidates (cdr candidates)))
    (goto-char (or found (point-min)))))

(defun gitea-monitor--render ()
  "Re-render the whole content of the current monitor buffer."
  (let ((inhibit-read-only t)
        (candidates (gitea-monitor--position-candidates)))
    (erase-buffer)
    (gitea-monitor--insert-header)
    (when gitea-monitor--error
      (gitea-monitor--insert
       (propertize (format "Error: %s" gitea-monitor--error)
                   'face 'gitea-monitor-failure-face))
      (insert "\n"))
    (if (and (null gitea-monitor--runs)
             (not gitea-monitor--error))
        (gitea-monitor--insert
         (propertize (if gitea-monitor--loading
                         "Loading…"
                       "No workflow runs.")
                     'face 'gitea-monitor-meta-face))
      (dolist (run gitea-monitor--runs)
        (gitea-monitor--insert-run run)))
    (gitea-monitor--restore-position candidates)
    (gitea-monitor--update-timers)))


;;; Timers

(defun gitea-monitor--cancel-timers ()
  "Cancel the poll and spinner timers of the current buffer."
  (dolist (timer (list gitea-monitor--poll-timer gitea-monitor--spin-timer))
    (when timer
      (cancel-timer timer)))
  (setq gitea-monitor--poll-timer nil
        gitea-monitor--spin-timer nil))

(defun gitea-monitor--update-timers ()
  "Start or stop the poll and spinner timers to match the shown state."
  (if (gitea-monitor--any-active-p)
      (progn
        (unless gitea-monitor--poll-timer
          (setq gitea-monitor--poll-timer
                (run-at-time gitea-monitor-poll-interval
                             gitea-monitor-poll-interval
                             #'gitea-monitor--poll-tick
                             (current-buffer))))
        (unless gitea-monitor--spin-timer
          (setq gitea-monitor--spin-timer
                (run-at-time 0.12 0.12
                             #'gitea-monitor--spin-tick
                             (current-buffer)))))
    (gitea-monitor--cancel-timers)))

(defun gitea-monitor--poll-tick (buffer)
  "Refresh BUFFER when it is visible and no refresh is in flight."
  (when (and (buffer-live-p buffer)
             (get-buffer-window buffer t))
    (with-current-buffer buffer
      (unless gitea-monitor--loading
        (gitea-monitor-refresh)))))

(defun gitea-monitor--spin-tick (buffer)
  "Advance the spinner animation in BUFFER by one frame."
  (when (and (buffer-live-p buffer)
             (get-buffer-window buffer t))
    (with-current-buffer buffer
      (gitea-monitor--spin-update))))

(defun gitea-monitor--spin-update ()
  "Replace all spinner characters with the current frame.

The replacement keeps the text properties of the character it
replaces, so hover highlighting and the clickable regions stay
intact while the animation runs."
  (setq gitea-monitor--spinner-frame (1+ gitea-monitor--spinner-frame))
  (let ((inhibit-read-only t)
        (frame (gitea-monitor--spinner-char))
        (pos (point-min)))
    (save-excursion
      (while (setq pos (text-property-any
                        pos (point-max) 'gitea-monitor-spinner t))
        (goto-char pos)
        (let ((props (text-properties-at pos))
              (next (next-single-property-change
                     pos 'gitea-monitor-spinner)))
          (delete-char 1)
          (insert (apply #'propertize frame props))
          (setq pos (or next (point-max))))))))


;;; Fetching

(defun gitea-monitor--refresh-jobs (run-ids)
  "Fetch the jobs of RUN-IDS one by one, then re-render."
  (if (null run-ids)
      (gitea-monitor--render)
    (gitea-monitor--get
     gitea-monitor--conn
     (gitea-monitor--api-jobs-path gitea-monitor--repo (car run-ids))
     (lambda (data err)
       (unless err
         (puthash (car run-ids) (alist-get 'jobs data) gitea-monitor--jobs))
       (gitea-monitor--refresh-jobs (cdr run-ids))))))

(defun gitea-monitor--toggle-run (id)
  "Expand or collapse the jobs of the run with ID."
  (if (gethash id gitea-monitor--expanded-runs)
      (progn
        (remhash id gitea-monitor--expanded-runs)
        (remhash id gitea-monitor--jobs)
        (gitea-monitor--render))
    (puthash id t gitea-monitor--expanded-runs)
    (gitea-monitor--render)
    (gitea-monitor--get
     gitea-monitor--conn
     (gitea-monitor--api-jobs-path gitea-monitor--repo id)
     (lambda (data err)
       (if err
           (message "gitea-monitor: %s" err)
         (puthash id (alist-get 'jobs data) gitea-monitor--jobs))
       (gitea-monitor--render)))))

(defun gitea-monitor--toggle-job (id)
  "Expand or collapse the steps of the job with ID."
  (if (gethash id gitea-monitor--expanded-jobs)
      (remhash id gitea-monitor--expanded-jobs)
    (puthash id t gitea-monitor--expanded-jobs))
  (gitea-monitor--render))


;;; Mode and commands

(defvar gitea-monitor-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'gitea-monitor-toggle)
    (define-key map (kbd "TAB") #'gitea-monitor-toggle)
    (define-key map (kbd "g") #'gitea-monitor-refresh)
    (define-key map (kbd "o") #'gitea-monitor-browse)
    (define-key map [mouse-1] #'gitea-monitor-mouse-toggle)
    map)
  "Keymap for `gitea-monitor-mode'.")

(define-derived-mode gitea-monitor-mode special-mode "Gitea-Monitor"
  "Major mode for monitoring Gitea Actions.

\\{gitea-monitor-mode-map}"
  (setq truncate-lines t)
  (add-hook 'kill-buffer-hook #'gitea-monitor--cancel-timers nil t))

(defun gitea-monitor--setup-evil ()
  "Bind the commands of `gitea-monitor-mode-map' in Evil states.

Without this, Evil's normal and motion states shadow the mode
map: `g' is a prefix key, `o' opens a line below and `q' starts a
macro recording, so the bindings never fire."
  (evil-define-key* '(normal motion) gitea-monitor-mode-map
                    (kbd "g") #'gitea-monitor-refresh
                    (kbd "o") #'gitea-monitor-browse
                    (kbd "RET") #'gitea-monitor-toggle
                    (kbd "TAB") #'gitea-monitor-toggle
                    (kbd "q") #'quit-window))

(with-eval-after-load 'evil
  (gitea-monitor--setup-evil))

(defun gitea-monitor-toggle ()
  "Expand or collapse the run or job at point."
  (interactive)
  (let ((kind (get-text-property (point) 'gitea-monitor-kind))
        (id (get-text-property (point) 'gitea-monitor-id)))
    (pcase kind
      ('run (gitea-monitor--toggle-run id))
      ((or 'job 'step) (gitea-monitor--toggle-job id))
      (_ (user-error "Nothing to expand here")))))

(defun gitea-monitor-mouse-toggle (event)
  "Expand or collapse the run or job clicked in EVENT."
  (interactive "e")
  (let ((position (posn-point (event-start event)))
        (window (posn-window (event-start event))))
    (when (and (integerp position) (windowp window))
      (with-selected-window window
        (goto-char position)
        (gitea-monitor-toggle)))))

(defun gitea-monitor-refresh ()
  "Refresh the workflow runs and the jobs of expanded runs."
  (interactive)
  (unless gitea-monitor--conn
    (user-error "Not a gitea-monitor buffer"))
  (setq gitea-monitor--loading t)
  (gitea-monitor--get-paged
   gitea-monitor--conn
   (lambda (page) (gitea-monitor--api-runs-path gitea-monitor--repo page))
   'workflow_runs
   gitea-monitor-max-runs
   (lambda (runs err)
     (setq gitea-monitor--loading nil
           gitea-monitor--error err)
     (when runs
       (setq gitea-monitor--runs runs
             gitea-monitor--last-updated (current-time)))
     (if err
         (gitea-monitor--render)
       (gitea-monitor--refresh-jobs
        (gitea-monitor--hash-keys gitea-monitor--expanded-runs))))))

(defun gitea-monitor-browse ()
  "Open the run or job at point in a web browser."
  (interactive)
  (let ((url (get-text-property (point) 'gitea-monitor-url)))
    (if url
        (browse-url url)
      (user-error "No URL at point"))))

(defun gitea-monitor--open (conn repo)
  "Open a monitor buffer for REPO using connection CONN."
  (let ((buffer (get-buffer-create (format "*gitea-monitor: %s*" repo))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'gitea-monitor-mode)
        (gitea-monitor-mode))
      (setq gitea-monitor--conn conn
            gitea-monitor--repo repo
            gitea-monitor--jobs (make-hash-table :test 'eql)
            gitea-monitor--expanded-runs (make-hash-table :test 'eql)
            gitea-monitor--expanded-jobs (make-hash-table :test 'eql)
            gitea-monitor--loading t
            gitea-monitor--error nil)
      (gitea-monitor--render)
      (gitea-monitor--get
       conn (gitea-monitor--api-workflows-path repo)
       (lambda (data err)
         (unless err
           (setq gitea-monitor--workflows (alist-get 'workflows data)))
         (gitea-monitor-refresh))))
    (pop-to-buffer buffer)
    buffer))

;;;###autoload
(defun gitea-monitor (&optional repo)
  "Monitor Gitea Actions of REPO, an \"owner/name\" string.

Interactively, ask for the repository, listing all repositories
known to the Gitea instance.  Credentials are read from the
authinfo entry whose login ends with \"^gitea-monitor\"."
  (interactive)
  (let ((conn (or (gitea-monitor--credentials)
                  (user-error
                   "No authinfo entry with a login ending in \"%s\""
                   gitea-monitor--login-suffix))))
    (if repo
        (gitea-monitor--open conn repo)
      (message "Fetching repositories from %s…"
               (gitea-monitor--conn-host conn))
      (gitea-monitor--get-paged
       conn #'gitea-monitor--api-repos-path 'data 200
       (lambda (repos err)
         (if err
             (message "gitea-monitor: %s" err)
           (let* ((sorted
                   (sort repos
                         (lambda (a b)
                           (let ((actions-a (and (alist-get 'has_actions a) t))
                                 (actions-b (and (alist-get 'has_actions b) t)))
                             (if (eq actions-a actions-b)
                                 (string< (alist-get 'full_name a)
                                          (alist-get 'full_name b))
                               actions-a)))))
                  (names (mapcar (lambda (repo) (alist-get 'full_name repo))
                                 sorted))
                  (choice (completing-read "Monitor repository: "
                                           names nil t)))
             (gitea-monitor--open conn choice))))))))

(provide 'gitea-monitor)
;;; gitea-monitor.el ends here
