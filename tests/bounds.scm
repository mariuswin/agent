;;; What a job and a chat can reach: guile -L . tests/bounds.scm
;;;
;;; A job's file tools run outside its sandbox, so its copy is the limit
;;; they must keep themselves; and a chat that is not private sees nothing
;;; of a private project.

(use-modules (srfi srfi-64) (srfi srfi-1) (srfi srfi-11) (ice-9 textual-ports)
             (agent store) (agent tools) (agent notebook) (agent jobs))

(define tmp (string-append (or (getenv "TMPDIR") "/tmp") "/schemer-bounds-" (number->string (getpid))))
(define home (string-append tmp "/home"))
(define work (string-append home "/.cache/schemer/work/job"))
(define (write-file path text)
  (mkdir-p (dirname path))
  (call-with-output-file path (lambda (p) (display text p))))
(define (text-of path) (and (file-exists? path) (call-with-input-file path get-string-all)))
(setenv "HOME" home)
(for-each unsetenv '("AGENT_CHATS" "AGENT_PRIVATE"))
(mkdir-p work)

(test-begin "bounds")

(test-group "standalone reads respect Hubert's defaults"
  (for-each (lambda (name) (test-assert name (blocked-path? (string-append home "/" name))))
            '("pass/bank" ".passage/identities" ".ssh/config" ".gnupg/key" ".schemer/auth" "history.scm"))
  (mkdir-p (string-append home "/.ssh"))
  (symlink (string-append home "/.ssh") (string-append home "/alias"))
  (test-assert "also behind a link" (blocked-path? (string-append home "/alias/config")))
  (test-assert "similarly named folders are available" (not (blocked-path? (string-append home "/passage")))))

(test-group "a job's file tools stay in its copy"
  ((@@ (agent jobs) define-job-tools!))
  (define (edit path old new)
    (parameterize (((@@ (agent jobs) current-work) work))
      (car (call-tool "edit-file" (format #f "{\"path\": ~s, \"old\": ~s, \"new\": ~s}" path old new)))))
  (test-eq "a new file in new folders" 'ok (edit "src/new/a.txt" "" "one\n"))
  (test-equal "is written" "one\n" (text-of (string-append work "/src/new/a.txt")))
  (test-eq "and changed" 'ok (edit "./src/new/../new/a.txt" "one" "two"))
  (test-equal "through . and .. that exist" "two\n" (text-of (string-append work "/src/new/a.txt")))
  (write-file (string-append home "/.bashrc") "yours\n")
  (test-eq "not above it" 'error (edit "../../../../.bashrc" "yours" "mine"))
  (test-eq "nor through a folder that does not exist" 'error (edit "no/../../../../../.bashrc" "" "mine\n"))
  (test-assert "which is not made" (not (file-exists? (string-append work "/no"))))
  (symlink (string-append home "/.bash_login") (string-append work "/nowhere"))
  (test-eq "nor through a link to a file that does not exist" 'error (edit "nowhere" "" "mine\n"))
  (test-assert "which is not made either" (not (file-exists? (string-append home "/.bash_login"))))
  (symlink (string-append home "/.bashrc") (string-append work "/b.txt.tmp"))
  (test-eq "a link where the temporary file goes" 'ok (edit "b.txt" "" "mine\n"))
  (test-equal "is not followed" "yours\n" (text-of (string-append home "/.bashrc")))
  (test-equal "the link is still there" (string-append home "/.bashrc")
    (readlink (string-append work "/b.txt.tmp")))
  (write-file (string-append work "/run.sh") "#!/bin/sh\necho one\n")
  (chmod (string-append work "/run.sh") #o755)
  (edit "run.sh" "one" "two")
  (test-equal "a script stays one" #o755 (logand #o777 (stat:perms (stat (string-append work "/run.sh"))))))

(test-group "a job's diff stays in the project"
  (define dir (string-append home "/chats/code/demo/jobs/1"))
  (mkdir-p (string-append home "/code/demo"))
  (symlink home (string-append home "/code/demo/up"))
  (write-file (string-append dir "/job.org")
              (string-append "#+TITLE: t\n#+STATE: done\n#+FOLDER: " home "/code/demo\n#+CHECK: \n* Task\nt\n"))
  (write-file (string-append dir "/diff.patch")
              (string-concatenate
               (map (lambda (path)
                      (string-append "diff --git a/" path " b/" path "\nnew file mode 100644\n--- /dev/null\n+++ b/"
                                     path "\n@@ -0,0 +1 @@\n+x\n"))
                    '("ok.txt" "../../.bashrc" "up/.profile" "/etc/x"))))
  (let-values (((proposals notes) (job-proposals dir)))
    (test-equal "only files of it are proposed" (list (string-append home "/code/demo/ok.txt")) (map car proposals))
    (test-equal "the others are told" 3 (count (lambda (n) (string-prefix? "left out" n)) notes))))

(test-group "a brief that says #+PRIVATE: t"
  (write-file (string-append home "/code/therapy/src/notes.txt") "private\n")
  (write-file (string-append home "/code/alpha/a.txt") "public\n")
  (write-file (string-append home "/chats/code/therapy/brief.org") "#+TITLE: T\n#+PRIVATE: t\n")
  (write-file (string-append home "/chats/code/alpha/brief.org") "#+TITLE: A\n")
  (define (read-from notebook path)
    (parameterize ((current-notebook (string-append home "/chats/code/" notebook)))
      (car (call-tool "read_file" (format #f "{\"path\": ~s}" path)))))
  (test-eq "keeps its project out of other chats" 'error (read-from "alpha" "~/code/therapy/src/notes.txt"))
  (test-eq "not out of its own" 'ok (read-from "therapy" "~/code/therapy/src/notes.txt"))
  (test-eq "and nothing else" 'ok (read-from "alpha" "~/code/alpha/a.txt")))

(define failed (test-runner-fail-count (test-runner-current)))
(test-end "bounds")
(system* "rm" "-rf" tmp)
(exit (zero? failed))
