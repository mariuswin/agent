# Deviations from the spec

The spec is `Agent spec one assistant, a brief per folder/Agent spec one
assistant, a brief per folder.md` (2026-12-26). It replaces the older
SPEC.md, which used Pi as the engine.

## Step 1 (the loop as a Guile script)

- **API key from the environment, not ~/pass.** This machine (NixOS) has no
  ~/pass yet. The harness reads `OPENAI_API_KEY`, which `app-secret run
  OPENAI_API_KEY -- bin/agent` supplies from KeePassXC. It is still never
  written to a file or put into a chat. Switch to ~/pass on the Guix
  machine.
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
