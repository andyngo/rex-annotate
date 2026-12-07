-- Tests for the pure parts of annotate.lua. Runs in plain Lua 5.1 / LuaJIT,
-- or inside Rex's own Lua:
--
--   luajit tests/annotate_test.lua
--   rex do tests/annotate_test.lua root="$PWD"

local root = (rex and rex.args and rex.args.root) or (arg and arg[0]:match("^(.*)/tests/")) or "."
local M = dofile(root .. "/annotate.lua")
local H = M._H

local failed, passed = 0, 0
local function eq(name, got, want)
  if got == want then
    passed = passed + 1
  else
    failed = failed + 1
    print(("FAIL %s\n  got:  %q\n  want: %q"):format(name, tostring(got), tostring(want)))
  end
end

-- sanitize
eq("sanitize keeps text", H.sanitize("héllo … world"), "héllo … world")
eq("sanitize drops SGR", H.sanitize("\27[1;31mred\27[0m"), "red")
eq("sanitize drops OSC 8 links", H.sanitize("\27]8;;http://x\27\\link\27]8;;\27\\"), "link")
eq("sanitize drops OSC with BEL", H.sanitize("\27]0;title\7text"), "text")
eq("sanitize drops ^C ^Z NUL", H.sanitize("a\3b\26c\0d"), "abcd")
eq("sanitize CR to LF", H.sanitize("a\r\nb\rc"), "a\nb\nc")
eq("sanitize keeps tabs", H.sanitize("a\tb"), "a\tb")
eq("sanitize drops C1", H.sanitize("a\194\155b"), "ab")
eq("sanitize drops charset escape", H.sanitize("\27(Bplain"), "plain")

-- clip
eq("clip short", H.clip("abc", 5), "abc")
eq("clip exact", H.clip("abcde", 5), "abcde")
eq("clip long", H.clip("abcdef", 5), "abcd…")
eq("clip never splits UTF-8", H.clip("ééééé…x", 4), "ééé…")
eq("clip emoji", H.clip("🙂🙂🙂", 2), "🙂…")

-- clean
eq("clean dedents", M.clean("  one\n    two\n  three"), "one\n  two\nthree")
eq("clean trims blank ends and trailing spaces", M.clean("\n\n  a   \n\n  b  \n\n"), "a\n\nb")
eq("clean strips escapes", M.clean("\27[2m  dim\27[0m"), "dim")
eq("clean empty", M.clean(" \n\t\n"), "")

-- clean_note
eq("note trims", M.clean_note("  yes  "), "yes")
eq("note keeps lines", M.clean_note("a  \nb"), "a\nb")

-- format
local items = {
  { quote = "Mock the auth server in the test.", note = "yes" },
  { quote = "line one\n\nline three", note = "no\nrevert that" },
}
eq("format", M.format(items), table.concat({
  "Annotations on the output above:",
  "",
  "1. > Mock the auth server in the test.",
  "   yes",
  "",
  "2. > line one",
  "   >",
  "   > line three",
  "   no",
  "   revert that",
  "",
}, "\n"))
eq("format without header", M.format({ { quote = "q", note = "n" } }, false), "1. > q\n   n\n")

local many = {}
for i = 1, 10 do many[i] = { quote = "q" .. i, note = "n" } end
eq("format aligns two-digit numbers", M.format(many, false):match("10%. > q10\n    n\n$") ~= nil, true)

-- the watcher must at least compile
local chunk, err = (loadstring or load)(M._watcher, "=watcher")
eq("watcher compiles", chunk ~= nil, true)
if err then print(err) end
local ui, uerr = (loadstring or load)(M._nvim_ui, "=nvim_ui")
eq("nvim editor script compiles", ui ~= nil, true)
if uerr then print(uerr) end

print(("%d passed, %d failed"):format(passed, failed))
if failed > 0 then
  if rex and rex.stop then rex.stop(1) else os.exit(1) end
end
