# Pi loop for Schemer

The experimental Guile module in `agent/pi.scm` adapts the sequential path of
`@earendil-works/pi-agent-core` 1.8.0 (`dist/agent-loop.js`). Its MIT notice is
in the source. It needs no JavaScript runtime. The default editor, job
workers and `--serve` still use the existing loop.

From this checkout, run the offline suite with Guix.

```sh
dev guile --no-auto-compile -L . tests/pi.scm
dev guile --no-auto-compile -L . tests/pi-session.scm
dev guile --no-auto-compile -L . tests/reliability.scm
dev python3 tests/pi-serve.py
dev python3 tests/pi-service.py
```

For inspection, run `dev guile -L .` and try these forms.

```scheme
(use-modules (agent pi))
(guile-describe "run-turn")
(guile-describe "page-file")
```

The model-facing `guile_describe` tool reads exported procedure metadata
from three loaded modules, (agent loop), (agent tools) and (agent store).
It cannot evaluate an expression or connect to a live Hubert REPL.

## Calling the loop

See `tests/pi.scm` for a disposable notebook and scripted model.
Pass a prepared Schemer chat to `pi-run!` with a user message already
saved. The session owner chooses permitted tools with `#:tools`, a list
of strings. The default enables only inspection. An enclosing tool policy
can restrict the list further. The caller must enforce project scope and
consent when supplying tools. Do not expose unrestricted shell or live
REPL access.

A steering callback drains user messages during a run. A follow-up
callback drains them once tool work and steering have finished. Both
return lists of strings. The event callback receives the event name and
any payload. The loop reuses Schemer's model interface, cost accounting,
message log and cooperative cancellation. No new worker threads are
required by the loop.

The defaults are experimental. A run allows 12 model steps including
a final report without tools, and at most 40 dispatched calls. The
final step follows [OpenCode's steps setting](https://opencode.ai/docs/agents/).
A call beyond the budget gets a recorded error even if the model ignores
the final instruction. A run returns `limited`, `stopped` or `settled`.
Failures emit a failed end event and propagate to the caller. A settled
run only means that the queues drained.

The request projection retains up to 16,000 characters of tool output,
newest first, plus omission markers. It preserves call IDs, user messages
and the on-disk conversation. This does not bound the full request, model
latency or disk growth. The fixture uses a scripted repair. A real model still needs evaluation.

## Named sessions in Hubert

Use a checkout-based Schemer wrapper and set the experimental editor’s
`agent-pi-session` option to `"work"` or launch it with `SCHEMER_PI_SESSION=work`.
Leave `agent-command` unset so the provider and privacy settings are passed through. This is a separate
stdio process with one active run. Reopening the same notebook and name
restores the conversation for the model from `pi-work.scm`. The usual
`current.scm` stays separate. Use an isolated `AGENT_CHATS` for testing.
The notebook brief, inbox and cost records are shared within that root.
Opening the chat requests the last 80 visible messages from the final
512 KiB of the named transcript. Each displayed message is capped at
4,000 characters. The full log stays on disk. Briefs, editor snapshots,
internal summaries and raw tool results stay off the page. A late reply
from an earlier notebook cannot replace the selected page. Drafts are
kept in memory when switching notebooks within the window.

The bridge intersects Hubert’s advertised commands with `read-file`,
`propose-edit`, `look-up-scheme` and `run-scheme`. Hubert still controls
consent and access. Live evaluation has the full rights of the running
program. Model switching and the new-chat command remain unavailable in this mode.
Use another session name for a separate conversation.

The session takes a nonblocking file lock before loading and holds it through
the run. An unanswered call on restart gets an unknown-outcome result.
Check actual file state before retrying an interrupted edit. A truncated
record blocks further appends until the transcript is repaired.

## Compaction

The named server summarizes at 120,000 serialized history characters,
keeping roughly 24,000 recent characters plus complete tool pairs. These
are trial character thresholds, not provider token counts. A split turn
keeps the active user request. The summary uses a separate billed
model request with no tools. The input trims large entries and older
material. The append-only checkpoint records its first retained index,
summary and cost. A cancelled or empty summary leaves history intact.
The direct `pi-run!` interface opts in with `#:compact-at` and
`#:keep-recent`. Use a dedicated transcript for this mode.


## Background jobs

Use Hubert’s `agent-start-job` in a project. Pi mode launches the existing
Schemer worker on a project copy. The client records the originating
notebook, session name and job ID before launching the worker. A single
Guile supervisor per `AGENT_CHATS` root polls pending registrations every
second. It starts on demand and survives the client. The interactive
model turn still belongs to the stdio process.

The page shows preparation and running events. A finished job adds a
message with its ID, result, check status when available, log path and
report path if present. Exit 124 is interpreted as a check timeout.
Results wait while a model turn holds the transcript lock. They appear
in the next request without starting a paid turn on their own. Jobs
started outside named sessions use the original routing. Job acceptance
from the Pi bridge remains unavailable. Inspect the report and diff in
the job folder.

The queue lives in `.pi-queue/` under the chat root. A nonblocking lock
prevents two supervisors from draining it. The service appends and syncs
the outcome before dropping its registration. It checks the ID in the
transcript on retry. If the worker crashes the supervisor reports failure
and leaves the project copy for inspection.

Use the same checkout wrapper and chat root for these commands.

```sh
schemer --pi-service
schemer --stop-pi-service
```

The first runs in the foreground when no supervisor is active. The second
requests shutdown after the current pass. Workers continue independently.
The next named client starts the service if pending registrations remain.
There is no system startup change. Inspect `.pi-queue/service.log` if
delivery stalls. The process tests use temporary roots and a scripted
worker to avoid provider traffic.
