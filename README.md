# schemer

One assistant inside [Hubert](https://github.com/mariuswin/hubert), which is
part of [Schemium](https://github.com/mariuswin/schemium), the Guile desktop
where everything is a file. It works on your buffers with your commands,
keeps one notebook per folder, and Hubert decides what it may do. The
harness is a small Guile program of its own.

Design: [the spec](<Agent spec one assistant, a brief per folder/Agent spec one assistant, a brief per folder.md>);
decisions made since are below.

**Status:** build steps 1 to 4 of 8. The loop streams answers, runs
tools, retries lost connections and continues after a crash; the chat is
a page in Hubert you write on. In Hubert the tools are Hubert's commands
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
(set-option! 'agent-provider 'zai)      ; or 'redpill, 'openai
(bind! global-map "Alt+KeyA" 'agent-ask)
```

The chat is the page `*agent*`. Write after the last `>` and send with
Ctrl+Enter; the answer streams in below. Earlier questions and answers
are protected, and what you write while it answers stays under the
answer. Alt+A from your code turns to the page and notes your selection,
which goes with the next question. `agent-show` turns to the page,
`agent-restart` ends the harness, and the status segment `agent` shows
when it is working. Escape on the page (or `agent-stop` anywhere) stops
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
| `AGENT_PROVIDER` | `openai` (Responses API), `redpill` (the TEE provider), `zai` (GLM); the last two use Chat Completions |
| `AGENT_MODEL` | Defaults: `gpt-5.2`, `phala/deepseek-flash-uncensored-latest`, `glm-5.1` |
| `AGENT_BASE_URL`, `AGENT_CHATS` | Another endpoint; another place for the notebooks than `~/chats` |

The key is read at start from KeePassXC (the Secret Service entry with
`service=pi`, `provider=NAME`), or from `OPENAI_API_KEY`,
`REDPILL_API_KEY` or `ZAI_API_KEY`. It is never written anywhere.

The chat is `current.scm` in the folder's notebook: the project's top
folder mirrored under `~/chats`, or `--chat FILE`.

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
- **Keys come from KeePassXC** until there is `~/pass`.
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
| `agent/store.scm` | Notebooks and chats, one message per line |
| `agent/tools.scm` | The tools: Hubert's commands in Hubert, `read_file` in a terminal |
| `agent/serve.scm` | The harness as Hubert's child process: Scheme data on stdin and stdout |
| `hubert/agent.scm` | Hubert's side: the `*agent*` page, its commands, and passing the agent's calls to `ai-call` |

## Tests

```sh
nix develop -c make check
```

They run the loop against a small mock server, dropped and stalled
connections included.
