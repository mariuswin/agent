# Background jobs

A job works alone on one task while you go on: ask the agent (it has
`start-job`) or run `agent-start-job` with the task and what done means.

- **It starts from the brief and the task,** not from your chat, on the
  folder's model (the trusted one in a private folder).
- **It gets its own copy:** a git worktree made from your current state,
  uncommitted and untracked files included, in
  `~/.cache/schemer/work/ID` (a plain copy for a folder without git and
  under 2,000 files). Its tools are `read-file`, `edit-file` and `shell`,
  all inside the copy; `shell` runs in bubblewrap with the copy and the
  Nix store only: no network, no home folder, no `~/pass`, ten minutes
  at most.
- **It never asks.** At its budget ($2, or 3 million input tokens where
  the price is unknown) or after 100 tool calls in a row it stops and
  reports.
- **It is a folder,** `NOTEBOOK/jobs/ID/`: `job.org` (task, state),
  `chat.scm`, `report.org`, `diff.patch`, `log`. Delete the folder (or put
  a file `stop` in it) to stop the job. `(q 'job (field 'state "done"))`
  lists jobs. It runs as its own process, so it goes on when the harness
  restarts; the status line counts running jobs and a message says when
  one ends.
- **Taking it:** `agent-accept-job` in its folder (or anywhere in the
  project, for the newest) turns the diff into proposals in your buffers,
  which you accept or reject one by one. A change whose text you changed
  meanwhile does not fit and is named; deleted and binary files are left
  to you. Edit `diff.patch` first to take less. One line goes into the
  brief.
- **Limits:** three jobs at once; a job cannot start another.
