;;; (agent jobs): background jobs, each on its own copy of a project.
;;;
;;; A job is a folder in its notebook, NOTEBOOK/jobs/ID/:
;;;
;;;   job.org      the task, what done means, the budget, and its state
;;;                (#+STATE: running, done, stopped, failed or accepted)
;;;   chat.scm     its conversation
;;;   report.org   its report and what it changed, when it ends
;;;   diff.patch   the change, against the state you started it from
;;;   log          what its process wrote
;;;   results/     long results, and the output of the check
;;;
;;; A job may have a check, a command the harness runs in the copy when the
;;; model says it is done. If it fails the model gets its output and goes
;;; on, twice at most; every run is in the report.
;;;
;;; It works on a git repository of its own in ~/.cache/schemer/work/ID:
;;; the history of your branch and your current state, uncommitted and
;;; untracked files included, but not your .git/config (it may hold a
;;; password). A small folder without git is copied and becomes one. Its
;;; tools only reach that copy: read-file, edit-file, and shell in a sandbox
;;; (bubblewrap) holding the copy and the Nix or Guix store, without
;;; network, your home or ~/pass, with the variables of the project's
;;; environment when Hubert knows them. It never
;;; asks: at a limit (its budget, 100 tool calls in a row) it stops and
;;; reports. Deleting its folder, or a file named stop in it, stops it.
;;; At most three run at once, and a job cannot start another.
;;;
;;; Accepting a job turns its diff into proposals in your buffers (see
;;; job-proposals); you accept or reject each, as with the agent's edits.

(define-module (agent jobs)
  #:use-module (agent store)
  #:use-module (agent notebook)
  #:use-module (agent tools)
  #:use-module (agent loop)
  #:use-module (agent model)
  #:use-module (agent providers)
  #:use-module (agent costs)
  #:use-module (agent context)
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-11)
  #:export (agent-script max-jobs job-budget job-max-tokens job-max-calls
            in-job?
            start-job! run-job! job-running? running-jobs open-jobs all-jobs
            job-dead? settle-dead-job!
            job-outcome max-repairs test-files
            job-state job-title job-folder job-dir-of newest-done-job
            parse-diff job-proposals accept-job!
            job-owner job-register set-project-environment!
            sandbox-command job-ref*))

