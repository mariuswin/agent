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

The chat is the page `*agent*`. You write after the last `>` and send with
Ctrl+Enter; the answer streams in below, and anything you write meanwhile
stays under it. Earlier questions and answers are protected. Alt+A from
your code turns to the page with your selection noted (`[file, lines 3-5]`)
and sends it with the next question. `agent-show` turns to the page,
`agent-restart` ends the harness. Ctrl+Enter elsewhere still opens a line
below. The status segment `agent` shows a sign while it works.

## In a terminal

```sh
nix develop
bin/agent "What does flake.nix set up?"
bin/agent                # continue, then a prompt
```

Other providers through their Chat Completions API: RedPill (the TEE
provider; models `phala/...`) and Z.ai (GLM):

```sh
AGENT_PROVIDER=redpill bin/agent "..."
AGENT_PROVIDER=zai bin/agent "..."
```

The key comes from KeePassXC through the Secret Service, from the entry
Pi uses (attributes `service=pi`, `provider=openai|redpill|zai`), or from
`OPENAI_API_KEY`, `REDPILL_API_KEY`, `ZAI_API_KEY` if set. It is read at
start and never written anywhere.

In Hubert: `(set-option! 'agent-provider 'redpill)`.

The chat is `current.scm` in this folder's notebook under `~/chats`
(the project's top folder mirrored there), or the file given with
`--chat FILE`. Settings: `AGENT_PROVIDER` (`openai`, `redpill`, `zai`),
`AGENT_MODEL` (defaults `gpt-5.2`, `phala/deepseek-flash-uncensored-latest`,
`glm-5.1`), `AGENT_BASE_URL`, `AGENT_CHATS`.

## Layout

| Module | Job |
| --- | --- |
| `agent/loop.scm` | The loop, stopping and steering |
| `agent/model.scm` | One adapter per API (OpenAI's Responses API; Chat Completions for RedPill and Z.ai), retries |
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
