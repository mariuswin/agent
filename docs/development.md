# Development

Read the [design decisions](decisions.md) alongside the original spec.
Record later decisions there and keep the original spec and illustration
together. Schemer owns execution and session policy. Hubert provides the
editor operations, proposal UI and consent checks.

## Layout

| File | Job |
| --- | --- |
| `agent/engine.scm` | One bounded tool loop, cancellation and steering |
| `agent/loop.scm` | Chat records, archive and terminal or worker callbacks |
| `agent/session.scm` | Transcript locking, recovery and checkpoints |
| `agent/job-service.scm` | Persistent job delivery to the originating session |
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
dev make check
dev python3 tests/serve-smoke.py
```

They run the loop against a small mock server, dropped and stalled
connections included, with stand-ins for passage and KeePassXC.
Keep real provider credentials out of tests and logs.
`tests/hubert.scm` loads `hubert/agent.scm` into Hubert's own Scheme
(from `~/Sync/Code/hubert`, or `HUBERT`) with the editor played by stubs.
