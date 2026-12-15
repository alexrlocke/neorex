-- What the Lua specs (test/lua/*_spec.lua) share: the test helpers, a fake
-- `rex` that stands in for Rex, vim.notify recorded, and a stand-in for
-- vim.ui. A fake `rex` records its arguments and stdin, and answers as the
-- test chose. Each spec runs in a Neovim of its own, with `runtime` already
-- on 'runtimepath', and ends by calling finish().
local prompt = require('neorex.prompt')

local M = {}

local failures = 0
function M.test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    io.stdout:write('ok   ', name, '\n')
  else
    failures = failures + 1
    io.stdout:write('FAIL ', name, '\n     ', tostring(err), '\n')
  end
end

function M.eq(want, got, what)
  if not vim.deep_equal(want, got) then
    error(('%s: want %s, got %s'):format(what or 'value', vim.inspect(want), vim.inspect(got)), 2)
  end
end

-- Waits for an async callback to have run.
function M.wait(cond)
  assert(vim.wait(3000, cond, 10), 'timed out')
end

-- The fake rex. Its Nth call answers with reply.N, stderr.N and code.N when
-- they exist, else reply, stderr and code. What it records (count, argv,
-- stdin) is written whole and then renamed into place: tests wait for those
-- files to appear, and must never read one half written.
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, 'p')
-- with no symlinks, as Neovim names buffers: on macOS the temp directory is
-- under /var, a link to /private/var, and every path here starts from it
dir = assert(vim.uv.fs_realpath(dir))
M.dir = dir
local fake = dir .. '/rex'
M.fake = fake
local f = assert(io.open(fake, 'w'))
f:write([[#!/bin/sh
d=$(dirname "$0")
n=$(( $(cat "$d/count" 2>/dev/null || echo 0) + 1 ))
echo $n > "$d/count.tmp" && mv "$d/count.tmp" "$d/count"
{ cat "$d/argv" 2>/dev/null; echo "$*"; } > "$d/argv.tmp" && mv "$d/argv.tmp" "$d/argv"
pick() { if [ -f "$d/$1.$n" ]; then cat "$d/$1.$n"; else cat "$d/$1" 2>/dev/null; fi; }
# read the whole answer before recording stdin: a test that sees stdin may
# change the answer for the next call at once
reply=$(pick reply); err=$(pick stderr); code=$(pick code)
case "$*" in *client.action*)
  cat > "$d/stdin.tmp"
  cp "$d/stdin.tmp" "$d/stdin.$n.tmp" && mv "$d/stdin.$n.tmp" "$d/stdin.$n"
  mv "$d/stdin.tmp" "$d/stdin" ;;
esac
[ -n "$reply" ] && printf '%s\n' "$reply"
[ -n "$err" ] && printf '%s\n' "$err" >&2
exit ${code:-0}
]])
f:close()
vim.fn.setfperm(fake, 'rwxr-xr-x')
prompt.rex = fake

function M.write(name, s)
  local h = assert(io.open(dir .. '/' .. name, 'w'))
  h:write(s)
  h:close()
end

function M.read(name)
  local h = io.open(dir .. '/' .. name, 'r')
  if not h then return nil end
  local s = h:read('*a')
  h:close()
  return s
end

function M.reset()
  for _, name in ipairs(vim.fn.readdir(dir)) do
    if name ~= 'rex' then os.remove(dir .. '/' .. name) end
  end
end

-- client.action's answer: `result` encoded as Rex sends it.
function M.answer(result)
  return vim.json.encode({ result = result, client_actions = {} })
end

-- Every call answers with `result`.
function M.rex_answers(result)
  M.reset()
  M.write('reply', M.answer(result))
end

-- Every call fails the way the rex CLI does.
function M.rex_fails(code, stderr)
  M.reset()
  M.write('code', tostring(code))
  M.write('stderr', stderr)
end

function M.sent()
  return vim.json.decode(M.read('stdin'))
end

function M.calls()
  return tonumber(M.read('count') or '0')
end

M.not_found = 'Error: stream response "control-1" failed: the configuration file defines no action "neorex_prompt" (status=404 code=not_found)'

-- What vim.notify was told, each as { msg = msg, level = level }, goes to
-- `record`. Specs keep their own `notes`, which tests reset with `notes = {}`.
function M.record_notes(record)
  vim.notify = function(msg, level) record({ msg = msg, level = level }) end
end

-- vim.ui.select and vim.ui.input, with a stand-in for what ours replaces.
-- `before` is what the stand-ins were asked, emptied in place by each
-- stub_vim_ui() so a spec's own name for it stays good.
local before = {}
M.before = before
function M.stub_vim_ui()
  for k in pairs(before) do before[k] = nil end
  vim.ui.select = function(items, opts, on_choice) before.select = { items, opts }; on_choice(items[1], 1) end
  vim.ui.input = function(opts, on_confirm) before.input = opts; on_confirm('from before') end
end

-- Removes the fake rex's directory and any other paths given, then exits
-- with the number of failures.
function M.finish(...)
  vim.fn.delete(dir, 'rf')
  for _, path in ipairs({ ... }) do vim.fn.delete(path, 'rf') end
  io.stdout:write(failures == 0 and 'all passed\n' or (failures .. ' failed\n'))
  os.exit(failures == 0 and 0 or 1)
end

return M
