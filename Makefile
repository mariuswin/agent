check:
	guile --no-auto-compile -L . tests/chatgpt.scm
	guile --no-auto-compile -L . tests/reads.scm
	guile --no-auto-compile -L . tests/pi.scm
	guile --no-auto-compile -L . tests/pi-session.scm
	guile --no-auto-compile -L . tests/reliability.scm
	python3 tests/pi-serve.py
	python3 tests/pi-service.py
	guile --no-auto-compile -L . tests/run.scm
	guile --no-auto-compile -L . tests/proposal-chat.scm
	guile --no-auto-compile -L . tests/hubert.scm

.PHONY: check
