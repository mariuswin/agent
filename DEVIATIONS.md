# Deviations from the spec

The spec is `Agent spec one assistant, a brief per folder/Agent spec one
assistant, a brief per folder.md` (2026-12-26). It replaces the older
SPEC.md, which used Pi as the engine.

## Step 1 (the loop as a Guile script)

- **API keys from KeePassXC, not ~/pass.** This machine (NixOS) has no
  ~/pass yet. The harness reads the key when it starts from the Secret
  Service (KeePassXC), from the entry Pi already uses (`service=pi`,
  `provider=NAME`, via `secret-tool`), or from the provider's environment
  variable. It is never written to a file or put into a chat. Switch to
  ~/pass on the Guix machine.
- **Tools are defined in the harness for now.** The spec's tools are
  Hubert commands with `#:ai`, checked by Hubert. Hubert is not connected
  until step 2, so step 1 has its own `read_file` in `(agent tools)`. It
  already blocks ~/pass (also through symlinks).
- **The HTTP request is written by hand.** Guile's `(web client)` cannot
  send `Authorization: Bearer` (its header validator knows only Basic) and
  has no read timeout. `(agent http)` writes the request itself and uses
  Guile's TLS wrapper (`tls-wrap`, a private binding of `(web client)`,
  reached with `@@`) and its chunked decoding. A watchdog thread ends a
  read that gets no data for 60 seconds. This answers the open decision
  "Does streaming over HTTPS work well from Guile?" with yes, so far
  against a mock server and a real TLS connection to api.openai.com.
- **Extra module `(agent http)`** beside the five in the spec, and
  `(agent tools)` for the tool registry.
- **The home notebook is ~/chats itself.** The spec says folders outside a
  project share one notebook for the home folder, and that notebooks
  mirror folders under ~/chats. The home notebook's files (brief.md,
  current.scm, jobs/, old/) therefore sit at the top of ~/chats. A project
  is a git repository; folders outside home are mirrored under
  ~/chats/root.
- **The time goes into the stored user message.** The spec sends cursor,
  selection and time with the newest message. They are stored as that
  message's `context` field, so every earlier request stays an exact
  prefix of the next one (for the prompt cache).

## Step 2 (a chat buffer in Hubert)

- **Pipes instead of a socket.** Hubert starts the harness as a child
  process and they exchange Scheme data, one datum per line, over its
  stdin and stdout (`agent/serve.scm`). It is the same exchange the spec
  describes, without a socket file; Hubert's new primitive is a generic
  child process that talks in lines (`process-start`, `process-send`,
  hooks `process-output` and `process-exit`).
- **The chat is a page you write on.** You write after the last `>` and
  send with Ctrl+Enter (decided with the user: Ctrl+Enter is the general
  "send"). Earlier text is protected; an answer goes in above what you
  write meanwhile. Alt+A from code turns to the page and notes the
  selection, which goes with the next message. While an answer streams,
  undo on the page covers only what you typed since the last output.
- **The harness starts through `nix run`.** The option `agent-command`
  defaults to `nix run <repo> -- --serve` with the chosen provider, so
  nothing is installed.

## Ahead of the build order

- **The Chat Completions adapter came early** (spec: step 8), so first
  tests can use RedPill (the chosen TEE provider) or Z.ai instead of GPT.
  It has no attestation check yet and no labels: nothing keeps
  confidential material away from a provider. Real mail stays out until
  step 8, as the spec says.

## Working together: no window beside yours

Decided with the user on 2026-12-27. Spec item 5 says the agent "opens a
file in a window beside yours". That does not fit Hubert: one page at a
time, a quiet paper-like column, no pop-ups. Instead:

- **The chat is a page of its own** (`*agent*`). You turn to it like to
  any buffer; asking does not bring it forward. The status line says when
  an answer is there.
- **Pointing happens where you read:** the agent highlights the lines it
  means in your buffer, or "show me" jumps there and Escape returns, as
  picker previews do.
- **Short answers go in the margin,** like a note on paper (this also
  carries item 6, comments answered in place).
- **A split view only on request,** as a command, never by itself.
