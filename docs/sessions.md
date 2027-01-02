# Schemer sessions

Hubert starts `schemer --serve main`. Running `schemer --serve` selects
the same session. The main transcript is `current.scm` in the folder's
notebook under `~/chats`. Set `agent-session` to another name and run
`agent-restart` to use `session-NAME.scm`. Names use letters, digits,
underscores and hyphens, up to 64 characters. Sessions share the brief
and task list. The session name never grants tool permissions.

Hubert asks for history before the first question. Replies carry a view
number so switching notebooks discards late results. The chat displays
recent questions and answers, pending jobs and their outcomes. Drafts
stay with their original notebook. A second writer cannot append while a
turn owns the transcript. On restart, interrupted tool calls get an
unknown outcome. Check the actual state before repeating an action.

## Turns

The same Guile engine handles Hubert, terminal and background turns.
Hubert runs tools sequentially and accepts steering between batches.
Each editor run has a budget of 12 model requests and 40 tool calls.
The last request asks for a progress report with tools disabled.
Repeated failures also stop a run. A model reporting completion still
needs to show evidence for its claims.

Long sessions keep the full log on disk. Above 120,000 characters the
engine summarizes older messages and retains about 24,000 recent
characters, keeping tool calls with their answers. A failed summary
leaves the previous checkpoint intact. Tool output has its own budget.

## Jobs

`agent-start-job` prepares a disposable copy. The session registers the
job under `~/chats/.schemer-queue/` before starting it. A single
`schemer --job-service` supervisor per chats directory records outcomes
in the originating transcript even when Hubert has exited. It retries
busy transcripts and deduplicates results by job ID. It never runs a
model turn. To stop it, use `schemer --stop-job-service`. The next
connection with pending jobs starts it again.

Use `agent-accept-job` to review changes. See [jobs](jobs.md) and
[Auto permissions](hubert.md#session-auto).

## Implementation

The sequential loop and compaction design draw on
`@earendil-works/pi-agent-core` 1.8.0. The MIT notice is in
`agent/engine.scm`. The implementation runs in Guile without a
JavaScript runtime. Run `dev make check` from the Schemer checkout.
