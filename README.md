# maki-autojournal

A [Maki](https://maki.sh) package that keeps a work journal. Hooks note which sessions were active. `/journal` then summarises them into one tagged Markdown file per day and maintains a list of unfinished work and open decisions.

The hooks never call a model. Nothing is written to the journal until you run `/journal`, which covers every session active since the last run, in all projects, including closed ones.

`/journal status` shows how many sessions are waiting, how many items are open and whether a run is in progress. It calls no model and changes nothing.

## Install

Requires Maki 0.8.2 or newer. From Git, in `~/.config/maki/init.lua`:

```lua
maki.pack.add({ "https://github.com/dwink/maki-autojournal" })
```

From a local checkout, run `just link`, then `/reload`. `just unlink` undoes it.

## Options

```lua
maki.setup({
  plugins = {
    ["maki-autojournal"] = {
      notes_root = "~/Documents/ekphos",
      folder = "autojournal",
      model = "compaction",
      max_digest_chars = 60000,
    },
  },
})
```

| Option | Default | Meaning |
|---|---|---|
| `notes_root` | `~/Documents/ekphos` | Your notes folder. `"ekphos"` uses `notes_dir` from `~/.config/ekphos/config.toml` |
| `folder` | `autojournal` | Folder in `notes_root` that holds the journal |
| `model` | `compaction` | `compaction` uses your compaction model (press `$` on a row in `/model` to pick it), or the focused session's model when none is set. `session` uses the focused session's model. Anything else is a model spec |
| `max_digest_chars` | `60000` | Most transcript bytes sent per day and session. Assistant text is trimmed first |

Changing the folder does not move an existing journal. Move the old folder yourself, including `.autojournal/`, before the next `/journal`.

## Output

| File | Content | Your edits |
|---|---|---|
| `2025-01-31.md` | One block per session active that day | Text outside the `aj:begin` / `aj:end` markers is kept. `date` and `tags` in the frontmatter are regenerated |
| `open/<project>.md` | What is still open in one project. The file is removed when nothing is. Each line is a `- [ ] #task` checkbox, which ekphos indexes as a task | Tick a box to close the item on the next run. Other edits are lost |
| `.autojournal/items.json` | Source of truth for open items | Do not edit |

"Left open" in a day file lists what was still open at the end of that day. An item closed the same day, by a tick or by the model, is removed from it on the next `/journal`. An item closed on a later day stays. The files in `open/` have the current status.

The model only sees the chat, so it cannot tell when you finish something elsewhere. Tick those items yourself.

Activity and cursor records live in `autojournal/` in Maki's state directory.

## Privacy

Digests hold your messages, the agent's replies, shell commands and edited file paths, including files edited by subagents. They go to the provider of the chosen model, which may differ from the session's. The prompt forbids copying secrets into the journal, but nothing removes them from the digest. On macOS, `~/Documents` may sync to iCloud.

## Limits

- Sessions with no activity since the install are not included. Resuming one brings in all its days.
- Messages saved by Maki versions that did not record a timestamp are skipped.
- A session deleted before `/journal` runs is reported once and skipped.
- Turns undone by a rewind are left out. A day journaled before the rewind keeps them until it is summarised again.
- Closing the chat that ran `/journal`, or running `/new` in it, stops the run. Finished days are kept. Run `/journal` again for the rest.
- ACP sessions fire no turn events, so they are not tracked.
- Projects are named after the last part of their path, so two folders with the same name share one list.

## Development

`just test` runs the tests with plain `lua` and a fake `maki`.
