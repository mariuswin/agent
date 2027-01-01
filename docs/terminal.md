# Schemer in a terminal, models and keys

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
| `AGENT_EFFORT` | ChatGPT/OpenAI reasoning effort. A brief's `#+EFFORT: high` overrides it; `inherit` uses the environment and `default` leaves it to the provider. Supported levels depend on the model. |
| `AGENT_PRIVATE` | Private folders, separated by colons |
| `AGENT_MONTHLY_LIMIT` | Dollars a month |
| `AGENT_PRICES` | A file of `("provider/model" input cached output)` lines, dollars per million tokens |
| `AGENT_INSTRUCTIONS` | A file of instructions every chat gets besides the general ones (in Hubert: `agent-instructions`) |
| `AGENT_BASE_URL`, `OLLAMA_BASE_URL`, ... | Another endpoint, for all providers or one (except ChatGPT) |
| `AGENT_CHATS` | Another place for the notebooks than `~/chats` |

A model needs only its name. The providers are ready-made:

| Provider | API | Default model | Key |
| --- | --- | --- | --- |
| `openai` | Responses | `gpt-5.2` | `api/openai` |
| `chatgpt` | Responses | first listed plan model | `schemer --chatgpt login` |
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

## Continue with ChatGPT

Use a ChatGPT plan through [Sign in with ChatGPT](https://developers.openai.com/siwc/token-sharing-open-source).
From the checkout use `bin/agent` in the development environment instead of
the installed `schemer`.

```sh
schemer --chatgpt login
schemer --chatgpt models
AGENT_PROVIDER=chatgpt schemer "What is in this folder?"
```

Sign in in your browser and grant plan usage. In Hubert, run `agent-model`
and enter a listed `chatgpt/?` name or `chatgpt` for the first visible model.
A folder's saved model takes precedence over the default. Private folders
still use their trusted model. Plan limits apply. The separate `openai`
provider uses API billing. Schemer never falls back to it on a plan error.

One account at a time. Schemer saves its host identifier and renewable
session under `~/.schemer/` (owner only). Keep it out of sync and version
control. Plan requests ignore endpoint overrides. Run `schemer --chatgpt
logout` to revoke the session and delete the local tokens, then restart
the agent before switching accounts. If revocation fails the file remains
so you can retry. No Codex installation or API key is needed.
