# Schemer

**The assistant inside [Hubert](https://github.com/mariuswin/hubert).**

[In Hubert](docs/hubert.md) | [In a terminal](docs/terminal.md) | [Decisions](docs/decisions.md) | [schemium.dev](https://schemium.dev)

Schemer is a small Guile program that lets a language model work in your
editor, on your buffers, with your commands:

- **The chat is a page:** Write after the last `>` and press Ctrl+Enter. It
  is a text buffer like any other, so there is no panel to squeeze in
  beside your work.
- **Review or Auto.** By default, edits appear as proposals. Enable
  [Auto](docs/hubert.md#session-auto) for a chat or as your default to let Schemer
  save files, run builds and version control, and evaluate live Scheme
  without further prompts. This gives the model your account's access.
- **A notebook per folder:** What matters now, open tasks and notes from
  other projects are Org files in `~/chats`, kept in git. A new chat starts
  from them, and you can edit them too.
- **Private folders:** Chats there use only the model you trust, and the
  file tools respect private folders. Auto shell and live Scheme have the
  same access as your own processes.
- **Background jobs:** A job works on a copy of your project, without
  network, and comes back as a diff you take change by change.
- **Your choice of model:** OpenAI, OpenRouter, RedPill, Z.ai, or your own
  with Ollama and llama.cpp. You can set a monthly limit in dollars;
  for that it has to know the model's price, and it says when it doesn't.

| The chat is a page you write on | Its edit is a proposal in your file |
|---|---|
| ![The agent page in Hubert: a question about a median, the two tool calls, the answer, and a prompt for the next question](docs/img/chat.png) | ![A Scheme file in Hubert with the proposed lines marked green and the old line struck through in red](docs/img/proposal.png) |

<p align="center"><sub>The model's part is scripted for the picture. Hubert ran the tool calls, and the proposal is a real one.</sub></p>

## Run it

On [Schemium](https://github.com/mariuswin/schemium) it is already there:
press Alt+A in Hubert.

With Hubert elsewhere, clone this repository and load it in
`~/.config/hubert/init.scm`:

```scheme
(load "/path/to/schemer/hubert/agent.scm")
(set-option! 'agent-model "zai/glm-5.1")
(set-option! 'agent-monthly-limit 50)        ; dollars; #f for none
(bind! global-map "Alt+KeyA" 'agent-ask)
```

Make sure `schemer` is on your `PATH`. See [Hubert setup](docs/hubert.md)
and [sessions and jobs](docs/sessions.md).

You can also try it in a terminal, without Hubert. There it can only read
files:

```sh
export OPENAI_API_KEY=...
dev guile --no-auto-compile -e main -s bin/agent "What does manifest.scm set up?"
```

To use a ChatGPT subscription, see [Continue with ChatGPT](docs/terminal.md#continue-with-chatgpt).

Other models, and where the keys come from:
[docs/terminal.md](docs/terminal.md).

## Documentation

| Document | What is in it |
|---|---|
| [In Hubert](docs/hubert.md) | Setting it up, the chat page, commands, proposals |
| [In a terminal](docs/terminal.md) | Settings, providers, API keys |
| [Notebooks](docs/notebooks.md) | Briefs, tasks, the inbox, costs, private folders |
| [Background jobs](docs/jobs.md) | What a job may do, its limits, taking its diff |
| [Decisions](docs/decisions.md) | What was decided along the way, and why |
| [The spec](<Agent spec one assistant, a brief per folder/Agent spec one assistant, a brief per folder.md>) | The original design |
| [Development](docs/development.md) | Source files and tests |
| [From pi-one](docs/pi-one.md) | Importing the notebooks of its predecessor |
