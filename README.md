# schemer

One assistant inside [Hubert](https://github.com/mariuswin/hubert), which is
part of [Schemium](https://schemium.dev), the Guile desktop
where everything is a file. It works on your buffers with your commands,
keeps one notebook per folder, and Hubert decides what it may do. The
harness is a small Guile program of its own.

| The chat is a page you write on | Its edit is a proposal in your file |
|---|---|
| ![The agent page in Hubert: a question about a median, the two tool calls, the answer, and a prompt for the next question](docs/img/chat.png) | ![A Scheme file in Hubert with the proposed lines marked green and the old line struck through in red](docs/img/proposal.png) |

<p align="center"><sub>Hubert with Schemer. The model's part is scripted for the picture; Hubert ran the tool calls, and the proposal is a real one.</sub></p>

Design: [the spec](<Agent spec one assistant, a brief per folder/Agent spec one assistant, a brief per folder.md>);
decisions made since are below.

**Status:** build steps 1 to 5 of 8, and 7 (background jobs, moved up),
with private folders from step 8. The
loop streams answers, runs tools, retries lost connections and continues
after a crash; the chat is a page in Hubert you write on. Each folder has
a notebook with a brief, tasks and an inbox, and its own model. In Hubert the tools are Hubert's commands
with `#:ai`, checked by Hubert on every call: `eval-scheme` runs a short
Guile program with `q` in Guile's sandbox, `read-file` reads a buffer
with your unsaved text, `propose-edit` changes a buffer as a proposal you
answer. It finds your notes and cannot find a password. Its cursor shows
in its own colour where it reads and writes, and a stop key ends its turn
at once.

## In Hubert

In `~/.config/hubert/init.scm`:

```scheme
(load "/home/marius/Sync/Code/schemer/hubert/agent.scm")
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
cost of its chat, the month against the limit, running jobs, and `agent…`
while it works; it follows the file or folder you look at at once. `agent-model` sets the folder's model, `agent-notebook`
shows the folder's notebook in the file browser, `agent-start-job` and
`agent-accept-job` start and take background jobs, and `(q 'brief "word")`
searches the briefs of all folders. Escape on the page (or `agent-stop` anywhere) stops
a running turn.

The agent's edits arrive as proposals in the buffer: the new text marked,
the old text struck through below it. Ctrl+Enter in one accepts it,
`reject-proposal` puts the old text back, `next-proposal` finds the
next. You may change a proposal before you accept it. After accepting,
one undo takes the whole change back. The agent hears your answers, and
what you changed, with your next message.

## In a terminal

```sh
nix develop
bin/agent "What does flake.nix set up?"
bin/agent                         # continue the chat, then a prompt
AGENT_PROVIDER=redpill bin/agent "..."
```

| Setting | Meaning |
| --- | --- |
| `AGENT_MODEL` | The model where a brief names none, `provider/model` |
| `AGENT_PROVIDER` | The provider of a model named without one (default `openai`) |
| `AGENT_TRUSTED_MODEL` | The model of private folders (default `redpill`) |
| `AGENT_PRIVATE` | Private folders, separated by colons |
| `AGENT_MONTHLY_LIMIT` | Dollars a month |
| `AGENT_PRICES` | A file of `("provider/model" input cached output)` lines, dollars per million tokens |
| `AGENT_INSTRUCTIONS` | A file of instructions every chat gets besides the general ones (in Hubert: `agent-instructions`) |
| `AGENT_BASE_URL`, `OLLAMA_BASE_URL`, ... | Another endpoint, for all providers or one |
| `AGENT_CHATS` | Another place for the notebooks than `~/chats` |

A model needs only its name. The providers are ready-made:

| Provider | API | Default model | Key |
| --- | --- | --- | --- |
| `openai` | Responses | `gpt-5.2` | `api/openai` |
| `openrouter` | Chat Completions | `openai/gpt-5.2` | `api/openrouter` |
| `redpill` (TEE) | Chat Completions | `phala/deepseek-flash-uncensored-latest` | `api/redpill` |
| `zai` | Chat Completions | `glm-5.1` | `api/zai` |
| `ollama` | Chat Completions, `localhost:11434` | `qwen3` | none |
| `llamacpp` | Chat Completions, `localhost:8080` (llama-server) | `local` | none |

So `openrouter/qwen/qwen3-coder`, `ollama/llama3.3` or just `zai` are model
names. A key is read the first time its provider is used, from passage
(`passage show api/NAME`, the file `~/pass/api/NAME.age`), else from the
provider's variable (`OPENAI_API_KEY`, `OPENROUTER_API_KEY`,
`REDPILL_API_KEY`, `ZAI_API_KEY`), else from KeePassXC (the Secret Service
entry with `service=pi`, `provider=NAME`). It is kept in memory only.

The chat is `current.scm` in the folder's notebook, or `--chat FILE`.

## Notebooks

A notebook is a folder under `~/chats` that mirrors one of yours:

| File | What |
| --- | --- |
| `brief.org` | What matters now, one page at most. `#+RELATED:` names related projects, `#+MODEL:` the model |
| `tasks.org` | Tasks, Org headings: `TODO NEXT WAITING \| DONE CANCELLED` |
| `inbox.org` | Notes from other notebooks or from you; a `* TODO` heading is unread |
| `current.scm` | The chat |
| `old/` | Archived chats |

A folder uses the notebook of the nearest folder above it (or itself)
that has a brief, is private, or is a project's top folder (git);
everything else uses the home notebook `~/chats`. So a folder that is not
a project gets a notebook of its own when you write its `brief.org`.

- **A chat starts from the brief:** its first message holds the brief,
  the open tasks, and the first lines of the related projects' briefs (a
  private project by name only). It stays the same for the whole chat, so
  the prompt cache keeps working.
- **The agent updates the brief** with `edit-notebook` when a piece of
  work is finished, and on its own (a short turn with only that tool)
  when you ask in another folder after it worked here, and before a chat
  is archived. Its edits must match the text as it is, so yours win; a
  brief over one page (60 lines) is refused.
- **Chats stay small:** a chat over 60,000 tokens is archived to `old/`
  and continued with the brief and its last messages; one untouched for
  three days is archived and a new one starts.
- **Notes:** `leave-note` writes into another project's `inbox.org`. That
  chat reads new notes with its next message and marks them DONE. A
  private chat leaves no notes outside private folders.
- **History:** `~/chats` is a git repository (made the first time),
  committed after every turn and brief update. `results/` stays out.
- **Costs:** each request is a line in `~/chats/costs/YYYY-MM.scm`, with
  its tokens and dollars. Local servers cost nothing and OpenRouter says
  what a request cost; other prices come from `agent-prices`, and a model
  without one counts tokens only (the status line shows `+?`). At the
  monthly limit no more requests go out.
- **Private folders** (`private!`, `AGENT_PRIVATE`, or `#+PRIVATE: t` in
  a brief) are notebooks of their own whose chats use only the trusted
  model; `agent-model` cannot change that, and the agent cannot remove
  the `#+PRIVATE:` line. Other chats see a private project by name only in
  their brief's related lines; in Hubert a guard (`add-agent-path-guard!`)
  keeps private folders and their notebooks from `read-file`,
  `propose-edit` and `q` while the chat is not private (the harness says
  at each turn whose chat it is), and the terminal's `read_file` refuses
  them too.
- **Open notebook files follow the harness:** Hubert re-reads an
  unmodified buffer whose file changed on disk, so a `brief.org`,
  `tasks.org` or `inbox.org` the harness wrote shows up where you have it
  open. In a buffer you changed, saving overwrites the harness's version.

## Background jobs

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

## The switch from pi-one

Once, to start every project's notebook from what pi-one knew:

```sh
nix run ~/Sync/Code/schemer -- --import-pi --dry-run   # what it would write
nix run ~/Sync/Code/schemer -- --import-pi
```

For each of pi-one's nodes with a folder (`~/.pi/hub/graph.sqlite`) the
notebook of that folder gets a `brief.org` from the node's summary (in
Goal, State, Decided, Next, Open), its decisions and preferences that
still hold, the last words of its newest session and its five recent
sessions (as links); `#+RELATED:` from the graph's edges, parents and the
projects its summaries name; `#+PRIVATE: t` for a private node. Its open
tasks from `~/.pi/hub/tasks/SLUG.org` go into `tasks.org` as they are,
and notes never delivered into `inbox.org`. Files that exist are left
alone, so a second run changes nothing. Nodes in one project share its
notebook; a folder that is not a project gets one of its own. The home
node (private in pi-one) is left out. At the end it prints the
`(private! ...)` line for pi-one's private nodes and folders, and
commits `~/chats`. Nothing of pi-one is used after that.

