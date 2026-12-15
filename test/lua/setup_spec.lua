-- Tests for installing neorex's Rex actions (prompt.install) and for
-- :checkhealth neorex: run with `nvim --headless --clean -l` from the
-- repository's root (src/integration/lua.zig does, in `zig build test`).
-- test/lua/helpers.lua has the fake `rex` they ask.
package.path = 'test/lua/?.lua;' .. package.path
vim.opt.rtp:prepend('runtime')

local h = require('helpers')
local prompt = require('neorex.prompt')
local test, eq, wait = h.test, h.eq, h.wait
local dir, not_found = h.dir, h.not_found
local write, read, reset, answer = h.write, h.read, h.reset, h.answer

test('install: copies rex/neorex.lua once, and reloads Rex\'s config', function()
  prompt.state_path = dir .. '/state/neorex/rex.lua'
  reset()
  eq(true, prompt.install(), 'first copies')
  wait(function() return read('argv') end)
  eq('config reload\n', read('argv'))
  local want = assert(io.open('runtime/rex/neorex.lua')):read('*a')
  eq(want, assert(io.open(prompt.state_path)):read('*a'))
  eq(false, prompt.install(), 'then leaves it')
end)

-- :checkhealth neorex, with vim.health recorded
local function health()
  local out = {}
  local h = {}
  for _, kind in ipairs({ 'start', 'ok', 'info', 'warn', 'error' }) do
    h[kind] = function(msg) out[#out + 1] = kind .. ': ' .. msg end
  end
  local real = vim.health
  vim.health = h
  local ok, err = pcall(require('neorex.health').check)
  vim.health = real
  assert(ok, err)
  return out
end

local function has(lines, want)
  for _, l in ipairs(lines) do
    if l:find(want, 1, true) then return end
  end
  error(('no line with %q in %s'):format(want, vim.inspect(lines)), 2)
end

test('health: set up, with an app connected', function()
  prompt.install()
  reset()
  write('reply.1', answer({ version = prompt.version }))
  write('reply.2', vim.json.encode({ clients = { { info = { kind = 'app' }, connection_state = 'connected' } } }))
  local lines = health()
  has(lines, 'ok: ' .. prompt.state_path .. ' is current')
  has(lines, "ok: Rex runs neorex's actions, version " .. prompt.version)
  has(lines, 'ok: 1 Rex app(s) connected')
end)

test('health: not set up, and no app', function()
  reset()
  write('code.1', '3')
  write('stderr.1', not_found)
  write('reply.2', vim.json.encode({ clients = {} }))
  local lines = health()
  has(lines, "error: Rex's config doesn't load neorex's actions")
  has(lines, 'warn: no Rex app is connected')
end)

test('health: Rex runs an older version', function()
  reset()
  write('reply.1', answer({ version = prompt.version - 1 }))
  write('reply.2', vim.json.encode({ clients = {} }))
  has(health(), ('warn: Rex runs version %d'):format(prompt.version - 1))
end)

test('rex/neorex.lua and prompt.lua agree on the version', function()
  local src = assert(io.open('runtime/rex/neorex.lua')):read('*a')
  eq(prompt.version, tonumber(src:match('local version = (%d+)')))
end)

h.finish()
