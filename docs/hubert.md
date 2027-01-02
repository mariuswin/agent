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
`schemer --serve main` from your `PATH`.

The chat is the page `*agent*`, in a tab of its own. Alt+A from any other tab
turns to it, and Ctrl+W there closes it and ends the harness. Write after the
last `>` and send with Ctrl+Enter; the answer streams in below. Earlier questions and answers
are protected, and what you write while it answers stays under the
answer. Alt+A from your code notes your selection, which goes with the next
question (not while an answer is still coming). The page is Markdown, rendered as your
`.md` files are (Hubert's `render-markup`, on in the paper flavour):
tables, formulas, code and headings. Each tool call occupies one line.
File reads show the requested offset and limit when supplied. The chat
file keeps the full arguments. `agent-show` turns to the page,
`agent-restart` ends the harness (options take effect when it starts
again). The status segment `agent` shows the folder's model, the size and
cost of its chat, the month against the limit, running jobs, and `agent?`
while it works; it follows the file or folder you look at at once. `agent-model` sets the folder's model, `agent-new-chat` archives
the folder's chat and starts a new one from the brief, `agent-notebook`
shows the folder's notebook in the file browser, `agent-start-job` and
`agent-accept-job` start and take background jobs, and `(q 'brief "word")`
searches the briefs of all folders. Escape on the page (or `agent-stop` anywhere) stops
a running turn.

By default, the agent's edits arrive as proposals in the buffer: the new text marked,
the old text struck through below it. Ctrl+Enter in one accepts it,
`reject-proposal` puts the old text back, `next-proposal` finds the
next. You may change a proposal before you accept it. After accepting,
one undo takes the whole change back. A change that would give the agent more to do
(an `#:ai` in your configuration) is asked for in a dialog of its own first,
also when it comes from a job. The chat that proposed an edit hears your
answer and what you changed with your next message in that chat. When two
chats have pending edits in the same file, Hubert identifies only the file,
so Schemer withholds those answers from both chats.

## Session Auto

Press Alt+A and wait for the session heading. The status line shows
**MANUAL** or **AUTO**. Run `agent-toggle-edit-mode` from the command
palette to change the current chat's mode. Turn Auto on while idle.

Auto authorizes the model to act as you for the current chat. It can
create, edit and save files, run shell commands, build, use Git or jj,
evaluate live Scheme and change its own tools without individual
approval prompts. Shell and live Scheme can access private data and
network services available to your account. Only use Auto with a trusted
model and trusted inputs. The chat determines which requests have
permission. It does not confine commands to a directory.

Chats start in Manual unless you set a different default in Hubert's
configuration after loading Schemer. On Schemium this goes in
`private/config/hubert/private.scm`.

```scheme
(set-option! 'agent-default-edit-mode 'auto)
```

This applies to every model and notebook, including home. Opening a chat,
switching notebooks or restarting Schemer applies the default after the
chat loads. An explicit switch to Manual lasts for that open chat.

Follow-ups and tool budget notices preserve the selected mode. Stop and
service errors cancel the current turn. With the default set to Auto,
the next message keeps the selected mode. With the default set to Manual,
Stop and errors also turn Auto off. Each turn still waits for the server
to confirm the notebook. Background workers run in their isolated copies.
Turning Auto off cancels its active shell or file worker. It cannot
undo completed actions or code already evaluated in the REPL.

The edit tool checks for a unique match and refuses to replace an
unsaved draft. Commands run in the chat's source folder with a 30-minute
limit and return the exit status and the last 24,000 bytes. Auto shells
suppress Git and OpenSSH prompts by default, even when Hubert was started
from a terminal. Load keys into the SSH agent or configure a Git credential
helper before using a private remote. Use shell redirection for full logs.
See [sessions](sessions.md) for storage.

Run `dev make check` from Schemer. Set `HUBERT` to an editor checkout to
include the actual Scheme command registry in the integration tests.

## Reasoning effort

The status line shows the folder's effort next to the model, for example
`gpt-5.2 high 12k`. `default` means the provider chooses. Models using
Chat Completions show no effort because their requests omit it.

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
