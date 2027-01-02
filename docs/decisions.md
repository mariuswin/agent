# Decisions

What was decided since [the spec](<../Agent spec one assistant, a brief per folder/Agent spec one assistant, a brief per folder.md>), and why.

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
- **A job's shell has the project's tools from Hubert.** The sandbox binds
  `/nix`, `/gnu/store` and `/run/current-system` read-only, and Hubert sends
  the variables of the project's environment (`known-environment`, only for
  a project you allowed). Loading one in the job would run the project's
  `manifest.scm` without asking you.
- **A job's copy is a clone, not a git worktree.** A worktree points to the
  main `.git`, which is outside the sandbox, so git failed there; binding it
  would show the job `.git/config`. The harness makes the diff inside the
  sandbox too, since the job can write its copy's own `.git/config`, which
  can name programs for git to run.
- **The harness runs a job's check,** not the model, so the report's result
  is a fact and not the model's word. Two repair rounds at most: more seldom
  help and cost a lot. A failed check does not hide the diff.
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
- **Long files come a page at a time.** Hubert checks the path and gives
  priority to unsaved changes. It returns a bounded slice of an open buffer
  or authorizes Schemer to read the file. Schemer scans disk files in 64 KiB
  blocks and sends the model about 2,000 tokens of whole lines at a time.
  Use an offset of -25 for the last 25 lines of a log. Older editors can
  still return the entire text for Schemer to page.
