check:
	guile --no-auto-compile -L . tests/chatgpt.scm
	guile --no-auto-compile -L . tests/run.scm
	guile --no-auto-compile -L . tests/hubert.scm

.PHONY: check
