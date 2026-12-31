# The switch from pi-one

Once, to start every project's notebook from what pi-one knew:

```sh
nix run ~/Sync/Code/schemer -- --import-pi --dry-run   # what it would write
nix run ~/Sync/Code/schemer -- --import-pi
```

For each of pi-one's nodes with a folder (`~/.pi/hub/graph.sqlite`) the
notebook of that folder gets a `brief.org` from the node's summary (in
Goal, State, Decided, Next, Open), its decisions and preferences that
still hold, the last words of its newest session and its five recent
sessions (as links); `#+RELATED:` from the graph's edges, parents and the
projects its summaries name; `#+PRIVATE: t` for a private node. Its open
tasks from `~/.pi/hub/tasks/SLUG.org` go into `tasks.org` as they are,
and notes never delivered into `inbox.org`. Files that exist are left
alone, so a second run changes nothing. Nodes in one project share its
notebook; a folder that is not a project gets one of its own. The home
node (private in pi-one) is left out. At the end it prints the
`(private! ...)` line for pi-one's private nodes and folders, and
commits `~/chats`. Nothing of pi-one is used after that.
