# rex-annotate

[![Demo: annotating a Claude Code reply in Rex](https://cap.so/api/video/og?videoId=ypt4jsdpmk0m7t9&)](https://cap.so/s/ypt4jsdpmk0m7t9)

Annotate terminal output in [Rex](https://www.superlogical.com/rex), then hand all your notes to a coding agent at once.

Agents ask several things at once and bury decisions in long replies. With rex-annotate you answer each one in place: select the sentence, pick **yes** / **no** / **explain this to me**, or type your own note. Then send every answer back in a single paste.

Say your agent replies:

```
⏺ I found three ways to fix the flaky login test:
  1. Retry the request up to 3 times.
  2. Mock the auth server in the test.
  3. Increase the timeout from 5s to 30s.
  I'd go with option 2. I also bumped axios to 1.8.0 while I was in there.
  Should I update the other 12 tests that use the same pattern?
```

You select four sentences and answer each one. `cmd+shift+enter` pastes this into the agent's prompt:

```
Annotations on the output above:

1. > Mock the auth server in the test.
   yes

2. > I also bumped axios to 1.8.0 while I was in there.
   no — revert that, keep this change to the test fix

3. > Increase the timeout from 5s to 30s.
   explain this to me

4. > Should I update the other 12 tests that use the same pattern?
   yes, but in a separate PR
```

## Install

```sh
curl -o ~/.config/rex/annotate.lua https://raw.githubusercontent.com/alecharmon/rex-annotate/main/annotate.lua
echo 'require("annotate").setup()' >> ~/.config/rex/init.lua
rex config reload
```

## Use

| Key | Action |
| --- | --- |
| `cmd+shift+m` | Toggle annotate mode |
| `cmd+shift+a` | Annotate the copied text |
| `cmd+shift+enter` | Paste all annotations into the focused pane |
| `cmd+shift+c` | Copy all annotations to the clipboard |
| `cmd+shift+r` | Review the list, untick any to drop |
| `cmd+shift+e` | Switch annotate mode between the popup and the editor |

Also in the command palette, unbound by default: **Edit a Note** (change or delete one), **Drop Newest Note** (undo), and **Show What Would Be Pasted**.

**Annotate mode:** press `cmd+shift+m`. An **ANNOTATE MODE** pane opens beside the current one and lists your annotations as you add them, newest at the bottom, trimmed to fit the pane. Select text in any pane, and the prompt opens as soon as you let go. While the prompt is open, the pane shows the selection. Select more text while a prompt is open and it waits its turn. Press **Enter** or **Ctrl-C** in the pane, or `cmd+shift+m` again, to copy every annotation to the clipboard and close it (set `copy_on_stop = false` to keep them pending instead). There is only ever one annotate pane: pressing the key in another session turns the existing one off.

**Popup or editor:** annotate mode asks for each note in the palette popup: quick answers and one-line notes. For longer thoughts, press `cmd+shift+e` to switch to the editor. Each selection then opens your editor in a large floating window over your panes, with the selection quoted at the top and the cursor on a blank line below it. Write your note, save and quit (or press `ctrl-s`), and it's added. With `nvim` the editor starts clean, without your config or plugins: no line numbers or status line, and the selection is drawn above your note where it can't be edited or deleted. Set `editor_ui = false` to use your own nvim config instead. Quit without writing anything to skip the selection. Press `cmd+shift+e` again to go back to the popup. Your choice is kept across reloads. The editor is `$VISUAL`, `$EDITOR`, `nvim`, `vim` or `nano`, whichever is found first, or set `editor`. Panes on a remote Rex server always use the popup, because the note file lives on this machine.

To give the editor its own key, bind the mode action with an input:

```lua
rex.bind("alt+cmd+e", "annotate_mode", { input = "editor" })
```

Quotes are cleaned before they're stored: colors and other escape codes are dropped, trailing spaces are cut, and the indent every line shares is removed, so an agent's indented reply pastes flush left.

**Without the mode:** copy some text with `cmd+c`, then press `cmd+shift+a`.

When you're done, press `cmd+shift+enter` in the agent's pane. The text is pasted but not sent, so you can edit it first. (Programs that don't turn on bracketed paste, such as a bare `sh`, will run each line instead.) Pasting or copying empties the list.

Every action is also in the command palette, under **Annotate**.

Annotate mode works in panes on remote Rex servers too. Selections inside programs that handle the mouse themselves, such as Claude Code or vim, are picked up through their clipboard copy.

## Configure

Every key and every canned response can be changed. Set a key to `false` to leave it unbound. For example, to answer code reviews faster and drop the copy key:

```lua
require("annotate").setup{
  keys = { mode = "alt+cmd+a", copy = false, undo = "cmd+shift+z" },
  verdicts = { "looks good", "change this", "explain this to me", "out of scope", "add a test" },
  header = "Review notes:",
}
```

To write the paste yourself, pass `format`, a function from the list of `{ quote = ..., note = ... }` to a string.

The defaults:

```lua
require("annotate").setup{
  keys = {
    mode = "cmd+shift+m",
    add = "cmd+shift+a",
    paste = "cmd+shift+enter",
    copy = "cmd+shift+c",
    review = "cmd+shift+r",
    edit = false,   -- change or delete one annotation
    undo = false,   -- drop the newest annotation
    input = "cmd+shift+e", -- switch between the popup and the editor
  },
  verdicts = { "yes", "no", "explain this to me", "not sure" },
  header = "Annotations on the output above:", -- false for none
  format = nil,          -- function(items) -> string
  paste_on_stop = false, -- stopping with the mode key also pastes into the focused pane
  copy_on_stop = true,   -- stopping copies the notes and clears the list
  input = "popup",       -- or "editor"
  editor = nil,          -- "nvim", or an argv like { "vim", "-u", "NONE" }
  rex = nil,             -- path to the rex binary, if it isn't found on its own
}
```

Pending annotations are kept in `$XDG_STATE_HOME/rex-annotate.json` (default `~/.local/state`), so they survive `rex config reload`. Agents can read that file too. Writes are atomic, and a damaged file is moved aside to `rex-annotate.json.corrupt` instead of breaking every action.

Scripts can add annotations without the prompt:

```sh
rex do annotate_add quote="tests passed" note="yes"
```

## How it works

Config actions can't hear Rex events, so annotate mode starts a small `rex do` watcher on the machine running your config. The watcher connects to the server that holds the focused pane and listens for selections there. Each selection goes to the `annotate_add` action as JSON on stdin, so large selections don't hit argument-length limits. The prompt runs in the background, so the watcher keeps drawing and keeps watching the pane while you answer.

The side pane is display-only: a raw `cat` the watcher draws into, so it runs on any host. Everything drawn there is stripped of control characters first, because the pane reads its display as input and a stray `^C`, `^Z` or carriage return in a quote would close or freeze it.

`rex-annotate.mode.json` names the pane and the watcher that own annotate mode. The watcher stops when the pane exits, when the pane disappears, or when that file stops naming it. That means a closed session or a second annotate pane never leaves an orphaned watcher prompting on every selection.

## Limits

- The prompt opens in the command palette, not next to the selection. Rex can't place prompts anywhere else.
- Annotated text isn't highlighted in the terminal. Rex has no API for that.
- `cmd+shift+a` reads the clipboard with `pbpaste`, `wl-paste` or `xclip` on the machine running the Rex server.

## Development

The pure helpers (cleaning, clipping, formatting) have tests that run in plain LuaJIT and in Rex's own Lua 5.1:

```sh
luajit tests/annotate_test.lua
rex do tests/annotate_test.lua root="$PWD"
```

Rex's Lua miscompiles some expressions that mix `and`/`or` with `..`, so `annotate.lua` keeps them apart. Run the tests under `rex do` after changing string-building code.

## License

MIT
