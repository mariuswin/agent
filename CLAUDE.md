# schemer: notes for Claude

- The user's spec is `Agent spec one assistant, a brief per folder/Agent
  spec one assistant, a brief per folder.md` (with its image). Change it
  only where the user decided otherwise (e.g. brief.org instead of
  brief.md); other decisions go into the README's "Decisions" section,
  briefly. Work follows the spec's build order (the user moved jobs up).
- The harness is our own Guile program (modules under `agent/`), in its
  own process, started by Hubert later. It does not depend on Pi; Pi is
  only a reference for streaming, retries and loop limits.
- What needs Hubert itself (`#:ai` on define-command, the socket to the
  harness, proposals shown as diffs, a second cursor, sending context, the
  chat buffer) is built in Hubert: ~/Sync/Code/hubert (Rust + Guile 3;
  read its README.md, DESIGN.md and scheme/hubert/README.md first;
  DESIGN.md there is that project's spec). Another session may work
  on Hubert too, so make Hubert changes in a git worktree on a branch
  named `agent` (`git -C ~/Sync/Code/hubert worktree add
  ~/Sync/Code/hubert-agent agent`), run Hubert's tests, clippy and fmt
  there, and rebase on main before merging. Never force-push main.
- Kinds and q are built as Scheme in Hubert; their design is in
  ~/Sync/Code/schemium/DESIGN.md (with Guix and passwords).
- This machine is NixOS: `nix develop -c make check` runs the tests (Guile,
  guile-gnutls, guile-json come from flake.nix). Secrets: never print an
  API key. The harness reads provider keys itself from KeePassXC (Secret
  Service entries `service=pi provider=zai|redpill|openai`, the ones Pi
  uses) after passage (`~/pass/api/NAME.age`) and the environment;
  `app-secret` does not see those entries. Tests use stand-ins for
  passage and secret-tool and must never reach a real key.
- Don't invent requirements. Plain text files. Commit logically (never
  commit secrets; the repository is public at github.com/mariuswin/schemer).
  Tests must pass before a commit.
- Long commands go to the background with a log file. Never kill processes
  by name (pi runs inside the user's editor too); kill only PIDs you started.