;; How to start the job's process: this program, run by this Guile.
(define agent-script (make-parameter #f))

(define max-jobs (make-parameter 3))
(define job-budget (make-parameter 2.0))            ; dollars
(define job-max-tokens (make-parameter 3000000))    ; input tokens, when the price is unknown
(define job-max-calls (make-parameter 100))

;; True in a job's own process: a job starts no job.
(define in-job? (make-parameter #f))

;;; job.org

(define (job-file dir) (string-append dir "/job.org"))
(define (job-ref dir key) (org-keyword (read-text (job-file dir)) key))
(define (job-state dir) (or (job-ref dir "STATE") "unknown"))
(define (job-title dir) (or (job-ref dir "TITLE") (basename dir)))
(define (job-folder dir) (job-ref dir "FOLDER"))

(define (set-job-keyword! dir key value)
  (let* ((text (read-text (job-file dir)))
         (rx (make-regexp (string-append "^#\\+" key ":.*$") regexp/newline))
         (line (string-append "#+" key ": " value)))
    (write-text! (job-file dir)
                 (if (regexp-exec rx text)
                     (regexp-substitute #f (regexp-exec rx text) 'pre line 'post)
                     ;; After the keyword lines at the top.
                     (let ((i (string-contains text "\n*")))
                       (if i
                           (string-append (substring text 0 i) "\n" line (substring text i))
                           (string-append text line "\n")))))))

(define (job-process? pid dir)
  ;; Whether PID is DIR's job: after a restart of the machine another
  ;; program may have its number.
  (let ((args (false-if-exception
               (call-with-input-file (format #f "/proc/~a/cmdline" pid) get-string-all #:encoding "UTF-8"))))
    (and (string? args) (string-contains args (basename dir)) #t)))

(define (says-running? dir)
  (and (file-exists? (job-file dir)) (string=? (job-state dir) "running")))

(define (job-running? dir)
  (and (says-running? dir)
       (let ((pid (let ((p (job-ref dir "PID"))) (and p (string->number p)))))
         (if pid
             (job-process? pid dir)
             ;; Its process is just starting, unless that was a while ago.
             (let ((st (false-if-exception (stat (job-file dir)))))
               (and st (< (- (current-time) (stat:mtime st)) 60)))))))

(define (job-dead? dir)
  "Whether job DIR's process ended without saying how."
  ;; In this order: a job that ends writes its state, then goes.
  (and (not (job-running? dir)) (says-running? dir)))

(define (all-jobs)
  "Every job folder under ~/chats, oldest first."
  (sort
   (append-map (lambda (nb)
                 (let ((jobs (string-append nb "/jobs")))
                   (map (lambda (name) (string-append jobs "/" name))
                        (or (scandir jobs (lambda (n) (and (not (member n '("." "..")))
                                                           (file-exists? (string-append jobs "/" n "/job.org")))))
                            '()))))
               (notebooks))
   (lambda (a b) (string<? (basename a) (basename b)))))

(define (running-jobs) (filter job-running? (all-jobs)))
(define (open-jobs)
  "The jobs that run, or died and nobody noticed yet."
  (filter says-running? (all-jobs)))

(define (job-dir-of path)
  "The job folder PATH is in (a folder or file under NOTEBOOK/jobs/ID), or #f."
  (let ((m (string-match "^(.*/jobs/[^/]+)(/.*)?$" path)))
    (and m (under? path (chats-folder))
         (file-exists? (job-file (match:substring m 1)))
         (match:substring m 1))))

(define (newest-done-job notebook)
  "The newest job of NOTEBOOK to take: done, or stopped with a change."
  (let ((done (filter (lambda (d) (and (under? d notebook)
                                       (or (string=? (job-state d) "done")
                                           (and (string=? (job-state d) "stopped")
                                                (not (string-null? (read-text (string-append d "/diff.patch"))))))))
                      (all-jobs))))
    (and (pair? done) (last done))))

;;; The sandbox

;; The variables ("NAME=VALUE" ...) of a project's own environment (guix
;; shell, nix develop), by notebook. Hubert sends them, for projects the
;; user allowed; loading one here would run the project's files unasked.
(define project-environments (make-hash-table))
(define (set-project-environment! notebook vars)
  (hash-set! project-environments notebook (filter string? vars)))

;; A job's variables wait beside its copy, not in ~/chats, which is kept in
;; git.
(define (environment-file work) (string-append work ".environment"))

(define (save-environment! work notebook)
  (define vars (hash-ref project-environments notebook '()))
  (unless (null? vars)
    (let ((port (open (environment-file work) (logior O_WRONLY O_CREAT O_TRUNC) #o600)))
      (set-port-encoding! port "UTF-8")
      (write vars port)
      (close-port port))))

(define (load-environment work)
  (let ((v (false-if-exception (call-with-input-file (environment-file work) read #:encoding "UTF-8"))))
    (if (list? v) v '())))

(define (split-variable s)
  (let ((i (string-index s #\=)))
    (and i (> i 0) (cons (substring s 0 i) (substring s (1+ i))))))

(define (in-store? path)
  (or (string-prefix? "/gnu/store/" path) (string-prefix? "/nix/store/" path)))

(define (source-tool-dirs)
  ;; Running from a checkout without a package wrapper. Resolve just the
  ;; runtime tools, not whole host profiles or arbitrary PATH entries.
  (let ((dirs (string-split (or (getenv "PATH") "") #\:)))
    (filter-map
     (lambda (name)
       (let* ((file (search-path dirs name))
              (real (and file (false-if-exception (canonicalize-path file)))))
         (and real (in-store? real) (dirname real))))
     '("sh" "timeout" "git" "grep" "make" "guile" "bwrap" "nix"))))

(define (sandbox-path work project-path)
  ;; Resolve approved profiles before entering bubblewrap. The profile link
  ;; itself (often under HOME) isn't mounted. Never append the host PATH.
  (define (visible-dir dir)
    (and (absolute-file-name? dir)
         (let ((real (false-if-exception (canonicalize-path dir))))
           (and real (not (string-index real #\:))
                (or (in-store? real) (string-prefix? (string-append work "/") real)
                    (string-prefix? "/usr/" real) (string=? real "/bin")
                    (string-prefix? "/run/current-system/" real))
                real))))
  (string-join
   (delete-duplicates
    (filter-map visible-dir
                (append (string-split project-path #\:)
                        (or (and=> (getenv "AGENT_JOB_PATH") parse-path)
                            (source-tool-dirs))
                        '("/usr/bin" "/bin"))))
   ":"))

(define (secret-variable? name)
  ;; The harness may have a provider's key in its environment.
  (regexp-exec secret-rx name))
(define secret-rx (make-regexp "(KEY|TOKEN|SECRET|PASSWORD|PASSPHRASE)$" regexp/icase))

(define (sandbox-command work command)
  "The command line that runs COMMAND (sh) in a sandbox holding WORK."
  (let* ((vars (filter-map split-variable (load-environment work)))
         (names (append (map car vars) (map car (filter-map split-variable (environ))))))
    (append
     (list "bwrap" "--unshare-all" "--die-with-parent" "--new-session"
           "--ro-bind-try" "/nix" "/nix" "--ro-bind-try" "/gnu/store" "/gnu/store"
           "--ro-bind" "/etc" "/etc"
           "--ro-bind-try" "/run/current-system" "/run/current-system"
           "--ro-bind-try" "/bin" "/bin" "--ro-bind-try" "/usr" "/usr"
           "--proc" "/proc" "--dev" "/dev" "--tmpfs" "/tmp"
           "--bind" work work "--chdir" work)
     (append-map (lambda (v) (list "--setenv" (car v) (cdr v))) (alist-delete "PATH" vars))
     (append-map (lambda (n) (list "--unsetenv" n))
                 (delete-duplicates (filter secret-variable? names)))
     (list "--setenv" "PATH" (sandbox-path work (or (assoc-ref vars "PATH") ""))
           "--setenv" "HOME" "/tmp")
     (append-map (lambda (n) (list "--setenv" n "/tmp")) '("TMPDIR" "TMP" "TEMP" "TEMPDIR"))
     (list "timeout" "--kill-after=5" "600" "sh" "-c" command))))

(define (run-in-sandbox work command)
  "Run COMMAND in WORK's sandbox: its output, and its exit status."
  (let* ((port (apply open-pipe* OPEN_READ "sh" "-c" "exec \"$@\" 2>&1" "sh"
                      (sandbox-command work command)))
         (out (get-string-all port))
         (status (close-pipe port)))
    (values out (or (status:exit-val status) (+ 128 (or (status:term-sig status) 0))))))

;;; Starting

(define (slug text)
  (let* ((s (string-downcase (car (string-split (string-trim-both text) #\newline))))
         (s (string-map (lambda (c) (if (or (char-alphabetic? c) (char-numeric? c)) c #\-)) s))
         (s (regexp-substitute/global #f "-+" s 'pre "-" 'post))
         (s (string-trim-both s #\-)))
    (if (> (string-length s) 30) (string-trim-right (substring s 0 30) #\-) s)))

(define (run program . args)
  ;; PROGRAM's output, or raises an error with it.
  (let* ((port (apply open-pipe* OPEN_READ "sh" "-c" "exec \"$@\" 2>&1" "sh" program args))
         (out (get-string-all port))
         (status (close-pipe port)))
    (unless (zero? (status:exit-val status))
      (tool-error "~a ~a failed: ~a" program (string-join args " ") (string-trim-both out)))
    out))

(define (git dir . args) (apply run "git" "-C" dir args))

(define (git-top dir)
  (let loop ((d dir))
    (cond ((file-exists? (string-append d "/.git")) d)
          ((string=? d "/") #f)
          (else (loop (dirname d))))))

(define (work-folder id)
  (string-append (or (getenv "XDG_CACHE_HOME") (string-append (home-folder) "/.cache"))
                 "/schemer/work/" id))

(define (count-files dir limit)
  (let ((n 0))
    (let walk ((d dir))
      (for-each (lambda (name)
                  (unless (or (member name '("." "..")) (> n limit))
                    (let* ((p (string-append d "/" name)) (st (false-if-exception (lstat p))))
                      (cond ((not st))
                            ((eq? (stat:type st) 'directory) (walk p))
                            (else (set! n (1+ n)))))))
                (or (scandir d) '())))
    n))

(define (git-files top . args)
  ;; The names git prints with -z, without its warnings.
  (let* ((port (apply open-pipe* OPEN_READ "sh" "-c" "exec \"$@\" 2>/dev/null" "sh" "git" "-C" top args))
         (out (get-string-all port))
         (status (close-pipe port)))
    (unless (eqv? 0 (status:exit-val status))
      (tool-error "git ~a failed in ~a." (string-join args " ") top))
    (filter (lambda (f) (not (string-null? f))) (string-split out #\nul))))

(define (copy-files! top files work)
  ;; FILES of TOP, by their names in it, a few hundred at a time.
  (unless (null? files)
    (let ((n (min 300 (length files))))
      (apply run "sh" "-c" "cd \"$1\" && work=$2 && shift 2 && exec cp -a --parents -t \"$work\" -- \"$@\"" "sh"
             top work (list-head files n))
      (copy-files! top (list-tail files n) work))))

(define (ignore-rules top)
  ;; What git ignores in TOP besides its .gitignore files: the copy cannot
  ;; see the user's own settings.
  (let ((file (lambda args
                (let ((f (false-if-exception (string-trim-both (apply git top args)))))
                  (cond ((or (not f) (string-null? f)) "")
                        ((absolute-file-name? f) (read-text f))
                        (else (read-text (string-append top "/" f))))))))
    (string-append
     (let ((own (file "config" "--path" "core.excludesFile")))
       (if (string-null? own)
           (read-text (string-append (or (getenv "XDG_CONFIG_HOME") (string-append (home-folder) "/.config"))
                                     "/git/ignore"))
           own))
     "\n"
     (file "rev-parse" "--git-path" "info/exclude"))))

(define (clone-project! top work)
  ;; A repository that needs nothing outside itself: the history of TOP's
  ;; branch, fetched as from another machine (so no config, hooks, stashes
  ;; or other branches come along), then TOP's files as they are now.
  (run "git" "clone" "-q" "--no-local" "--no-checkout" "--single-branch" "--template=" "--" top work)
  (git work "remote" "remove" "origin")
  (when (false-if-exception (git work "rev-parse" "--verify" "HEAD"))
    (git work "read-tree" "HEAD"))
  (write-text! (string-append work "/.git/info/exclude") (ignore-rules top))
  (let ((kinds (map (lambda (f)
                      (let ((st (false-if-exception (lstat (string-append top "/" f)))))
                        (cons f (and st (stat:type st)))))
                    (delete-duplicates
                     (git-files top "ls-files" "--cached" "--others" "--exclude-standard" "-z")))))
    (copy-files! top (filter-map (lambda (k) (and (memq (cdr k) '(regular symlink)) (car k))) kinds) work)
    ;; A submodule stays an empty folder.
    (for-each (lambda (k) (when (eq? (cdr k) 'directory) (mkdir-p (string-append work "/" (string-trim-right (car k) #\/)))))
              kinds)))

(define (make-copy! folder work)
  "A copy of FOLDER in WORK, as you have it now, and the commit it starts
from (its baseline)."
  (mkdir-p (dirname work))
  (let ((top (git-top folder)))
    (if top
        (clone-project! top work)
        (begin
          (when (> (count-files folder 2000) 2000)
            (tool-error "~a has no git and over 2000 files; a job needs a copy of it." folder))
          (run "cp" "-a" folder work)
          (git work "init" "-q" "--template=")))
    ;; The job may commit too.
    (git work "config" "user.name" "Schemer")
    (git work "config" "user.email" "schemer@localhost")
    (git work "config" "commit.gpgSign" "false")
    (git work "add" "-A")
    (git work "commit" "-q" "--no-verify" "--allow-empty" "-m" "The state the job started from")
    (string-trim-both (git work "rev-parse" "HEAD"))))

(define (check-job-limit!)
  (when (>= (length (running-jobs)) (max-jobs))
    (tool-error "~a jobs are running, the most at once; wait for one to finish." (max-jobs))))

;; A second client can finish its copy while we prepare ours. Serialize
;; only the final count and publication, never the copy or worker.
(define (publish-job! dir text)
  (mkdir-p (chats-folder))
  (let ((port (open (chats-folder) (logior O_RDONLY O_DIRECTORY O_CLOEXEC))))
    (dynamic-wind
      (const #t)
      (lambda ()
        (unless (try-file-lock port LOCK_EX 200)
          (tool-error "Another session is still registering a job."))
        (check-job-limit!)
        (write-text! (job-file dir) text))
      (lambda () (close-port port)))))

(define* (start-job! notebook task #:key (done-when "") (check "") (budget (job-budget))
                     owner (register! (const #t)))
  "Start a job on TASK for NOTEBOOK's project; returns its folder. CHECK is
a command the harness runs in the copy when the job is done, or empty."
  (when (in-job?) (tool-error "A job cannot start another job."))
  (when (string-index (string-trim-both check) #\newline)
    (tool-error "The check must be one line."))
  (check-job-limit!)
  (let* ((folder (notebook-project notebook))
         (id (string-append (strftime "%Y%m%d-%H%M%S" (localtime (current-time))) "-" (slug task)
                            (format #f "-~a-~a" (getpid) (get-internal-real-time))))
         (dir (string-append notebook "/jobs/" id))
         (work (work-folder id))
         (base #f))
    (when (or (file-exists? work) (file-exists? dir))
      (tool-error "A job already owns this path: ~a" id))
    (catch #t
      (lambda ()
        (set! base (make-copy! folder work))
        (save-environment! work notebook)
        (publish-job! dir
                 (string-append
                  "#+TITLE: " (car (string-split (string-trim-both task) #\newline)) "\n"
                  "#+STATE: running\n"
                  (if owner (string-append "#+SESSION: " owner "\n") "")
                  "#+FOLDER: " folder "\n"
                  "#+WORK: " work "\n"
                  "#+BASE: " base "\n"
                  (format #f "#+BUDGET: ~,2f\n" budget)
                  "#+STARTED: " (org-time) "\n"
                  ;; Always there: a line "Check: ..." of the task is not it.
                  "#+CHECK: " (string-trim-both check) "\n"
                  "* Task\n" (string-trim-both task) "\n"
                  "* Done when\n" (if (string-null? (string-trim-both done-when)) "The task is done." done-when) "\n")))
      (lambda (key . args)
        ;; Only this attempt's unpublished copy is disposable.
        (false-if-exception (run "rm" "-rf" work (environment-file work)))
        (apply throw key args)))
    (register! dir)
    (spawn-job! dir owner)
    dir))

;; Bound only by the interactive server. Workers get neither capability.
(define job-owner (make-parameter #f))
(define job-register (make-parameter (const #t)))

(define* (spawn-job! dir #:optional detached?)
  ;; Its own process, so it goes on when the harness restarts.
  (let* ((port (open-pipe* OPEN_READ "sh" "-c"
                           (string-append (if detached? "SCHEMER_DETACH=1 " "")
                             "\"$0\" --no-auto-compile -e main -s \"$1\" --job \"$2\" </dev/null >\"$2/log\" 2>&1 & echo $!")
                           (readlink "/proc/self/exe")
                           (or (agent-script) (error "agent-script is not set"))
                           dir))
         (pid (string-trim-both (get-string-all port))))
    (close-pipe port)
    (set-job-keyword! dir "PID" pid)))

;;; The job's tools: the copy only

(define current-work (make-parameter #f))

(define (work-path path)
  ;; These tools run outside the sandbox, so PATH must really be in the
  ;; copy: links followed, and no .. after a folder that does not exist.
  (let* ((work (current-work))
         (p (cond ((absolute-file-name? path) path)
                  (else (string-append work "/" path))))
         (real (resolve-path p)))
    (unless (and real (under? real (canonicalize-path work)))
      (tool-error "~a is outside the copy you work on (~a)." path work))
    real))

(define (saved-result path)
  ;; PATH when it is a long result this job's chat saved, else #f.
  (let ((real (false-if-exception (canonicalize-path path)))
        (results (and (current-notebook)
                      (false-if-exception (canonicalize-path (string-append (current-notebook) "/results"))))))
    (and real results (under? real results) real)))

(define (job-tool-args args name)
  (let ((v (assoc-ref args name)))
    (if (or (not v) (eq? v 'null)) #f v)))

(define (define-job-tools!)
  (define-tool "read-file"
    "Read a text file of the copy you work on. PATH is relative to it (or absolute inside it). OFFSET (first line from 1, or -N for the last N lines) and LIMIT (number of lines) read part of a long file; a page that is not the whole file ends with a line that says how to read on."
    '((type . "object")
      (properties . ((path . ((type . "string"))) (offset . ((type . "integer"))) (limit . ((type . "integer")))))
      (required . #("path")))
    (lambda (args)
      (let* ((path (or (job-tool-args args "path") (tool-error "path is missing")))
             (p (or (saved-result path) (work-path path))))
        (unless (file-exists? p) (tool-error "~a does not exist." p))
        (page-file p (integer-argument args "offset") (integer-argument args "limit")))))
  (define-tool "edit-file"
    "Change a file of the copy: OLD must occur exactly once and is replaced with NEW. An empty OLD writes a new file."
    '((type . "object")
      (properties . ((path . ((type . "string"))) (old . ((type . "string"))) (new . ((type . "string")))))
      (required . #("path" "old" "new")))
    (lambda (args)
      (let* ((p (work-path (or (job-tool-args args "path") (tool-error "path is missing"))))
             (old (or (job-tool-args args "old") ""))
             (new (or (job-tool-args args "new") ""))
             (text (read-text p)))
        (write-text!
         p
         (cond ((string-null? old)
                (unless (string-null? text) (tool-error "~a is not empty; give the text to replace." p))
                new)
               (else
                (let ((i (string-contains text old)))
                  (cond ((not i) (tool-error "old is not in ~a." p))
                        ((string-contains text old (1+ i)) (tool-error "old occurs more than once in ~a." p))
                        (else (string-append (substring text 0 i) new
                                             (substring text (+ i (string-length old))))))))))
        (format #f "Changed ~a." p))))
  (define-tool "shell"
    "Run COMMAND with sh in a sandbox that holds only the copy (the current folder, a git repository) and the Nix or Guix store: no network, no home folder. The project's own tools are on PATH when the user's editor has loaded them; else nix develop -c works for a project with a flake whose tools are in the store. At most 10 minutes."
    '((type . "object")
      (properties . ((command . ((type . "string")))))
      (required . #("command")))
    (lambda (args)
      (let-values (((out code) (run-in-sandbox (current-work)
                                               (or (job-tool-args args "command") (tool-error "command is missing")))))
        (string-append out (if (zero? code) "" (format #f "\n[exit status ~a]" code)))))))

;;; Running, in the job's own process

(define job-instructions
  "You are a background job. You work alone on a copy of the user's project (a git repository of its own, with their current state); nobody answers questions while you work, and nothing you do there touches their files. Do the task with read-file, edit-file and shell, and check your work (run the tests). When it is done, or you cannot go on, answer with a short report: what you changed, how you checked it, what is left. The user gets the report and the diff and decides what to take.")

(define (spent messages)
  ;; (dollars . input-tokens) of MESSAGES.
  (cons (messages-cost messages)
        (fold (lambda (m n) (+ n (or (and (eq? (car m) 'assistant) (assq-ref (cdr m) 'usage)
                                          (assq-ref (assq-ref (cdr m) 'usage) 'input))
                                     0)))
              0 messages)))

;;; The check: a command the harness runs itself when the model says it is
;;; done, so the report does not rest on the model's word.

;; How often a job may go on after a failed check.
(define max-repairs (make-parameter 2))

(define (job-check dir)
  "The check command of job DIR, or #f."
  (let ((c (job-ref dir "CHECK")))
    (and c (not (string-null? c)) c)))

(define (check-passed? c) (eqv? 0 (cadr c)))

(define (run-check! dir work check n)
  ;; (output status file) of the N-th run; its whole output is saved. The
  ;; copy is then as it was before (job-diff has put it into git's index):
  ;; what a check writes is not the job's change.
  (let-values (((out code) (run-in-sandbox work check)))
    (run-in-sandbox work "git checkout -q -- . ; git clean -fdq")
    (list out code (save-result dir (format #f "check-~a" n) out))))

(define (last-part text most)
  ;; The end of TEXT, where checks say what failed, from a line's start.
  (if (<= (string-length text) most)
      text
      (let* ((end (string-take-right text most))
             (i (string-index end #\newline)))
        (string-append "[...]\n" (if i (substring end (1+ i)) end)))))

(define (check-message check c)
  (format #f "[From the harness, not the user] The check failed: ~a\nExit status ~a. The end of its output (all of it is in ~a):\n~a\n\nFix the cause, not the check, then report again."
          check (cadr c) (caddr c) (last-part (car c) 6000)))

(define (example text)
  ;; TEXT as an Org example block; its lines cannot end the block.
  (string-append "#+begin_example\n"
                 (string-join (map (lambda (l) (if (string-match "^,*(\\*|#\\+)" l) (string-append "," l) l))
                                   (string-split (string-trim-right text) #\newline))
                              "\n")
                 "\n#+end_example\n"))

(define (check-result checks)
  (cond ((null? checks) "not run")
        ((check-passed? (last checks)) "passed")
        (else (format #f "failed, exit status ~a" (cadr (last checks))))))

(define (check-section check checks)
  ;; The report's part on the check; CHECKS are its runs, oldest first.
  (string-append
   "* Check\n: " check "\n"
   (cond
    ((null? checks) "Not run: the job did not get done.\n")
    (else
     (string-append
      (string-concatenate
       (map (lambda (c n)
              (format #f "- Run ~a: ~a (exit status ~a), [[file:results/check-~a.txt][output]]\n"
                      n (if (check-passed? c) "passed" "failed") (cadr c) n))
            checks (iota (length checks) 1)))
      (if (string-null? (string-trim-both (car (last checks))))
          "It printed nothing.\n"
          (example (last-part (car (last checks)) 3000))))))))

(define test-rx (make-regexp "(^|[/._-])(tests?|specs?|__tests__)([/._-]|$)|(Tests?|Spec)\\.[A-Za-z]+$"))

(define (test-files diff)
  "The files in DIFF that look like tests, by their names."
  (filter (lambda (f) (regexp-exec test-rx f))
          (delete-duplicates (filter string? (map car (parse-diff diff))))))

(define (job-outcome dir)
  "The state of job DIR in words, with its check's result."
  (string-append (job-state dir)
                 (if (and (job-check dir) (member (job-state dir) '("done" "stopped" "failed")))
                     (string-append ", check " (or (job-ref dir "CHECKED") "not run"))
                     "")))

(define (run-job! dir)
  "Do the job in DIR (in its own process); write its report and diff."
  (let* ((notebook (dirname (dirname dir)))
         (work (job-ref dir "WORK"))
         (base (job-ref dir "BASE"))
         (budget (or (let ((b (job-ref dir "BUDGET"))) (and b (string->number b))) (job-budget)))
         (check (job-check dir))
         (text (read-text (job-file dir)))
         (task (let ((i (string-contains text "* Task\n"))) (if i (substring text (+ i 7)) text)))
         (stop? (lambda () (or (not (file-exists? (job-file dir)))
                               (file-exists? (string-append dir "/stop")))))
         (state "done")
         (report "")
         (checks '())                   ; newest first
         (checked-diff #f))             ; the change as it was checked
    (parameterize ((in-job? #t)
                   (current-work work)
                   (max-tool-calls (job-max-calls)))
      (define-job-tools!)
      (parameterize ((current-tools '("read-file" "edit-file" "shell")))
        (catch #t
          (lambda ()
            (let* ((model (model-for-name (notebook-model-name notebook)))
                   (chat (open-chat model #:file (string-append dir "/chat.scm"))))
              (when (null? (chat-messages chat))
                (append-message! (chat-file chat)
                                 `(brief (text . ,(string-append job-instructions "\n\n"
                                                                 (brief-snapshot notebook)))))
                (set! chat (open-chat model #:file (chat-file chat)))
                (add-user-message! chat (string-append
                                         task "\nThe copy you work on: " work
                                         (if check
                                             (string-append "\nWhen you report, the harness runs this check in the copy: " check)
                                             ""))
                                   #:context (message-context #:folder work)))
              (let ((over? (lambda ()
                             (let ((s (spent (chat-messages chat))))
                               (if (messages-cost-known? (chat-messages chat))
                                   (> (car s) budget)
                                   (> (cdr s) (job-max-tokens)))))))
                (let work-on ()
                  (set! checked-diff #f)
                  (let ((r (run-turn chat #:effort (notebook-effort notebook)
                                     #:stopped? (lambda () (or (stop?) (over?)))
                                     #:confirm (const #f))))
                    (set! report (or (and (string? r) r)
                                     (let ((m (find (lambda (m) (and (eq? (car m) 'assistant)
                                                                     (let ((t (assq-ref (cdr m) 'text)))
                                                                       (and t (not (string-null? t))))))
                                                    (reverse (chat-messages chat)))))
                                       (if m (assq-ref (cdr m) 'text) ""))))
                    (set! state (if (or (stop?) (over?) (not (string? r))) "stopped" "done"))
                    (when (and check (string? r) (not (stop?)))
                      (set! checked-diff (job-diff work base))
                      (set! checks (cons (run-check! dir work check (1+ (length checks))) checks))
                      (unless (or (check-passed? (car checks))
                                  (>= (length checks) (1+ (max-repairs)))
                                  (stop?) (over?))
                        (add-user-message! chat (check-message check (car checks))
                                           #:context (message-context #:folder work))
                        (work-on)))))
                (when (over?)
                  (set! report (string-append report "\n\n[Stopped: the job reached its budget.]"))))))
          (lambda (key . args)
            (set! state "failed")
            (set! report (string-append
                          (format #f "The job failed: ~a"
                                  (if (and (pair? args) (model-error? (car args)))
                                      (model-error-message (car args))
                                      (cons key args)))
                          (if (string-null? report) "" (string-append "\n\nIts report before that:\n" report))))))))
    (finish-job! dir work base state report #:checks (reverse checks) #:made checked-diff)))

(define (job-diff work base)
  "What changed in WORK since BASE: (diff . stat), or #f. In the sandbox:
the job could write its copy's .git/config, which names programs git runs."
  (define (diff . options)
    (let-values (((out code)
                  (run-in-sandbox work (string-append "git diff --cached --no-renames --no-color --no-ext-diff"
                                                      " --no-textconv --src-prefix=a/ --dst-prefix=b/ "
                                                      (string-join options " ") " " base " 2>/dev/null"))))
      (and (eqv? code 0) out)))
  (and work base (file-exists? work)
       ;; A job that was killed may have left git's lock.
       (let-values (((out code) (run-in-sandbox work "rm -f .git/index.lock; git config core.quotePath false; git add -A")))
         (and (eqv? code 0)
              (let ((text (diff)))
                (and text (cons text (or (diff "--stat") ""))))))))

(define* (finish-job! dir work base state report #:key (checks '()) made)
  "Write the report and the diff (MADE, when it is already made), then the
state; the copy goes."
  (let* ((made (or made (job-diff work base)))
         (check (and (file-exists? (job-file dir)) (job-check dir)))
         (tests (if made (test-files (car made)) '()))
         (diff (if made (car made) ""))
         (stat (if made (cdr made) "")))
    (when (file-exists? (job-file dir))
      (when made (write-text! (string-append dir "/diff.patch") diff))
      (write-text! (string-append dir "/report.org")
                   (string-append "#+TITLE: Report: " (job-title dir) "\n"
                                  "* Report\n" (string-trim-both report) "\n"
                                  (if check (check-section check checks) "")
                                  "* Changes\n"
                                  (if (null? tests) ""
                                      (string-append "It changes tests: " (string-join tests ", ")
                                                     ". A check proves less then; look at these first.\n"))
                                  (cond
                                   ((not made)
                                    (format #f "The diff could not be made~a.\n"
                                            (if (and work (file-exists? work))
                                                (string-append "; the copy is still in " work) "")))
                                   ((string-null? diff) "None.\n")
                                   (else (string-append "[[file:diff.patch]]\n" stat)))))
      (when check (set-job-keyword! dir "CHECKED" (check-result checks)))
      (when (pair? checks)
        (set-job-keyword! dir "CHECK_EXIT" (format #f "~a" (cadr (last checks)))))
      (set-job-keyword! dir "ENDED" (org-time))
      ;; Last: who waits for the job reads the rest once this is there.
      (set-job-keyword! dir "STATE" state))
    ;; The copy goes when its diff is made, or when you deleted the job.
    (when (and work (or made (not (file-exists? (job-file dir)))))
      (false-if-exception (run "rm" "-rf" work (environment-file work))))
    (commit-chats! (string-append "job " (basename dir) ": " state))))

;; A crashed job can leave a multi-megabyte log or a single unbroken
;; diagnostic. Read only the suffix, allowing four UTF-8 bytes per character.
(define (job-log-tail file)
  (or (false-if-exception
       (and (eq? 'regular (stat:type (stat file)))
            (call-with-input-file file
              (lambda (port)
                (set-port-conversion-strategy! port 'substitute)
                (seek port (max 0 (- (stat:size (stat port)) 4096)) SEEK_SET)
                (let ((text (get-string-n port 4096)))
                  (and (string? text) (last-part (string-trim-both text) 1000))))
              #:encoding "UTF-8")))
      ""))

(define (settle-dead-job! dir)
  "Job DIR died (a crash, the machine went off): it failed, and what it
had changed until then is its diff. It does not start again by itself."
  (when (job-dead? dir)
    ;; First, so that a second harness leaves it alone.
    (set-job-keyword! dir "STATE" "failed")
    (let* ((said (find (lambda (m) (and (eq? (car m) 'assistant)
                                        (let ((t (assq-ref (cdr m) 'text))) (and t (not (string-null? t))))))
                       (reverse (load-messages (string-append dir "/chat.scm")))))
           (log (job-log-tail (string-append dir "/log"))))
      (finish-job! dir (job-ref dir "WORK") (job-ref dir "BASE") "failed"
                   (string-append
                    "The job's process ended before it was done. What it had changed until then is in the diff."
                    (if said (string-append "\n\nThe last it said:\n" (assq-ref (cdr said) 'text)) "")
                    (if (string-null? log) "" (string-append "\n\nThe end of its log:\n" (example log))))))))

(define (job-ref* dir key)
  (or (false-if-exception (job-ref dir key)) "/"))

;;; Accepting: the diff as proposals

(define hunk-rx (make-regexp "^@@ -[0-9]+(,[0-9]+)? \\+[0-9]+(,[0-9]+)? @@"))

(define (parse-diff text)
  "The changes in unified diff TEXT: a list of (path old new) for each
hunk (OLD empty for a new file), and (path deleted) or (path binary)
for what cannot be a proposal."
  (let ((acc '())
        (path #f)
        (skip? #f)                      ; a deleted or binary file
        (hunk #f))                      ; #(old-lines new-lines last-side nl-old nl-new)
    (define (close!)
      (when hunk
        (let ((join (lambda (lines nl?)
                      (let ((t (string-join (reverse lines) "\n")))
                        (if (and nl? (pair? lines)) (string-append t "\n") t)))))
          (set! acc (cons (list path (join (vector-ref hunk 0) (vector-ref hunk 3))
                                (join (vector-ref hunk 1) (vector-ref hunk 4)))
                          acc)))
        (set! hunk #f)))
    (define (add! side line)
      (when (memq side '(old both)) (vector-set! hunk 0 (cons line (vector-ref hunk 0))))
      (when (memq side '(new both)) (vector-set! hunk 1 (cons line (vector-ref hunk 1))))
      (vector-set! hunk 2 side))
    (for-each
     (lambda (l)
       (cond
        ((string-prefix? "diff --git " l)
         (close!)
         (let ((m (string-match "^diff --git a/(.*) b/(.*)$" l)))
           (set! path (and m (match:substring m 2)))
           (set! skip? #f)))
        ((string-prefix? "deleted file mode" l)
         (set! skip? #t) (set! acc (cons (list path 'deleted) acc)))
        ((string-prefix? "Binary files" l)
         (set! skip? #t) (set! acc (cons (list path 'binary) acc)))
        (skip? #f)
        ((regexp-exec hunk-rx l)
         (close!)
         (set! hunk (vector '() '() 'both #t #t)))
        ((not hunk) #f)
        ((string-prefix? "\\" l)
         ;; "\ No newline at end of file", for the line before it.
         (let ((side (vector-ref hunk 2)))
           (when (memq side '(old both)) (vector-set! hunk 3 #f))
           (when (memq side '(new both)) (vector-set! hunk 4 #f))))
        ((string-prefix? " " l) (add! 'both (substring l 1)))
        ((string-prefix? "-" l) (add! 'old (substring l 1)))
        ((string-prefix? "+" l) (add! 'new (substring l 1)))
        ((string-null? l) #f)
        (else (close!))))
     (string-split text #\newline))
    (close!)
    (reverse acc)))

(define (job-proposals dir)
  "What accepting job DIR proposes: ((path old new) ...) with absolute
paths, and the changes that cannot be proposals, as text."
  (when (says-running? dir)
    (tool-error "the job ~a is still running" (job-title dir)))
  (let* ((folder (job-folder dir))
         ;; The diff comes from where the job ran its own programs: a file
         ;; it names must still be in the project.
         (real-folder (or (resolve-path folder) folder))
         (outside? (lambda (path)
                     (let ((real (and (string? path) (not (absolute-file-name? path))
                                      (resolve-path (string-append folder "/" path)))))
                       (not (and real (under? real real-folder))))))
         (changes (parse-diff (read-text (string-append dir "/diff.patch")))))
    (values
     (filter-map (match-lambda
                   (((? outside?) . _) #f)
                   ((path (? string? old) new) (list (string-append folder "/" path) old new))
                   (_ #f))
                 changes)
     (append
      ;; What to know before taking it.
      (let ((outcome (job-outcome dir)))
        (if (or (member (job-state dir) '("stopped" "failed")) (string-contains outcome "check failed"))
            (list (string-append "careful, this job is not finished work: " outcome))
            '()))
      (filter-map (match-lambda
                    (((? outside? path) . _) (format #f "left out ~a: it is not in ~a" path folder))
                    ((path 'deleted) (format #f "delete ~a by hand" path))
                    ((path 'binary) (format #f "~a is binary; take it from the diff by hand" path))
                    (_ #f))
                  changes)))))

(define (accept-job! dir failures)
  "Note that job DIR was taken: its state, and one line in the brief."
  (let* ((notebook (dirname (dirname dir)))
         (line (format #f "- Job ~a: ~a (taken~a)" (strftime "%Y-%m-%d" (localtime (current-time)))
                       (job-title dir)
                       (if (null? failures) "" (format #f "; ~a changes did not fit" (length failures)))))
         (brief (brief-text notebook)))
    (set-job-keyword! dir "STATE" "accepted")
    (unless (string-null? (string-trim-both brief))
      (let* ((i (string-contains brief "\n* State\n"))
             (j (and i (string-contains brief "\n*" (+ i 9))))
             (new (cond (j (string-append (substring brief 0 j) "\n" line (substring brief j)))
                        (else (string-append (string-trim-right brief) "\n" line "\n")))))
        (when (<= (length (string-split (string-trim-right new) #\newline)) (brief-max-lines))
          (write-text! (brief-file notebook) new))))
    (commit-chats! (string-append "job " (basename dir) ": accepted"))))

;;; The tool that starts a job (in chats, not in jobs)

(define-tool "start-job"
  "Start a background job: it works alone on TASK on a copy of this project (your chat goes on), then reports back with a diff the user accepts or not. DONE_WHEN says how to know it is finished, e.g. \"all picker tests pass\". CHECK is a shell command of one line that proves it, e.g. \"make check\", if the project has one: it runs in the copy when the job is finished, and its result goes into the report. At most three run at once."
  '((type . "object")
    (properties . ((task . ((type . "string"))) (done_when . ((type . "string"))) (check . ((type . "string")))))
    (required . #("task" "done_when")))
  (lambda (args)
    (let ((dir (start-job! (or (current-notebook) (tool-error "no notebook"))
                           (or (job-tool-args args "task") (tool-error "task is missing"))
                           #:owner (job-owner) #:register! (job-register)
                           #:done-when (or (job-tool-args args "done_when") "")
                           #:check (or (job-tool-args args "check") ""))))
      (format #f "Started the job ~a; it reports when it is done." (basename dir))))
  #:keep? #t)
