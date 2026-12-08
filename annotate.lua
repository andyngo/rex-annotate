-- rex-annotate: annotate terminal output, then hand the notes to an agent.
--
--   require("annotate").setup()            -- defaults below
--   require("annotate").setup{
--     keys = { add = "alt+a", copy = false },  -- false leaves a key unbound
--     verdicts = { "yes", "no", "why?" },
--   }
--
-- Select text, copy it (Cmd+C, or turn on Copy on Selection), press the add
-- key, then answer yes / no or type a note. Repeat. The paste key sends every
-- pending annotation into the focused pane as one paste; the copy key puts
-- them on the clipboard. Either one clears the list.
--
-- Rex runs Lua 5.1: no goto, no utf8 library, no integer division. Its
-- compiler also gets `(a and b..c or d) .. (e and f or g..h)` wrong, so this
-- file never mixes and/or with `..` in one expression.

local M = {}

M.defaults = {
  keys = {
    mode = "cmd+shift+m",       -- toggle annotate mode
    add = "cmd+shift+a",        -- annotate the copied text
    paste = "alt+cmd+enter",    -- paste all annotations into the focused pane (cmd+shift+enter is Rex's pane zoom)
    copy = "cmd+shift+c",       -- copy all annotations to the clipboard
    review = "cmd+shift+r",     -- review / drop annotations
    edit = false,               -- change or delete one annotation
    undo = false,               -- drop the newest annotation
    input = "cmd+shift+e",      -- switch annotate mode between the popup and the editor
  },
  verdicts = { "yes", "no", "explain this to me", "not sure" },
  header = "Annotations on the output above:", -- first line of the paste; false for none
  format = nil,          -- function(items) -> string, to write the paste yourself
  paste_on_stop = false, -- stopping with the mode key also pastes into the focused pane
  copy_on_stop = true,   -- stopping copies the notes and clears the list; false keeps them
  input = "popup",       -- how annotate mode takes notes: "popup" (the palette) or "editor"
  editor = nil,          -- "nvim", or an argv like { "vim", "-u", "NONE" }; default $VISUAL, $EDITOR, nvim, vim, nano
  editor_ui = true,      -- nvim: run --clean with a minimal look and the quote read-only; false uses your config
  rex = nil,             -- path to the rex binary, if it isn't found on its own
}

-- Helpers shared by the config and the annotate-mode watcher. The watcher is a
-- separate `rex do` process, so these travel to it as source.
local SHARED = [==[
local H = {}

-- Drop terminal escapes and control characters, keeping \n and \t. Quoted
-- text then can't restyle or clear the panel, and can't send it keys: the
-- panel reads its display as input, where ^C, ^Z or \r would end it.
function H.sanitize(s)
  s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
  s = s:gsub("\27%][^\7\27]*\7", "")          -- OSC ... BEL
       :gsub("\27[%]P_%^X][^\27]*\27\\", "")  -- OSC / DCS / APC / PM / SOS ... ST
       :gsub("\27%[[0-?]*[ -/]*[@-~]", "")    -- CSI
       :gsub("\27[ -/]*[0-~]", "")            -- other escapes
       :gsub("\194[\128-\159]", "")           -- C1 controls, UTF-8 encoded
  s = s:gsub("%c", function(c)
    if c == "\n" or c == "\t" then return c end
    return ""
  end)
  return s
end

-- Cut s to at most width characters, ending with … when cut. Counts each
-- UTF-8 sequence as one character and never splits one.
function H.clip(s, width)
  if width < 2 then width = 2 end
  local n, i, len = 0, 1, #s
  while i <= len do
    local b = s:byte(i)
    local w = (b >= 0xF0 and 4) or (b >= 0xE0 and 3) or (b >= 0xC0 and 2) or 1
    if n == width - 1 and i + w - 1 < len then return s:sub(1, i - 1) .. "…" end
    n, i = n + 1, i + w
  end
  return s
end

function H.lines(s)
  local t = {}
  for line in (s .. "\n"):gmatch("(.-)\n") do t[#t + 1] = line end
  return t
end

return H
]==]

local H = assert((loadstring or load)(SHARED, "=annotate.shared"))()
M._H = H

-- Quotes as they came off the screen: escapes and controls dropped, trailing
-- spaces cut, blank lines trimmed from both ends, and the indent every line
-- shares removed (agents indent their replies; the paste shouldn't).
function M.clean(s)
  local lines = H.lines(H.sanitize(s))
  local indent
  for i, line in ipairs(lines) do
    line = line:gsub("%s+$", "")
    lines[i] = line
    if line ~= "" then
      local n = #line:match("^ *")
      if not indent or n < indent then indent = n end
    end
  end
  if not indent then return "" end
  local first, last = 1, #lines
  while lines[first] == "" do first = first + 1 end
  while lines[last] == "" do last = last - 1 end
  local out = {}
  for i = first, last do out[#out + 1] = lines[i]:sub(indent + 1) end
  return table.concat(out, "\n")
end

function M.clean_note(s)
  local out = {}
  for _, line in ipairs(H.lines(H.sanitize(s))) do out[#out + 1] = (line:gsub("%s+$", "")) end
  return (table.concat(out, "\n"):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- One block per annotation: the quoted text, then the note, both indented to
-- line up under the number.
function M.format(items, header)
  if header == nil then header = M.defaults.header end
  local out = {}
  for i, it in ipairs(items) do
    local pad = string.rep(" ", #tostring(i) + 2)
    local lines = {}
    for j, line in ipairs(H.lines(it.quote)) do
      local lead, body = pad, "> " .. line
      if j == 1 then lead = i .. ". " end
      if line == "" then body = ">" end
      lines[#lines + 1] = lead .. body
    end
    if it.note ~= "" then
      for _, line in ipairs(H.lines(it.note)) do
        if line ~= "" then line = pad .. line end
        lines[#lines + 1] = line
      end
    end
    out[#out + 1] = table.concat(lines, "\n")
  end
  local head = ""
  if header and header ~= "" then head = header .. "\n\n" end
  return head .. table.concat(out, "\n\n") .. "\n"
end

-- State ------------------------------------------------------------------

-- A JSON file, not Lua state, so notes survive `rex config reload`, and the
-- watcher and agents can read them.
local DIR = os.getenv("XDG_STATE_HOME") or (os.getenv("HOME") .. "/.local/state")
local STATE = DIR .. "/rex-annotate.json"
local MODE = DIR .. "/rex-annotate.mode.json" -- which panel and watcher own annotate mode
local PREFS = DIR .. "/rex-annotate.prefs.json" -- popup or editor, kept across reloads

local function read_json(path)
  local f = io.open(path)
  if not f then return nil end
  local raw = f:read("*a")
  f:close()
  local ok, v = pcall(rex.json.decode, raw)
  if ok and type(v) == "table" then return v end
  return nil, raw
end

local dir_ready = false
-- Write to a temp file and rename it over the old one, so a reader (the
-- watcher polls) never sees a half-written file.
local function write_file(path, data)
  if not dir_ready then
    rex.exec({ "mkdir", "-p", DIR })
    dir_ready = true
  end
  local tmp = path .. ".tmp"
  local f = assert(io.open(tmp, "w"))
  f:write(data)
  f:close()
  assert(os.rename(tmp, path))
end

-- Ids only need to be unique within the list, so check against it. Every
-- `rex do` is a fresh Lua state, so a seeded random alone would repeat.
local counter = 0
local function new_id(items)
  local taken = {}
  for _, it in ipairs(items or {}) do
    if type(it) == "table" and it.id then taken[it.id] = true end
  end
  local id
  repeat
    counter = counter + 1
    id = ("%x-%d"):format(os.time(), counter)
  until not taken[id]
  return id
end

-- For the mode file: must differ from any earlier run's token.
local function new_token()
  return ("%x-%s-%d"):format(os.time(), tostring({}):match("(%x+)$") or "0", math.floor(os.clock() * 1e6))
end

local function save_items(items)
  -- encode turns an empty table into {}, keep it an array
  write_file(STATE, #items == 0 and "[]" or rex.json.encode(items))
end

local function load_items()
  local v, raw = read_json(STATE)
  if not v then
    if raw and raw:match("%S") then
      os.rename(STATE, STATE .. ".corrupt")
      rex.log("warn", "annotate: " .. STATE .. " wasn't valid JSON, moved it to " .. STATE .. ".corrupt")
    end
    return {}
  end
  local items, fixed = {}, false
  for _, it in ipairs(v) do
    if type(it) == "table" and type(it.quote) == "string" and type(it.note) == "string" then
      if not it.id then it.id = new_id(v); fixed = true end
      items[#items + 1] = it
    else
      fixed = true
    end
  end
  if fixed then save_items(items) end -- give older entries ids, drop broken ones
  return items
end

-- Clipboard --------------------------------------------------------------

-- These run where the Rex server that loaded this config runs.
local READERS = { { "pbpaste" }, { "wl-paste", "-n" }, { "xclip", "-o", "-selection", "clipboard" }, { "xsel", "-ob" } }
local WRITERS = { { "pbcopy" }, { "wl-copy" }, { "xclip", "-selection", "clipboard" }, { "xsel", "-ib" } }

local function first_ok(cmds, opts)
  for _, argv in ipairs(cmds) do
    local r = rex.exec(argv, opts)
    if r and r.ok then return r end
  end
end

-- Annotate mode ----------------------------------------------------------

-- Config actions can't hear events, so annotate mode starts a `rex do` watcher
-- on this machine (where the actions and the list live), connected to the
-- server that holds the pane, local or remote. The side panel is a dumb
-- display: a raw `cat` the watcher writes into, so it runs on any host.
local T = "com.superlogical.terminal"
local LABEL = "annotate"
-- Enter is the interrupt key and Ctrl-C the quit key: either ends cat. Output
-- keeps \n -> \r\n, so the watcher never sends a bare \r (= Enter).
local DISPLAY = { "/bin/sh", "-c",
  "stty raw -echo isig opost onlcr intr '^M' quit '^C'; printf '\\033[2mstarting annotate mode…\\033[0m'; exec cat" }

local NVIM_UI = [==[
-- rex-annotate's note editor for Neovim, run with `nvim --clean -S <this> <note file>`.
-- The note file holds only the note. The selection is read from
-- <note file>.quote and drawn above line 1 as virtual lines: always in view
-- at the top, never part of the text, so it can't be edited or deleted.
local o = vim.opt
o.number, o.relativenumber, o.cursorline = false, false, false
o.signcolumn, o.foldcolumn, o.statuscolumn = "no", "0", ""
o.laststatus, o.showtabline, o.ruler, o.showcmd, o.showmode = 0, 0, false, false, false
o.fillchars = { eob = " " }
o.wrap, o.linebreak, o.breakindent = true, true, true
o.swapfile, o.undofile, o.shada = false, false, ""
o.mouse = "a"
o.shortmess:append("IFWcs")
o.termguicolors = true

local file = vim.api.nvim_buf_get_name(0)
local f = io.open(file .. ".quote")
local quote = f and f:read("*a") or ""
if f then f:close() end

-- Word-wrap one line to width display cells, keeping its indent.
local function wrap(line, width, out)
  local indent = line:match("^%s*")
  local cur = ""
  for word in line:gmatch("%S+") do
    while vim.fn.strdisplaywidth(indent .. word) > width do -- a word wider than the window
      local cut = vim.fn.strcharpart(word, 0, width - vim.fn.strdisplaywidth(indent))
      if cur ~= "" then out[#out + 1] = indent .. cur; cur = "" end
      out[#out + 1] = indent .. cut
      word = vim.fn.strcharpart(word, vim.fn.strchars(cut))
    end
    local next = cur == "" and word or (cur .. " " .. word)
    if cur ~= "" and vim.fn.strdisplaywidth(indent .. next) > width then
      out[#out + 1] = indent .. cur
      cur = word
    else
      cur = next
    end
  end
  out[#out + 1] = indent .. cur
end

local ns = vim.api.nvim_create_namespace("rex_annotate")
local mark, virt
local function place()
  mark = vim.api.nvim_buf_set_extmark(0, ns, 0, 0, { id = mark, virt_lines = virt, virt_lines_above = true })
end
local function draw()
  local width = math.max(10, vim.api.nvim_win_get_width(0) - 3)
  local lines = {}
  for _, line in ipairs(vim.split(quote, "\n", { plain = true })) do wrap(line, width, lines) end
  local max = math.max(3, vim.o.lines - 8)
  virt = {}
  for i, l in ipairs(lines) do
    if i > max then
      virt[#virt + 1] = { { "  … " .. (#lines - max) .. " more lines", "Comment" } }
      break
    end
    virt[#virt + 1] = { { "▎ ", "Special" }, { l, "Comment" } }
  end
  virt[#virt + 1] = { { "" } }
  place()
  vim.fn.winrestview({ topline = 1, topfill = #virt })
end

local function hint()
  vim.api.nvim_echo({ { "ctrl-s or :wq adds the note  ·  :q! skips it", "Comment" } }, false, {})
end

for _, mode in ipairs({ "n", "i" }) do
  vim.keymap.set(mode, "<C-s>", "<Cmd>wq<CR>")
end
vim.api.nvim_create_autocmd("VimResized", { callback = function() draw() end })
-- a line opened above the first one would carry the quote down with it
vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { callback = function()
  local pos = vim.api.nvim_buf_get_extmark_by_id(0, ns, mark, {})
  if pos[1] ~= 0 then place() end
end })
draw()
vim.cmd.startinsert()
vim.schedule(hint)
]==]
local NVIM_UI_PATH = DIR .. "/rex-annotate-nvim.lua"
M._nvim_ui = NVIM_UI

local WATCHER = "local H = (function()\n" .. SHARED .. "\nend)()\n" .. [==[
-- Started by the server, so there's no REX_BLOCK: block calls name the session.
local A = rex.args
local SESSION, PANEL, TOKEN, REX = A.session_id, A.panel, A.token, A.rex
local queue = {}      -- selections waiting for a note: { text, session }
local inflight        -- the note being taken: { kind = "popup", h, item } or { kind = "editor", block, session, file }
local current         -- its selection, shown in full in the panel
local last, shown, done = nil, false, false
local prev, prev_at = nil, 0
local hold_until = 0  -- after a busy palette, wait before asking again
local notes = 0

local function read(path)
  local f = io.open(path)
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- A short log of what the watcher saw and what each note returned, for when
-- annotate mode misbehaves: rex-annotate.log next to the list.
local logf = io.open(A.log, "w")
local function log(...)
  if not logf then return end
  local parts = { os.date("%H:%M:%S") }
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
  logf:write(table.concat(parts, " "), "\n")
  logf:flush()
end

local function draw(s)
  return rex.block.call(T, "write", { session_id = SESSION, block_id = PANEL, data = s })
end

-- "mine", "stop" (the mode key asked us to stop), or "gone" (another panel
-- took over, or the file was removed).
local function ownership()
  local ok, m = pcall(rex.json.decode, read(A.mode) or "")
  if not (ok and type(m) == "table" and m.token == TOKEN) then return "gone" end
  if m.stop then return "stop" end
  return "mine"
end

local function block_alive(session, block)
  local r = rex.session.list_blocks{ session_id = session }
  if not r then return true end -- can't tell; a later check will
  for _, b in ipairs(r.blocks or {}) do
    if b.block_id == block then return true end
  end
  return false
end

-- "popup" or "editor". The editor needs the note file on this machine, so a
-- panel on a remote server always uses the popup.
local function input_mode()
  if A.remote or not A.editor then return "popup" end
  local ok, p = pcall(rex.json.decode, read(A.prefs) or "")
  if ok and type(p) == "table" and (p.input == "editor" or p.input == "popup") then return p.input end
  return A.input
end

local function stop(copy)
  if done then return end
  done = true
  log("stop", "copy=" .. tostring(copy))
  if copy then rex.exec({ REX, "do", "annotate_copy" }) end
  if ownership() ~= "gone" then os.remove(A.mode) end
  draw("\3") -- ends the panel if it's still open
  rex.stop(0)
end

local function quoted(text, width, max)
  local out, ls = {}, H.lines(text)
  for i, line in ipairs(ls) do
    if i > max then
      out[#out + 1] = "   \27[2m> … " .. (#ls - max) .. " more lines\27[0m"
      break
    end
    out[#out + 1] = "   \27[2m> " .. H.clip(line, width - 5) .. "\27[0m"
  end
  return out
end

local function render(force)
  local raw = read(A.state) or "[]"
  local r = rex.block.call(T, "size", { session_id = SESSION, block_id = PANEL })
  local cols, rows = (r and r.columns) or 80, (r and r.rows) or 24
  local mode = input_mode()
  local key = table.concat({ raw, current or "", #queue, cols, rows, mode }, "\0")
  if key == last and not force then return end
  local ok, items = pcall(rex.json.decode, raw)
  if not ok or type(items) ~= "table" then items = {} end

  local pending = #items .. " pending"
  if #queue > 0 then pending = pending .. ", " .. #queue .. " waiting for a note" end
  local input = "notes in the popup"
  if mode == "editor" then input = "notes in " .. A.editor_name end
  if A.input_key then input = input .. " · " .. A.input_key .. " switch" end
  if A.remote then input = "notes in the popup (remote pane)" end
  local out = {
    "\27[1;30;43m ● ANNOTATE MODE \27[0m",
    "\27[2mselect text anywhere to annotate\27[0m",
    "\27[2m" .. H.clip(A.hint, cols) .. "\27[0m",
    "\27[2m" .. H.clip(input, cols) .. "\27[0m",
    "",
    pending,
    "",
  }
  if current then -- the selection being annotated
    local title = "now annotating:"
    if inflight and inflight.kind == "editor" then title = "now annotating, in the editor:" end
    out[#out + 1] = "\27[1;33m" .. title .. "\27[0m"
    for _, l in ipairs(quoted(H.sanitize(current), cols, math.max(3, rows - #out - 6))) do out[#out + 1] = l end
    out[#out + 1] = ""
  end
  -- Newest annotations last; drop the oldest ones that don't fit.
  local blocks = {}
  for i, it in ipairs(items) do
    local note = H.sanitize(tostring(it.note)):gsub("%s*\n%s*", " ")
    local b = { ("%d. \27[1m%s\27[0m"):format(i, H.clip(note, cols - #tostring(i) - 2)) }
    for _, l in ipairs(quoted(H.sanitize(tostring(it.quote)), cols, 3)) do b[#b + 1] = l end
    b[#b + 1] = ""
    blocks[i] = b
  end
  local budget, first, used = rows - #out - 2, #blocks + 1, 0
  while first > 1 and used + #blocks[first - 1] <= budget do
    first = first - 1
    used = used + #blocks[first]
  end
  if first > 1 then
    out[#out + 1] = "\27[2m… " .. (first - 1) .. " earlier, review with the review key\27[0m"
    out[#out + 1] = ""
  end
  for i = first, #blocks do
    for _, l in ipairs(blocks[i]) do out[#out + 1] = l end
  end
  while out[#out] == "" do out[#out] = nil end

  local ok2, err = draw("\27[H\27[2J\27[3J" .. table.concat(out, "\n"))
  if not ok2 then
    if not shown then error("annotate: can't draw the panel: " .. tostring(err)) end
    return stop(A.copy) -- the panel is gone
  end
  shown, last = true, key
end

-- Hands a selection to annotate_add. With a note it just saves; without one
-- the action asks in the popup. detach: a process started in an event handler
-- is killed (SIGTERM) when the handler returns.
local function add(args)
  return rex.exec.start({ REX, "do", "annotate_add", "--args", "-", "--json" },
    { stdin = rex.json.encode(args), detach = true })
end

local function start_popup(item)
  local h, err = add({ quote = item.text })
  if not h then
    log("can't run annotate_add:", err)
    return false
  end
  log("popup started", #item.text .. " bytes")
  inflight = { kind = "popup", h = h, item = item }
  return true
end

local function open_editor(item, file, argv, comments)
  local r, err = rex.session.new_layer{
    session_id = item.session,
    bounds = { 0.12, 0.08, 0.76, 0.84 },
    focus = true,
    layout = { block = {
      flavor = "com.superlogical.terminal.shell",
      label = "annotate note",
      options = { shell = "none", command = argv },
    } },
  }
  if not (r and r.block_ids and r.block_ids[1]) then
    log("can't open the editor:", err)
    os.remove(file)
    os.remove(file .. ".quote")
    return false
  end
  log("editor started", r.block_ids[1])
  inflight = { kind = "editor", block = r.block_ids[1], session = item.session, file = file, comments = comments }
  return true
end

-- The note file: the selection as # lines, then a blank line, then the line
-- the cursor starts on. # lines are dropped when it's read back (like a git
-- commit message).
local function start_editor(item)
  notes = notes + 1
  local file = A.note_dir .. "/rex-annotate-note-" .. notes .. ".txt"
  local f = io.open(file, "w")
  if not f then
    log("can't write", file)
    return false
  end
  if A.nvim_ui then -- the note file starts empty; the editor shows the quote
    f:close()
    local q = io.open(file .. ".quote", "w")
    if q then q:write(H.sanitize(item.text)); q:close() end
    return open_editor(item, file, { A.editor[1], "--clean", "-S", A.nvim_ui, file }, false)
  end
  local body = { "# Write your note below. Save and quit to add it; quit without writing to skip.", "#" }
  local lines = H.lines(H.sanitize(item.text))
  for i, l in ipairs(lines) do
    if i > 200 then
      body[#body + 1] = "# > … " .. (#lines - 200) .. " more lines"
      break
    end
    body[#body + 1] = "# > " .. l
  end
  body[#body + 1] = ""
  body[#body + 1] = ""
  f:write(table.concat(body, "\n"), "\n")
  f:close()

  local argv = {}
  for _, a in ipairs(A.editor) do argv[#argv + 1] = a end
  -- vi-style editors and nano take +LINE: start on the empty last line
  local name = A.editor_name or ""
  if name == "nvim" or name == "vim" or name == "vi" or name == "nano" then argv[#argv + 1] = "+" .. #body end
  argv[#argv + 1] = file
  return open_editor(item, file, argv, true)
end


local function popup_done()
  local r = inflight.h:wait(1)
  log("popup finished", "code=" .. tostring(r and r.code), "stdout=" .. tostring(r and r.stdout), "stderr=" .. tostring(r and r.stderr))
  local ok, res = pcall(rex.json.decode, r and r.stdout or "")
  if ok and type(res) == "table" and res.status == "busy" then
    table.insert(queue, 1, inflight.item) -- the palette was in use; ask again soon
    hold_until = os.time() + 2
  end
  inflight, current = nil, nil
end

local function editor_done()
  local file = inflight.file
  local raw = read(file) or ""
  os.remove(file)
  os.remove(file .. ".quote")
  local keep = {}
  for _, l in ipairs(H.lines(raw)) do
    if not (inflight.comments and l:match("^#")) then keep[#keep + 1] = l end
  end
  local note = table.concat(keep, "\n")
  log("editor finished", #note .. " bytes")
  if note:match("%S") then add({ quote = current, note = note }) end
  inflight, current = nil, nil
end

-- One note at a time; the rest wait in the queue.
local function next_note()
  if inflight or done or #queue == 0 or os.time() < hold_until then return end
  local item = table.remove(queue, 1)
  current = item.text
  local ok = false
  if input_mode() == "editor" then ok = start_editor(item) end
  if not ok then ok = start_popup(item) end -- the editor failed: fall back
  if not ok then current = nil end
  render(true)
end

local ticks = 0
local function tick()
  if done then return end
  ticks = ticks + 1
  local own = ownership()
  if own ~= "mine" then return stop(own == "stop" and A.copy) end
  if ticks % 4 == 0 and not block_alive(SESSION, PANEL) then return stop(A.copy) end
  if inflight and inflight.kind == "popup" and not inflight.h:running() then popup_done() end
  -- the editor's exit is heard below; this catches a layer closed some other way
  if inflight and inflight.kind == "editor" and ticks % 4 == 0 and not block_alive(inflight.session, inflight.block) then
    editor_done()
  end
  next_note()
  render(false)
end

rex.on("terminal.child_exited", function(ctx)
  if ctx.block_id == PANEL then return stop(A.copy) end
  if inflight and inflight.kind == "editor" and ctx.block_id == inflight.block then
    editor_done()
    next_note()
    render(true)
  end
end)

-- Rex's own mouse selection sends selection_copied. TUIs that handle the
-- mouse themselves (Claude Code, vim, …) copy with OSC 52: clipboard_written.
local function on_copy(method)
  return function(ctx, ev)
    log("event", method, ctx.block_id, "text=" .. tostring(ev.text and #ev.text), "id=" .. tostring(ev.id))
    if done or ctx.block_id == PANEL then return end
    if inflight and inflight.kind == "editor" and ctx.block_id == inflight.block then return end
    local text = ev.text
    if not text and ev.id then -- large copies come in two steps
      local r = rex.block.call(T, method, { session_id = ctx.session_id, block_id = ctx.block_id, id = ev.id, max_bytes = 983040 })
      text = r and r.data
    end
    if not (text and text:match("%S")) then return end
    -- some programs copy the same text twice in a row
    if text == prev and os.time() - prev_at <= 1 then return end
    prev, prev_at = text, os.time()
    queue[#queue + 1] = { text = text, session = ctx.session_id or SESSION }
    if inflight then render(true) else next_note() end
  end
end
rex.on("terminal.selection_copied", on_copy("blob_read"))
rex.on("terminal.clipboard_written", on_copy("clipboard_read"))

rex.session.attach{ session_id = SESSION }
rex.sleep(0.5) -- let the display set its terminal to raw first
render(true)
rex.every(0.5, tick) -- poll the list file: paste, copy and review change it too
]==]
WATCHER = "local T = \"" .. T .. "\"\n" .. WATCHER
M._watcher = WATCHER

-- The server's PATH is minimal on macOS, so also try the app's own copy.
local function rex_bin(override)
  local home = os.getenv("HOME") or ""
  for _, bin in ipairs({ override or "rex",
    home .. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
    home .. "/.local/bin/rex", "/usr/local/bin/rex", "/opt/homebrew/bin/rex" }) do
    local r = rex.exec({ bin, "version" })
    if r and r.ok then return bin end
  end
  error("annotate: can't find the rex binary, set setup{ rex = \"/path/to/rex\" }")
end

local function block_exists(session_id, block_id)
  local r = rex.session.list_blocks{ session_id = session_id }
  for _, b in ipairs(r and r.blocks or {}) do
    if b.block_id == block_id then return true end
  end
  return false
end

-- The open annotate panel and its session: the one the mode file names, in
-- any session, else one with our label in this session (older versions).
local function find_panel(ctx)
  local m = read_json(MODE)
  if m and m.panel and m.session_id and block_exists(m.session_id, m.panel) then
    return m.panel, m.session_id
  end
  local r = rex.session.list_blocks{}
  for _, b in ipairs(r and r.blocks or {}) do
    if b.label == LABEL then return b.block_id, ctx.session_id end
  end
end

-- Palette rows are one line: fold whitespace, let the palette clip.
local function short(s) return (s:gsub("%s+", " ")) end

-- Editors -----------------------------------------------------------------

-- The server's PATH is minimal on macOS, so look in the usual places too.
local function exists(path)
  local f = io.open(path)
  if f then f:close() end
  return f ~= nil
end

local function find_program(name)
  if name:sub(1, 1) == "/" then
    if exists(name) then return name end
    return nil
  end
  local dirs = {}
  for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do dirs[#dirs + 1] = dir end
  for _, dir in ipairs({ "/opt/homebrew/bin", "/usr/local/bin", (os.getenv("HOME") or "") .. "/.local/bin", "/usr/bin", "/bin" }) do
    dirs[#dirs + 1] = dir
  end
  for _, dir in ipairs(dirs) do
    if exists(dir .. "/" .. name) then return dir .. "/" .. name end
  end
end

-- The editor's argv (the note file goes last) and its name, or nil. A table
-- is used as given; a string or $VISUAL / $EDITOR may carry arguments.
local function resolve_editor(spec)
  local candidates = {}
  if type(spec) == "table" then
    candidates[1] = spec
  else
    local names = {}
    if type(spec) == "string" then
      names[1] = spec
    else
      for _, var in ipairs({ "VISUAL", "EDITOR" }) do
        local v = os.getenv(var)
        if v and v ~= "" then names[#names + 1] = v end
      end
      for _, v in ipairs({ "nvim", "vim", "nano" }) do names[#names + 1] = v end
    end
    for _, name in ipairs(names) do
      local words = {}
      for w in name:gmatch("%S+") do words[#words + 1] = w end
      if #words > 0 then candidates[#candidates + 1] = words end
    end
  end
  for _, words in ipairs(candidates) do
    local bin = find_program(words[1])
    if bin then
      local argv = { bin }
      for i = 2, #words do argv[#argv + 1] = words[i] end
      local base = bin:match("[^/]+$")
      -- start typing on the blank first line
      if #words == 1 and (base == "nvim" or base == "vim" or base == "vi") then argv[#argv + 1] = "+startinsert" end
      return argv, base
    end
  end
end

local function merge_keys(opts)
  local keys = {}
  for name, key in pairs(M.defaults.keys) do keys[name] = key end
  for name, key in pairs(opts.keys or {}) do
    if M.defaults.keys[name] == nil then
      rex.log("warn", "annotate: unknown key name " .. tostring(name) .. " in setup{ keys }")
    elseif key ~= false and type(key) ~= "string" then
      error("annotate: keys." .. name .. " must be a key string or false")
    else
      keys[name] = key
    end
  end
  return keys
end

function M.setup(opts)
  opts = opts or {}
  local keys = merge_keys(opts)
  local verdicts = opts.verdicts or M.defaults.verdicts
  assert(type(verdicts) == "table", "annotate: verdicts must be a list of strings")
  local header = opts.header
  if header == nil then header = M.defaults.header end
  local copy_on_stop = opts.copy_on_stop ~= false
  local default_input = opts.input or M.defaults.input
  assert(default_input == "popup" or default_input == "editor", "annotate: input must be \"popup\" or \"editor\"")
  local function current_input()
    local p = read_json(PREFS)
    if p and (p.input == "popup" or p.input == "editor") then return p.input end
    return default_input
  end
  local function set_input(v)
    if v ~= "popup" and v ~= "editor" then error("annotate: input must be \"popup\" or \"editor\"") end
    if v == "editor" and not resolve_editor(opts.editor) then
      error("annotate: no editor found, set setup{ editor = \"/path/to/nvim\" }")
    end
    write_file(PREFS, rex.json.encode({ input = v }))
  end
  local function render_paste(items)
    if opts.format then return opts.format(items) end
    return M.format(items, header)
  end

  -- Ask for a note on one quote. Returns the note, or nil and Rex's reason
  -- (cancelled, timeout, busy, ...).
  local function ask(quote, title)
    local lines = H.lines(quote)
    local more = ""
    if #lines > 1 then more = " (+" .. (#lines - 1) .. " lines)" end
    local picked, reason = rex.ui.pick{
      -- the title sits in the field, so keep it short; the quote is in
      -- the placeholder (gone once you type) and in full in the panel
      title = title or "Annotate",
      placeholder = "“" .. H.clip(short(lines[1]), 40) .. "”" .. more .. " — pick or type a note",
      items = verdicts,
      allow_other = true,
    }
    if picked == nil then return nil, reason end
    if type(picked) == "table" then picked = picked.text end
    picked = M.clean_note(tostring(picked or ""))
    if picked == "" then return nil, "cancelled" end
    return picked
  end

  rex.action{
    name = "annotate_add",
    title = "Annotate: Add Note to Copied Text",
    category = "Annotate",
    args = { quote = "string?", note = "string?" },
    run = function(ctx, args)
      local quote = args.quote
      if not quote then
        local r = first_ok(READERS)
        quote = r and r.stdout or ""
      end
      quote = M.clean(quote)
      if quote == "" then
        rex.log("warn", "annotate: nothing to annotate, copy a selection first")
        return { status = "empty" }
      end
      local note, reason = args.note, nil
      if note then note = M.clean_note(note) else note, reason = ask(quote) end
      if not note then
        if reason ~= "cancelled" then rex.log("warn", "annotate: no note taken: " .. tostring(reason)) end
        return { status = reason or "cancelled" }
      end
      local items = load_items()
      items[#items + 1] = { id = new_id(items), quote = quote, note = note, at = os.time() }
      save_items(items)
      return { status = "added", count = #items }
    end,
  }

  local function paste(ctx)
    local items = load_items()
    if #items == 0 then return { count = 0 } end
    if ctx.block_id and ctx.block_id == find_panel(ctx) then
      error("annotate: that's the annotate panel, focus the agent's pane and paste again")
    end
    local _, err = rex.call("block.event", {
      session_id = ctx.session_id,
      block_id = ctx.block_id,
      event = { type = "paste", payload = { text = render_paste(items) } },
    })
    if err then error(err) end
    save_items({})
    return { count = #items }
  end

  local function copy()
    local items = load_items()
    if #items == 0 then return { count = 0 } end
    if not first_ok(WRITERS, { stdin = render_paste(items) }) then
      error("annotate: no clipboard tool found (pbcopy, wl-copy, xclip or xsel)")
    end
    save_items({})
    return { count = #items }
  end

  rex.action{ name = "annotate_paste", title = "Annotate: Paste Notes into Pane", category = "Annotate", run = paste }
  rex.action{ name = "annotate_copy", title = "Annotate: Copy Notes", category = "Annotate", run = copy }

  rex.action{
    name = "annotate_preview",
    title = "Annotate: Show What Would Be Pasted",
    category = "Annotate",
    run = function()
      local items = load_items()
      return { count = #items, text = #items > 0 and render_paste(items) or "" }
    end,
  }

  rex.action{
    name = "annotate_review",
    title = "Annotate: Review / Remove Notes",
    category = "Annotate",
    run = function()
      local items = load_items()
      if #items == 0 then return { count = 0 } end
      local list = {}
      for i, it in ipairs(items) do
        list[i] = { id = it.id, title = i .. ". " .. short(it.note), subtitle = short(it.quote), selected = true }
      end
      local keep = rex.ui.pick{ title = "Keep these annotations", items = list, multiple = true, confirm = "Keep" }
      if keep == nil then return end
      -- Re-read: annotate mode may have added notes while the list was open.
      -- Those stay; only the ones shown and unticked go.
      local shown, kept = {}, {}
      for _, it in ipairs(items) do shown[it.id] = true end
      for _, id in ipairs(keep) do kept[id] = true end
      local now = {}
      for _, it in ipairs(load_items()) do
        if kept[it.id] or not shown[it.id] then now[#now + 1] = it end
      end
      save_items(now)
      return { count = #now }
    end,
  }

  rex.action{
    name = "annotate_edit",
    title = "Annotate: Edit a Note",
    category = "Annotate",
    run = function()
      local items = load_items()
      if #items == 0 then return { count = 0 } end
      local list = {}
      for i, it in ipairs(items) do
        list[i] = { id = it.id, title = i .. ". " .. short(it.note), subtitle = short(it.quote) }
      end
      local id = rex.ui.pick{ title = "Edit which annotation?", items = list }
      if not id then return end
      local target
      for _, it in ipairs(items) do if it.id == id then target = it end end
      local choices = { { id = "annotate:delete", title = "Delete this annotation" } }
      for _, v in ipairs(verdicts) do choices[#choices + 1] = { id = v, title = v } end
      local picked = rex.ui.pick{
        title = "New note",
        placeholder = "now: " .. H.clip(short(target.note), 40) .. " — pick or type a note",
        items = choices,
        allow_other = true,
      }
      if picked == nil then return end
      if type(picked) == "table" then picked = picked.text end
      picked = M.clean_note(tostring(picked))
      local now = {}
      for _, it in ipairs(load_items()) do
        if it.id == id then
          if picked ~= "annotate:delete" and picked ~= "" then it.note = picked; now[#now + 1] = it end
        else
          now[#now + 1] = it
        end
      end
      save_items(now)
      return { count = #now }
    end,
  }

  rex.action{
    name = "annotate_undo",
    title = "Annotate: Drop Newest Note",
    category = "Annotate",
    run = function()
      local items = load_items()
      if #items == 0 then return { count = 0 } end
      local gone = table.remove(items)
      save_items(items)
      return { count = #items, dropped = gone }
    end,
  }

  rex.action{
    name = "annotate_input",
    title = "Annotate: Switch Note Input (Popup / Editor)",
    description = "Take annotate mode's notes in the palette popup, or in an editor in a floating window.",
    category = "Annotate",
    args = { input = "string?" },
    run = function(ctx, args)
      local v = args.input
      if v == nil then
        v = "editor"
        if current_input() == "editor" then v = "popup" end
      end
      set_input(v)
      return { input = v }
    end,
  }

  rex.action{
    name = "annotate_mode",
    title = "Annotate: Toggle Annotate Mode",
    description = "While on, every mouse selection asks for a note.",
    category = "Annotate",
    -- input = "editor" or "popup" starts the mode with that input, or, when
    -- the mode is on with the other input, switches to it.
    args = { input = "string?" },
    run = function(ctx, args)
      local panel, session = find_panel(ctx)
      if panel and args and args.input and args.input ~= current_input() then
        set_input(args.input)
        return { mode = "on", input = args.input }
      end
      if panel then
        if opts.paste_on_stop and ctx.block_id ~= panel and #load_items() > 0 then
          pcall(first_ok, WRITERS, { stdin = render_paste(load_items()) })
          paste(ctx) -- empties the list, so the watcher's copy on exit is a no-op
        end
        -- Two ways to stop, so one reaches the watcher even across servers:
        -- the mode file says stop, and Ctrl-C ends the panel.
        local m = read_json(MODE)
        if m then m.stop = true; write_file(MODE, rex.json.encode(m)) end
        rex.block.call(T, "write", { session_id = session, block_id = panel, data = "\3" })
        return { mode = "off" }
      end

      local hint = {}
      for _, k in ipairs({ { "paste", "paste" }, { "review", "review" }, { "mode", "stop" } }) do
        if keys[k[1]] then hint[#hint + 1] = keys[k[1]] .. " " .. k[2] end
      end
      hint[#hint + 1] = copy_on_stop and "enter copy & stop" or "enter stop"
      local bin = rex_bin(opts.rex) -- before the split, so a missing rex leaves no empty panel
      if args and args.input then set_input(args.input) end
      local editor, editor_name = resolve_editor(opts.editor)
      -- nvim gets a clean, minimal setup with the quote drawn read-only
      local nvim_ui = nil
      if editor_name == "nvim" and type(opts.editor) ~= "table" and opts.editor_ui ~= false then
        write_file(NVIM_UI_PATH, NVIM_UI)
        nvim_ui = NVIM_UI_PATH
      end
      local split, err = rex.session.new_split{
        anchor_id = ctx.block_id,
        direction = "horizontal",
        side = "after",
        ratio = 0.72,
        layout = { block = {
          flavor = "com.superlogical.terminal.shell",
          label = LABEL,
          options = { shell = "none", command = DISPLAY },
        } },
      }
      if err then error(err) end
      local token = new_token()
      write_file(MODE, rex.json.encode({
        token = token, session_id = ctx.session_id, panel = split.block_ids[1], server = ctx.server,
      }))
      local args = rex.json.encode({
        state = STATE, mode = MODE, log = DIR .. "/rex-annotate.log", token = token, rex = bin, copy = copy_on_stop,
        session_id = ctx.session_id, panel = split.block_ids[1], hint = table.concat(hint, " · "),
        prefs = PREFS, input = current_input(), editor = editor, editor_name = editor_name,
        note_dir = DIR, nvim_ui = nvim_ui, remote = ctx.server ~= nil, input_key = keys.input or nil,
      })
      local argv = { bin }
      if ctx.server then argv[#argv + 1] = "-S"; argv[#argv + 1] = ctx.server end
      for _, a in ipairs({ "do", "--all", "-e", WATCHER, "--args", args }) do argv[#argv + 1] = a end
      assert(rex.exec.start(argv, { detach = true }))
      return { mode = "on", server = ctx.server }
    end,
  }

  for name, key in pairs(keys) do
    if key then rex.bind(key, "annotate_" .. name) end
  end
end

return M
