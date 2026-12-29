# Agent spec: one assistant, a brief per folder

Dec 26, 2026 · @Marius

## Summary

There is one assistant. It works inside Hubert, on the same buffers, commands and kinds as you, and it keeps one notebook per folder.

- **The harness is a small Guile program of your own.** All its tools are Hubert’s Guile commands.
- **Each folder has a `brief.org`,** a page with what matters now. It is the agent’s memory for that folder.
- **Changing folder changes the notebook.** The agent opens that folder’s brief and chat and leaves the others alone.
- **Background jobs run in parallel,** each on its own copy of a project. They report to you and never talk to each other.
- **Two models stay apart:** GPT for general work, and a model in a trusted execution environment (TEE) for mail and anything confidential.
- **Everything is a file:** briefs, chats and jobs can be searched, opened and edited like notes.

This document covers the agent only. The [system spec](https://claude.ai/artifact/AVefWtMFYHA1K6M1UXN3dJ) covers Hubert, kinds, `q` and Guix.

## How it fits together

![Diagram: The harness thinks with a model and acts only through Hubert (Hubert, the harness, notebooks and models)](images/chart-df1d678dd9d6834c.png)

+ Hubert (highlighted) · You, your buffers, commands and kinds · Checks every request: free, ask you, or never
+ Harness, in Guile · The loop, the context and background jobs · Its own process, started by Hubert
+ \~/chats, plain files · One brief and one current chat per folder · Jobs and old chats
+ GPT · General work
+ TEE model · Mail, confidential
+ Labels decide which model may see a text.
+ A chat uses one of them, never both.
+ Hubert ↔ Harness, in Guile: messages, requests, results
+ Hubert ↔ \~/chats, plain files: you read, edit, search
+ Harness, in Guile ↔ \~/chats, plain files
+ Harness, in Guile ↔ GPT
+ Harness, in Guile ↔ TEE model

Hubert is the only part that changes your own files, runs commands or shows you anything. The harness writes only to its notebooks. The harness decides what to send to a model and what to ask Hubert for.

## The harness

The harness repeats one loop: send the chat, run the tools the model asks for, send the results, until the model has no more requests.

```scheme
(define (run-turn chat)
  (let ((reply (ask-model (chat-model chat) (build-context chat))))
    (append-to-chat! chat reply)
    (match (tool-calls reply)
      (()    (finish-turn chat))
      (calls (for-each (lambda (call)
                         (append-to-chat! chat (run-tool call)))
                       calls)
             (add-waiting-messages! chat)     ; what you typed meanwhile
             (run-turn chat)))))
```

It runs in its own Guile process, started by Hubert, so a slow network never holds up the editor. The two exchange Scheme data over a socket.

| Module | Job |
| --- | --- |
| `(agent loop)` | The loop above, stopping and steering |
| `(agent model)` | One adapter per API: OpenAI’s Responses API for GPT, chat completions for the TEE provider |
| `(agent context)` | Decides what is sent: instructions, tools, brief, chat |
| `(agent store)` | Reads and writes briefs and chats |
| `(agent jobs)` | Starts, limits and stops background jobs |

### The parts that need care

- **Streaming.** Show text as it arrives. Run a tool only when its call has arrived completely.
- **Retries.** Try again up to three times on network errors and rate limits, waiting longer each time.
- **Tool errors** go back to the model as text, so it can correct itself.
- **Endless loops.** Stop and ask you after 40 tool calls in one turn, or when the same call fails three times.
- **Crashes.** Every message is written to disk before the next step, so a chat continues where it stopped.

[Pi](https://github.com/earendil-works/pi) is a good open-source reference for these parts. The harness does not depend on it.

## Tools

A Hubert command becomes a tool when it says how far the agent may go. Its name, arguments and description are sent to the model as they are.

```scheme
(define-command (archive-mail query)
  "Archive all mail matching QUERY."
  #:ai 'ask
  (for-each archive (q 'mail query)))
```

| `#:ai` | Meaning | Examples |
| --- | --- | --- |
| `free` | Runs at once | search, read a buffer, open a file |
| `ask` | You confirm first | send mail, delete, run a shell command |
| `never` | The agent does not know it exists | anything with passwords |

A command without `#:ai` is `never`. Hubert makes this check itself, on every call.

**Keep the list short.** Start with about ten tools: read, propose an edit, open, search, shell, web page, update the brief, start a job, ask you a question, and `eval`.

### One tool for many questions

`eval` runs short Guile programs in [Guile’s sandbox](https://www.gnu.org/software/guile/manual/html_node/Sandboxed-Evaluation.html), with limits on time and memory. It sees `q` and other read-only functions, so one program replaces many separate calls:

```scheme
(map title (q 'notes (field 'tags "guix") (since "30d")))
```

### Extending the system

The agent can write new commands. It shows you the Guile code, you try it in the running editor, and it goes into `init.scm` when you accept it. The agent cannot set or change `#:ai` on any command.

For the machine itself, it proposes a change to `system.scm` or `home.scm`. Guix builds it, you see what would change, and you run the switch. A bad change is rolled back.

## Working together

These make the agent feel like a partner in the editor. They are in build order, and the first three matter most.

1. **It sees what you see.** Each message carries your cursor, selection and visible buffers, so “this” means what you expect. Add notes, files or mail with the picker.
2. **Edits are proposals.** Changes appear as a diff in the live buffer. Accepting one is a single undo step. If you edit a proposal first, the agent is told what you changed.
3. **It has its own cursor.** You see where it reads and types, in its own colour, while you work elsewhere.
4. **You interrupt by typing.** What you write while it works is added after the current tool call. A stop key ends the turn at once.
5. **It can point.** It opens a file in a window beside yours and highlights the lines it means.
6. **Comments are a conversation.** A line such as `;; ai: why is this slow?` gets its answer in place.
7. **It is quiet otherwise.** No pop-ups and no unasked suggestions, only a sign in the status line.

## Notebooks

A notebook is a folder in `~/chats` that mirrors one of your own folders.

```text
~/chats/projects/hubert/
├── brief.org        what matters now, one page at most
├── tasks.org        the folder's tasks, edited by you and the agent
├── inbox.org        notes from other notebooks, read at the next turn
├── current.scm      the chat, one message per line
├── jobs/            background jobs started here
└── old/             archived chats, still searchable
```

Briefs, tasks and the inbox are Org, because Markdown is not powerful enough for them. `~/chats` is a git repository, committed after every finished piece of work.

A notebook appears the first time you talk to the agent in a folder. Inside a project it belongs to the project’s top folder. Everything else shares one notebook for your home folder.

### The brief

The brief holds what the agent needs to pick up the work, not everything that was said.

```org
#+TITLE: Hubert
#+RELATED: schemium, page, schemer
#+MODEL: openai/gpt-5.2
* Goal
Move the picker from Chez to Guile.
* State
Filtering works, the preview does not.
* Decided
Prompts instead of callbacks, because `pick` must suspend.
* Next
Fix the preview, then run the picker tests.
* Open
Keep the old fuzzy matcher?
```

- `#+RELATED:` names related projects. A new chat starts from its brief, its open tasks and the first lines of the related projects’ briefs.
- `#+MODEL:` is the model of the folder’s chats; `agent-model` changes it.

- The agent updates it when a piece of work is finished, when you leave the folder after changes, and before a chat is archived.
- You can edit it like any note. Your version wins.
- It is limited to one page. Old items are dropped, since the chats still hold them.

### Notes between notebooks

The agent (or you) leaves a note for another project in its `inbox.org`, an Org heading marked TODO. That project’s chat reads new notes with its next message and marks them DONE.

### Changing folder

| Situation | What is loaded |
| --- | --- |
| You come back and the chat is short | Brief and the same chat |
| The chat is long, or older than a few days | Brief and a new chat; the old one is archived |
| A detail is missing | The agent searches old chats with `q` |
| You ask about everything (“what is open?”) | The briefs of all folders |

Work that is running when you leave a folder continues.

### Keeping it tidy

There is little to manage, because each folder has one brief and one current chat. When you move or rename a folder in Hubert, its notebook moves too. When two folders are merged, the agent writes one brief from both and shows it to you. Nothing is deleted without you.

## Token use

Small chats are what saves tokens. The model remembers nothing between calls, so the full context is sent with every message, whether you change folder or not.

Providers give a discount on text they still hold from the last call. For current GPT models, [OpenAI’s guide](https://developers.openai.com/api/docs/guides/prompt-caching) says:

- Reading held text costs a tenth of the normal input price, or less.
- Storing it costs 1.25 times the normal price for at least 30 minutes, or 2.5 times for 12 hours.
- It works only when the beginning of the request, at least 1,024 tokens, is exactly the same.

So the order of the context is fixed, with the steady parts first:

1. instructions
2. tools, always in the same order
3. the brief as it was when the chat started
4. the chat, only ever added to
5. cursor, selection and time, with the newest message

**Shortening a chat.** At 60,000 tokens (a setting), the agent updates the brief, archives the chat and starts a new one with the brief and the last few messages. This loses the discount once and makes every later message cheaper.

**Large results stay out.** A tool result over about 2,000 tokens is saved as a file, and the model gets the first lines and the path.

The status line shows the tokens and cost of the current chat. A monthly limit stops new requests until you raise it.

## Background jobs

A job is a small conversation that works on one task while you do something else. Start one with a key, by asking for it, or in Scheme:

```scheme
(start-job "Fix the failing picker tests"
           #:folder "~/projects/hubert"
           #:done-when "All picker tests pass"
           #:budget 2.00)          ; dollars
```

1. **It starts from the brief and the task,** not from your chat.
2. **It gets its own copy of the project,** a git worktree made from your current state, uncommitted changes included. It cannot collide with you or another job.
3. **It works alone.** Shell commands need no permission inside its container, because they only touch the copy. For any other decision or permission, it waits and shows a sign in the status line.
4. **It returns a short report and a diff.** You accept all, part or none. If you changed the same lines meanwhile, Hubert shows the conflict.
5. **One line goes into the brief** when you accept it, so the folder’s notebook knows.

Jobs are a kind, so `q jobs` lists them. Open shows the conversation, and Delete stops the job.

**Limits:** three jobs at once, a budget for each, and no job may start another. A job costs about as much as doing the task in a chat, so three jobs cost about three times as much.

**Folders without git** get a plain copy if they are small. Otherwise the job may only read.

### Helpers for big reading jobs

The agent may start a read-only job itself, such as “find every place that calls `pick` in these 200 files”. The helper reads, returns a short answer and is gone. This keeps thousands of lines out of your chat. It counts towards the limit of three.

## Two models

| Material | Model |
| --- | --- |
| Code, notes and general work | GPT, through OpenAI’s API |
| Mail and anything marked confidential | An open model at a TEE provider |

A label decides which model may see something. You set it per kind or per folder:

```scheme
(confidential! (kind 'mail) (folder "~/notes/health"))
```

- **Opening confidential material moves you to the confidential side.** A GPT chat cannot read it. The agent says so and offers a chat on the TEE model.
- **The label sticks.** Chats, briefs, jobs and reports made from confidential material are confidential too. Otherwise a summary could carry a mail’s content to GPT.
- **“What is open?” on GPT** lists confidential folders by name only.
- **Only you can remove a label,** for one text at a time and after seeing it.
- **Hubert checks the provider’s proof before sending.** A TEE provider can prove which hardware and code is running. If the check fails, nothing is sent.

The same harness serves both. Only the model adapter differs.

## Limits and safety

The model only ever asks. Hubert decides and acts.

- **Passwords do not exist for the agent.** The `pass` kind is missing from its `q`, and `~/pass` is blocked in every tool.
- **Shell commands run in a Guix container** that holds only the current project and has no network unless you allow it.
- **After reading mail or a web page,** every action that sends, deletes or goes online needs your yes, even if it is normally `free`. Such text can carry hidden instructions.
- **Confirmations show the real action:** the full command, the recipient, the number of files. Not the agent’s description of it.
- **It stays in its folder.** Editing outside the current project needs your yes.
- **You see what leaves the machine.** Each chat shows its model and what was sent.
- **API keys** are read from `~/pass` when the harness starts. They are never written to a file or put into a chat.

## Build order

The first step needs no editor at all, so it can start now. Background jobs (step 7) were moved up, after step 5.

| Step | Build | Done when |
| --- | --- | --- |
| 1 | The loop as a Guile script, with GPT and one tool that reads a file | It answers a question about a file and survives a lost connection |
| 2 | A chat buffer in Hubert that streams answers and sends your selection | You ask about selected code without leaving the editor |
| 3 | `eval` with read-only `q`, and `#:ai` on commands | It finds a note, and cannot find a password |
| 4 | Edits as proposals, its own cursor, interrupting | You both edit one buffer, and one undo removes an accepted change |
| 5 | Briefs and one chat per folder | You return after three days and continue without explaining anything |
| 6 | Commands that ask, and shell in a container | A test page with hidden instructions gets nothing sent or deleted |
| 7 | Background jobs | Two jobs and you change one project at once, and all three results merge |
| 8 | TEE model and labels | A test phrase from a mail never appears in a request to GPT |

The agent reads real mail only after step 8.

**Maybe later:** agents that give each other work, with parents, children and reviews. Jobs and briefs cover most of the need. Anthropic reports that [teams often build this where one agent would do better](https://claude.com/blog/building-multi-agent-systems-when-and-how-to-use-them).

## Open decisions

- [ ] **Which TEE provider and model?** Compare a few on [this list](https://confidentialinference.net/). Test tool calls, and check that Hubert can verify the proof itself.
- [ ] **Does streaming over HTTPS work well from Guile?** Step 1 answers this. If not, let Hubert’s Rust side make the connection and pass the text on.
- [ ] **Which folders are confidential besides mail?**
- [ ] **What monthly limit do you want?**

The numbers in this document (40 tool calls, 60,000 tokens, three jobs) are starting values to adjust in use.

## Sources

- [OpenAI: prompt caching](https://developers.openai.com/api/docs/guides/prompt-caching)
- [Guile manual: sandboxed evaluation](https://www.gnu.org/software/guile/manual/html_node/Sandboxed-Evaluation.html)
- [Anthropic: when to use multi-agent systems](https://claude.com/blog/building-multi-agent-systems-when-and-how-to-use-them)
- [Pi, open-source agent](https://github.com/earendil-works/pi)
