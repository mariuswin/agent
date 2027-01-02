# Notebooks

A notebook is a folder under `~/chats` that mirrors one of yours:

| File | What |
| --- | --- |
| `brief.org` | What matters now, one page at most. `#+RELATED:` names related projects, `#+MODEL:` the model |
| `tasks.org` | Tasks, Org headings: `TODO NEXT WAITING \| DONE CANCELLED` |
| `inbox.org` | Notes from other notebooks or from you; a `* TODO` heading is unread |
| `current.scm` | The chat |
| `old/` | Archived chats |

Hubert’s chat page belongs to its window. When you reopen the page it
starts with an empty prompt. Schemer still loads the notebook’s saved
conversation for the next turn. Run `agent-notebook` from the project
to find `current.scm` and earlier conversations in `old/`.

A folder uses the notebook of the nearest folder above it (or itself)
that has a brief, is private, or is a project's top folder (`.git`, a `.jj` directory, or both);
everything else uses the home notebook `~/chats`. So a folder that is not
a project gets a notebook of its own when you write its `brief.org`.

- **A chat starts from the brief:** its first message holds the brief,
  the open tasks, and the first lines of the related projects' briefs (a
  private project by name only). It stays the same for the whole chat, so
  the prompt cache keeps working.
- **The agent updates the brief** with `edit-notebook` when a piece of
  work is finished, and on its own (a short turn with only that tool)
  when you ask in another folder after it worked here, and before a chat
  is archived. Its edits must match the text as it is, so yours win; a
  brief over one page (60 lines) is refused.
- **Chats stay small:** a chat over 60,000 tokens is archived to `old/`
  and continued with the brief and up to four text excerpts. Each question
  keeps at most one answer so progress updates cannot crowd it out. Each
  excerpt is limited to 4,000 characters. After three days of inactivity
  a fresh chat starts from the brief.
- **Notes:** `leave-note` writes into another project's `inbox.org`. That
  chat reads new notes with its next message and marks them DONE. A
  private chat leaves no notes outside private folders.
- **History:** `~/chats` is a git repository (made the first time),
  committed after every turn and brief update. `results/` stays out.
- **Costs:** each request is a line in `~/chats/costs/YYYY-MM.scm`, with
  its tokens and dollars. Local servers cost nothing and OpenRouter says
  what a request cost; other prices come from `agent-prices`, and a model
  without one counts tokens only (the status line shows `+?`). At the
  monthly limit no more requests go out.
- **Private folders** (`private!`, `AGENT_PRIVATE`, or `#+PRIVATE: t` in
  a brief) are notebooks of their own whose chats use only the trusted
  model; `agent-model` cannot change that, and the agent cannot remove
  the `#+PRIVATE:` line. Other chats see a private project by name only in
  their brief's related lines; in Hubert a guard (`add-agent-path-guard!`)
  keeps private folders and their notebooks from `read-file`,
  `propose-edit` and `q` while the chat is not private (the harness says
  at each turn whose chat it is), and the terminal's `read_file` refuses
  them too.
- **Open notebook files follow the harness:** Hubert re-reads an
  unmodified buffer whose file changed on disk, so a `brief.org`,
  `tasks.org` or `inbox.org` the harness wrote shows up where you have it
  open. In a buffer you changed, saving overwrites the harness's version.
