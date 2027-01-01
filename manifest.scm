;;; Run "dev make check" from the checkout. The import fixtures need
;;; the sqlite3 executable, and the job tests use real bubblewrap.
(use-modules (gnu packages) (guix packages) (guix profiles))

(let ((guile (specification->package "guile")))
  (unless (string=? (package-version guile) "3.0.11")
    (error "Schemer needs Guile 3.0.11" (package-version guile)))
  (specifications->manifest
   '("guile" "guile-json" "guile-gnutls" "guile-gcrypt"
     "bash" "coreutils" "grep" "make" "git-minimal" "sqlite" "bubblewrap" "python")))
