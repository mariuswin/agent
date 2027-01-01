# Schemer in Hubert

In `~/.config/hubert/init.scm`:

```scheme
(load "/path/to/schemer/hubert/agent.scm")
(set-option! 'agent-model "zai/glm-5.1")     ; where a brief names no model
(set-option! 'agent-monthly-limit 50)        ; dollars; #f for none
(private! "~/Phone" "~/Sync/Mail")           ; only the trusted model there
(bind! global-map "Alt+KeyA" 'agent-ask)
(set-status-line! 'text '(modified name) '(agent position))
```

On [Schemium](https://github.com/mariuswin/schemium) the harness is the
package `schemer` and its config loads `agent.scm` already; Hubert starts
`schemer --serve` when it is on `PATH`, else `nix run` on this repository.

The chat is the page `*agent*`. Write after the last `>` and send with
Ctrl+Enter; the answer streams in below. Earlier questions and answers
are protected, and what you write while it answers stays under the
answer. Alt+A from your code turns to the page and notes your selection,
which goes with the next question. The page is Markdown, rendered as your
`.md` files are (Hubert's `render-markup`, on in the paper flavour):
tables, formulas, code and headings. A tool call is one line, the tool and
the file it works on; the chat's file has it in full. `agent-show` turns to the page,
`agent-restart` ends the harness (options take effect when it starts
again). The status segment `agent` shows the folder's model, the size and
cost of its chat, the month against the limit, running jobs, and `agent?`
while it works; it follows the file or folder you look at at once. `agent-model` sets the folder's model, `agent-new-chat` archives
the folder's chat and starts a new one from the brief, `agent-notebook`
shows the folder's notebook in the file browser, `agent-start-job` and
`agent-accept-job` start and take background jobs, and `(q 'brief "word")`
searches the briefs of all folders. Escape on the page (or `agent-stop` anywhere) stops
a running turn.

The agent's edits arrive as proposals in the buffer: the new text marked,
the old text struck through below it. Ctrl+Enter in one accepts it,
`reject-proposal` puts the old text back, `next-proposal` finds the
next. You may change a proposal before you accept it. After accepting,
one undo takes the whole change back. A change that would give the agent more to do
(an `#:ai` in your configuration) is asked for in a dialog of its own first,
also when it comes from a job. The agent hears your answers, and
what you changed, with your next message.

## Session Auto

By default every proposal waits for you. In a Git project you trust, run
`agent-toggle-edit-mode` from the palette while idle. There is no new
key. The `agent` status segment shows **AUTO**. Ask from a project file
or folder with `agent-ask` for each turn. You can also toggle on the chat
page after invoking `agent-ask`. The command is not an agent tool.

The window and project come from Hubert, not the tool arguments. The
harness must confirm the matching non-private notebook for that turn.
Switching projects or windows, sending without that origin, queueing a
question, stopping, starting a new chat or restarting clears Auto. Run
the toggle again to turn it off yourself. Nothing is persisted.

Only simple direct `propose-edit` replacements qualify: short single-line
text in small tracked `.scm`, `.txt`, `.md` or `.org` files, one exact
match, ordinary non-executable files without links, with buffer, disk,
Git index and HEAD in agreement. Sensitive files, configuration, commands,
permissions, jobs and uncertain cases stay on the normal review path.
The Git check runs asynchronously with a timeout; it needs Guile, Git and
GNU coreutils on PATH. Missing support means manual review.

Hubert still checks the tool, paths and grants and makes one ordinary
proposal. Auto only removes its marks via
`(answer-proposal-by-id id #t expected-before)`, with the complete original
text. Older Hubert without this operation stays manual. A stale proposal
or a change while checking does not trigger a retry or a cursor action.
An accepted edit is reported immediately, is **not saved**, and one undo
still takes it back. Auto grants no tools and changes no consent dialogs.

Offline tests: `guix shell guile git coreutils -- guile --no-auto-compile -s tests/hubert.scm`.
Set `HUBERT` to a Hubert source checkout to include its real Scheme command
registry and grant checks; otherwise the Auto tests can use editor stubs.

## Reasoning effort

For ChatGPT and OpenAI, set `(set-option! 'agent-effort 'high)` and run
`agent-restart` for a global preference. To change one project, run
`agent-effort` from the command palette in that project. It writes
`#+EFFORT:` in the brief and takes effect on the next turn, including jobs.
Use `inherit` for the global preference or `default` for the provider's
own choice. With neither setting, the request is unchanged.

Levels are `none`, `minimal`, `low`, `medium`, `high` and `xhigh`.
Not every model accepts every level. The provider checks model support;
if it rejects a level, use `default`. Chat Completions requests are unchanged.

## The tools

In Hubert the tools are Hubert's commands with `#:ai`, checked by Hubert on
every call: `eval-scheme` runs a short Guile program with `q` in Guile's
sandbox, `read-file` reads a buffer with your unsaved text (a long one a page at a
time, from the line the agent asks for), `propose-edit`
changes a buffer as a proposal you answer. It finds your notes and cannot
find a password. Its cursor shows in its own colour where it reads and
writes.

The loop retries lost connections and continues after a crash.
