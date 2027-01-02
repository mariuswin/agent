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
Editor and terminal turns default to 120 tool calls. There is no separate reply limit.
After the last call the model gets one reply with tools disabled.
Hubert shows a budget notice. Three failures of the same call also end
the turn and identify the failing tool. Both leave the current chat's
Auto setting intact. Background workers retain their own limits.

Schemer refreshes the notebook brief and open tasks at the start of
each editor turn. The original snapshot stays in the transcript.
Above 224,000 characters the editor summarizes older messages and keeps
about 112,000 recent characters together with their tool calls. A failed
summary leaves the previous checkpoint intact.

The editor reserves up to 8,000 characters of tool output from previous
turns, plus omission markers. New results leave that history stable
until the next checkpoint. The current turn has a separate allowance
of 96,000 characters or enough to include the newest batch, whichever
is larger. Steering keeps the same turn boundary. ChatGPT and OpenAI
Responses requests share a random cache key within an editor turn.
The provider decides whether a request can reuse cached input.

Individual reads are still paged. If at least three quarters of a page
repeat lines seen at the same positions this turn, Schemer reminds the
model to act on the evidence and save calls for verification. Each read
still checks permissions and fetches the latest contents.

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
