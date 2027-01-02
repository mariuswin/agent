# Background jobs

A job works alone on one task while you go on: ask the agent (it has
`start-job`) or run `agent-start-job` with the task, what done means and a
check (or none).

- **It starts from the brief and the task,** not from your chat, on the
  folder's model (the trusted one in a private folder).
- **It gets its own copy:** a git repository in `~/.cache/schemer/work/ID`
  with the history of your branch and your current state, uncommitted and
  untracked files included. It needs nothing outside itself, so git and
  checks work in it; your `.git/config`, stashes and other branches are not
  in it. It takes the space of a fresh clone until the job ends. (A folder
  without git and under 2,000 files is copied.)
- **Its tools** are `read-file`, `edit-file` and `shell`, all inside the
  copy; `shell` runs in bubblewrap with the copy and the Nix or Guix store
  only: no network, no home folder, no `~/pass`, no API keys, ten minutes at
  most.
- **The project's own programs** (its `manifest.scm`, `guix.scm` or
  `flake.nix`) are there when Hubert has loaded them for you, which it does
  only after you allowed it. In a flake project `nix develop -c` works too,
  if its tools are in the store already. `guix shell` does not: the sandbox
  does not reach the Guix daemon.
- **The shell and final check use the same `PATH`.** The job saves the
  approved environment at start. Profile links are resolved before entering
  the sandbox; project tools precede the packaged tools. The Nix wrapper and
  development shell set `AGENT_JOB_PATH` to the latter, including GNU Make.
  Other packagers should set it to the bin directories of their runtime
  inputs (see `jobTools` in `flake.nix`), not the user's `PATH`. Without a
  wrapper, Schemer looks for individual runtime tools in the stores. It
  cannot supply Make if neither the project nor the runtime provides it.
- **The harness checks it,** if you give it a check: a command of one line
  such as `make check`. When the model says it is done, the harness runs
  the check in the copy (same sandbox, ten minutes at most). If it fails, the
  model gets the output and goes on, twice at most. The report has the
  command, every run's exit status and the end of its output (all of it is
  in `results/`), and says when the diff changes tests. A job whose check
  still fails ends as `done, check failed`; you decide what to take. What
  the check itself writes is not part of the diff.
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
  project, for the newest that is done or was stopped) turns the diff into proposals in your buffers,
  which you accept or reject one by one. A change whose text you changed
  meanwhile does not fit and is named; deleted and binary files are left
  to you. Edit `diff.patch` first to take less. One line goes into the
  brief.
- **If it dies** (a crash, the machine goes off) the harness notices, at
  the latest when it starts next: the job is `failed`, its report says so,
  and what it had changed is its diff. Take it with `agent-accept-job` from
  inside its folder. It does not start again by itself.
- **Limits:** three jobs at once; a job cannot start another.