## Decisions

- **No window beside yours.** The chat is a page of its own. The agent
  points by highlighting lines in your buffer or jumping there (Escape
  returns), answers short questions in the margin, and splits the view
  only when you ask.
- **Ctrl+Enter sends,** here and wherever text is sent.
- **Hubert and the harness talk over pipes,** one Scheme datum per line,
  instead of a socket.
- **Kinds and `q` are Scheme in Hubert** (`scheme/hubert/kinds.scm`), not
  yet the separate library `(sys kinds)` the machine spec names; it moves
  out when page or the shell need it.
- **The eval tool is called `eval-scheme`,** a Hubert command like the
  others (a command named `eval` would hide Guile's `eval`).
- **A proposal is in the text at once,** as one undo step, marked until
  you answer it; accepting only drops the marks. So you can edit it
  first, and one undo removes it after accepting. Saving before you
  answer saves it too. Undoing a proposal you have not answered takes it
  back without telling the agent.
- **Escape stops** a turn, on the chat page only (elsewhere it keeps its
  job); `agent-stop` works everywhere. Messages sent during a stopped
  turn stay in the chat for the next one.
- **Keys come from passage first,** then the environment, then
  KeePassXC, each the first time a provider is used (not all at start:
  a model you never use asks for no key).
- **Briefs, tasks and the inbox are Org,** not Markdown.
- **The brief is part of the instructions,** stored as the chat's first
  message, so it stays as it was when the chat started.
- **The notebook's own tools** (`edit-notebook`, `leave-note`) run in the
  harness, beside Hubert's commands: the harness writes only to its
  notebooks.
- **Settings are Hubert options** passed to the harness when it starts;
  in a terminal they are environment variables.
- **Jobs came before step 6:** their shell runs in bubblewrap (not a Guix
  container yet), and only on the job's copy.
- **To do: a job's shell on Guix, with the project's tools.** The sandbox
  binds `/nix` only, so on Schemium its programs, all in `/gnu/store`, are
  missing. It needs `/gnu/store` (and `/run/current-system`) read-only, and
  the variables of the project's environment. Hubert has those
  (`known-environment`, only for a project you allowed); it could pass them
  when it starts a job. Loading one in the job would run the project's
  `manifest.scm` without asking you.
- **A job's diff becomes proposals** instead of `git apply`, so you take
  it change by change with the keys you know, and Hubert never has to
  reload a file behind your back. Jobs never wait for an answer; they
  stop and report.
- **`private!` instead of the spec's `confidential!`,** for folders only;
  labels per kind (mail) come with step 8.
- **No helpers yet** (the read-only jobs the agent starts itself).
- **The Chat Completions adapter came early** (RedPill, Z.ai). It has no
  attestation check and no labels yet, so real mail stays out until
  step 8.

## Layout

| File | Job |
| --- | --- |
| `agent/loop.scm` | The loop, stopping and steering |
| `agent/model.scm` | One adapter per API, retries |
| `agent/http.scm` | A streaming HTTPS POST read as server-sent events, with a watchdog |
| `agent/context.scm` | What is sent, in a fixed order; large results saved as files |
| `agent/store.scm` | Which notebook a folder uses; chats, one message per line |
| `agent/notebook.scm` | Briefs, tasks, the inbox, the notebook's tools, the git history |
| `agent/providers.scm` | Models by name, keys, prices |
| `agent/costs.scm` | The cost of each request, the monthly limit |
| `agent/import.scm` | The one-time import from pi-one |
| `agent/jobs.scm` | Background jobs: the copy, the sandbox, the report, the diff as proposals |
| `agent/tools.scm` | The tools: Hubert's commands in Hubert, `read_file` in a terminal |
| `agent/serve.scm` | The harness as Hubert's child process: Scheme data on stdin and stdout |
| `hubert/agent.scm` | Hubert's side: the `*agent*` page, its commands, and passing the agent's calls to `ai-call` |

## Tests

```sh
nix develop -c make check
```

They run the loop against a small mock server, dropped and stalled
connections included, with stand-ins for passage and KeePassXC.
`tests/hubert.scm` loads `hubert/agent.scm` into Hubert's own Scheme
(from `~/Sync/Code/hubert`, or `HUBERT`) with the editor played by stubs.
