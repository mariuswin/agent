# agent

One assistant inside [Hubert](https://github.com/mariuswin/hubert): it works
on the same buffers, commands and kinds as you, and keeps one notebook per
folder. The harness is a small Guile program; all its tools are Hubert's
Guile commands, and Hubert decides what is allowed.

The spec: [Agent spec: one assistant, a brief per folder](<Agent spec one assistant, a brief per folder/Agent spec one assistant, a brief per folder.md>).
Differences from it: [DEVIATIONS.md](DEVIATIONS.md). SPEC.md is the older
design with Pi as the engine.

## Status

Build steps 1 and 2 of 8. Step 1: the loop as a Guile script, with GPT (OpenAI's
Responses API, streamed) and one tool that reads a file. It retries
network errors and rate limits, stops and asks after 40 tool calls or the
same failing call three times, writes every message to disk before the
next step and continues a stopped turn when run again. Step 2: Hubert starts the
harness, sends your question with cursor and selection, and streams the
answer into a buffer.

## In Hubert (step 2)

Needs Hubert's `agent` branch (child processes, output buffers,
`editor-context`). In `~/.config/hubert/init.scm`:

```scheme
(load "/home/marius/Sync/Code/agent/hubert/agent.scm")
(bind! global-map "Alt+KeyA" 'agent-ask)
```

Select some code, press Alt+A, type the question: the answer streams into
the `*agent*` buffer. `agent-show` shows that buffer, `agent-restart` ends
the harness. The status segment `agent` shows a sign while it works.

## In a terminal

```sh
nix develop
app-secret run OPENAI_API_KEY -- bin/agent "What does flake.nix set up?"
app-secret run OPENAI_API_KEY -- bin/agent       # continue, then a prompt
```

The chat is `current.scm` in this folder's notebook under `~/chats`
(the project's top folder mirrored there), or the file given with
`--chat FILE`. Settings: `AGENT_MODEL` (default `gpt-5.2`),
`OPENAI_BASE_URL`, `AGENT_CHATS`.

## Layout

| Module | Job |
| --- | --- |
| `agent/loop.scm` | The loop, stopping and steering |
| `agent/model.scm` | One adapter per API (so far OpenAI's Responses API), retries |
| `agent/http.scm` | One streaming HTTPS POST read as server-sent events, with a watchdog |
| `agent/context.scm` | What is sent, in a fixed order; large results saved as files |
| `agent/store.scm` | Notebooks, chats (one message per line), saved results |
| `agent/tools.scm` | The tools; for now `read_file` |
| `agent/serve.scm` | The harness as Hubert's child process: Scheme data on stdin and stdout |
| `hubert/agent.scm` | Hubert's side: `agent-ask`, the `*agent*` buffer |

## Tests

```sh
nix develop -c make check
```

The tests run the loop against a small mock server, including dropped and
stalled connections.
