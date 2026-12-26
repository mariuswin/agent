# agent: notes for Claude

- SPEC.md is the user's spec. Don't edit it; record deviations in
  DEVIATIONS.md.
- This repository holds the agent's own parts: the Pi TypeScript extension
  (Hubert's commands as Pi tools, calls passed back over a socket) and the
  Guile side as a Hubert package (the RPC client for `pi --mode rpc`, tool
  policy free/ask/never, the chat kind, the eval sandbox).
- What needs Hubert itself (the `#:ai` field of define-command, proposals
  shown as diffs, a second cursor, the socket, sending context) is built in
  Hubert: ~/Sync/Code/hubert (Rust + Guile 3; read its README.md,
  DEVIATIONS.md and scheme/hubert/README.md first; ARCHITECTURE.md there is
  that project's spec). Another session may work on Hubert too, so make
  Hubert changes in a git worktree on a branch named `agent`
  (`git -C ~/Sync/Code/hubert worktree add ~/Sync/Code/hubert-agent agent`),
  run Hubert's tests, clippy and fmt there, and rebase on main before
  merging. Never force-push main.
- Pi is installed (`pi`). Its docs and extension API: read them from the
  installed package or its repository before writing the extension.
- The wider design (kinds, q, Guix, passwords) is in ~/Sync/Code/machine
  (SPEC.md).
- This machine is NixOS: no global npm/pip/cargo installs; use a flake dev
  shell (`nix develop -c ...`) or `nix shell nixpkgs#<pkg> -c ...`.
  Secrets: never print an API key; keys come from `app-secret run NAME --`.
- Don't invent requirements. Plain text files. Commit logically on main
  (never commit secrets; it will become a public GitHub repo). There is no
  remote yet: the user creates the GitHub repository; push once `origin`
  exists. Tests must pass before a commit.
- Long commands go to the background with a log file. Never kill processes
  by name (pi runs inside the user's editor too); kill only PIDs you started.
