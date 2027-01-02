check:
	guile --no-auto-compile -L . tests/chatgpt.scm
	guile --no-auto-compile -L . tests/reads.scm
	guile --no-auto-compile -L . tests/bounds.scm
	guile --no-auto-compile -L . tests/engine.scm
	guile --no-auto-compile -L . tests/session.scm
	guile --no-auto-compile -L . tests/reliability.scm
	python3 tests/server.py
	python3 tests/job-service.py
	guile --no-auto-compile -L . tests/run.scm
	guile --no-auto-compile -L . tests/proposal-chat.scm
	guile --no-auto-compile -L . tests/hubert.scm

.PHONY: check
