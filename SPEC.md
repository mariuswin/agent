# Agent: spec

*The user's spec, 2026-12-26. Do not edit it; record differences in
DEVIATIONS.md. Context: the system spec in the `machine` repository
(SPEC.md: kinds, q, Hubert, page, passwords, Guix).*

The agent works inside Hubert, on the same buffers, commands and kinds as
you. Pi is the engine: it runs the agent loop, talks to the models and
stores sessions. Hubert supplies the tools, shows the work and decides what
is allowed.

## How it connects

Hubert starts `pi --mode rpc` and exchanges JSON lines with it. One small
TypeScript extension registers Hubert's commands as Pi tools and passes
every call back over a socket. All other logic is Guile.

Pi's own file and shell tools are turned off and replaced by Hubert's. The
agent then edits live buffers, with your unsaved text, instead of files
behind your back.

*(A diagram in the original.)*

## Commands are the tools

A command becomes a tool when it says how far the agent may go. Without
`#:ai`, it is never.

```scheme
(define-command (archive-mail query)
  "Archive all mail matching QUERY."
  #:ai 'ask            ; free, ask or never
  (for-each archive (q 'mail query)))
```

One further tool, eval, runs short Guile programs in Guile's sandbox, with
limits on time and memory. It sees q and other read-only functions, so one
program can replace many separate calls:

```scheme
(map title (q 'notes (field 'tags "guix") (since "30d")))
```

## Working together

In build order. The first three matter most.

1. It sees what you see. Each message carries your cursor, selection and
   visible buffers, so "this" means what you expect. Add notes, files or
   mail with the picker.
2. Edits are proposals. Changes appear as a diff in the buffer. Accepting
   one is a single undo step. If you edit a proposal first, the agent is
   told what you changed.
3. It has its own cursor. You see where it reads and types, in its own
   colour, while you work elsewhere.
4. You interrupt by typing. A message sent while it works steers it after
   the current tool calls. Another key queues the message for when it is
   done.
5. It can point. It opens a file in a window beside yours and highlights
   the lines it means.
6. Comments are a conversation. A line such as `;; pi: why is this slow?`
   gets its answer in place.
7. It is quiet otherwise. No pop-ups and no unasked suggestions, only a
   sign in the status line.

## Chats

Pi saves each session as a JSONL file that can branch. The chat kind reads
those files, so chats can be searched, opened and deleted like notes, with
no second copy. A chat opens as a readable Hubert buffer.

## Extending the system

The agent can write new commands. It shows the Guile code, you try it in
the running editor, and it goes into init.scm when you accept it.

For the system itself, it proposes a change to system.scm or home.scm. Guix
builds it, you see what would change, and you run the switch. A bad change
is rolled back.

## Limits on the agent

Pi has no sandbox and no permission prompts, and hooks inside it are policy
rather than a real barrier. The limits therefore live outside it:

- Pi runs in a Guix container with its own session folder, network access
  to the model, and the Hubert socket. It has no view of your home folder.
- Hubert enforces ask and never. It checks every call itself and does not
  rely on the extension.
- Shell commands the agent asks for run in a second container that holds
  only the current project and has no network unless you allow it.
- Passwords are always never. The pass kind is hidden from q when the agent
  calls it.
- After reading mail or a web page, every action that sends, deletes or
  goes online needs your yes, even if it is normally free. Such text can
  carry hidden instructions.
- You see what leaves the machine. Each chat lists what was sent to the
  model. A kind can be marked local-only, so it goes only to a model on
  your own computer.
- The API key is read from ~/pass when Pi starts and is never written to a
  file.
