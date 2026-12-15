-- Tests for runtime/lua/neorex/prompt.lua: run with `nvim --headless --clean -l`
-- from the repository's root (src/integration/lua.zig does, in `zig build
-- test`). test/lua/helpers.lua has the fake `rex` they ask.
package.path = 'test/lua/?.lua;' .. package.path
vim.opt.rtp:prepend('runtime')

local h = require('helpers')
local prompt = require('neorex.prompt')
local test, eq, wait = h.test, h.eq, h.wait
local dir, fake, not_found = h.dir, h.fake, h.not_found
local write, read, reset, answer = h.write, h.read, h.reset, h.answer
local rex_answers, rex_fails, sent, calls = h.rex_answers, h.rex_fails, h.sent, h.calls

local notes = {}
h.record_notes(function(note) notes[#notes + 1] = note end)

test('classify: what each answer means', function()
  local cases = {
    { name = 'ids', out = answer({ ids = { '2' } }), want = { ids = { '2' } } },
    { name = 'text', out = answer({ text = 'x' }), want = { text = 'x' } },
    { name = 'empty text', out = answer({ text = '' }), want = { text = '' } },
    { name = 'closed', out = answer({ failed = 'cancelled' }), want = { cancelled = true } },
    { name = 'timed out', out = answer({ failed = 'timeout' }), want = { cancelled = true } },
    { name = 'no app', out = answer({ failed = 'no_client' }), want = { fallback = true } },
    { name = 'apps too old', out = answer({ failed = 'unsupported' }), want = { fallback = true } },
    { name = 'apps busy', out = answer({ failed = 'busy' }), want = { busy = true } },
    { name = 'rex.lua outdated', out = answer({ failed = 'outdated' }), want = { outdated = true } },
    { name = 'failed', out = answer({ failed = 'failed', detail = 'd' }), want = { error = "Rex couldn't ask: failed (d)" } },
    { name = 'not set up', code = 3, err = not_found, want = { not_set_up = true } },
    { name = 'prompt refused', code = 1, err = 'Error: rex.lua:7: rex.ui.input: title is required (status=500 code=internal)',
      want = { error = 'Error: rex.lua:7: rex.ui.input: title is required (status=500 code=internal)' } },
    { name = 'no output', code = 2, err = '', want = { error = 'rex exited with 2' } },
    { name = 'no result', out = vim.json.encode({ client_actions = {} }), want = { error = 'Rex answered without a result: {"client_actions":[]}' } },
    { name = 'not json', out = 'nope', want = { error = 'Rex answered without a result: nope' } },
  }
  for _, c in ipairs(cases) do
    eq(c.want, prompt.classify(c.code or 0, c.out or '', c.err or ''), c.name)
  end
end)

test('title: Neovim prompts become Rex titles', function()
  eq('Rename to', prompt.title('Rename to: ', 'x'))
  eq('Pick one', prompt.title('Pick one', 'x'))
  eq('x', prompt.title('', 'x'))
  eq('x', prompt.title(nil, 'x'))
  eq('x', prompt.title(' : ', 'x'))
end)

-- Runs a prompt and returns what on_done got ('fallback' for nil).
local function run(kind, spec)
  local got
  prompt.run(kind, spec, function(r) got = r == nil and 'fallback' or r end)
  wait(function() return got end)
  return got
end

test('run: sends the action, its version and the prompt', function()
  rex_answers({ text = 'hi' })
  eq({ text = 'hi' }, run('input', { title = 'T', value = 'v' }))
  eq('api call --timeout 1h client.action -\n', read('argv'))
  eq({ action = 'neorex_prompt', args = { version = prompt.version, kind = 'input', prompt = { title = 'T', value = 'v' } } }, sent())
end)

test('run: an empty list is sent as a list', function()
  rex_answers({ failed = 'cancelled' })
  run('pick', { title = 'T', items = {} })
  assert(read('stdin'):find('"items":%[%]'), read('stdin'))
end)

test('run: only "no app can show it" falls back, silently', function()
  for _, why in ipairs({ 'no_client', 'unsupported' }) do
    rex_answers({ failed = why })
    notes = {}
    eq('fallback', run('input', { title = 'T' }), why)
    eq({}, notes, why)
  end
end)

test('run: closing or a timeout is a cancel, silently', function()
  for _, why in ipairs({ 'cancelled', 'timeout' }) do
    rex_answers({ failed = why })
    notes = {}
    eq({ cancelled = true }, run('input', { title = 'T' }), why)
    eq({}, notes, why)
  end
end)

test('run: busy says so, and asks nothing else', function()
  rex_answers({ failed = 'busy' })
  notes = {}
  eq({ cancelled = true }, run('input', { title = 'T' }))
  eq({ { msg = 'neorex: Rex is already asking something.', level = vim.log.levels.INFO } }, notes)
end)

test('run: not set up says what to add to Rex\'s config', function()
  rex_fails(3, not_found)
  notes = {}
  eq({ cancelled = true }, run('input', { title = 'T' }))
  eq(1, #notes)
  assert(notes[1].msg:find(prompt.setup_line, 1, true), notes[1].msg)
end)

test('run: outdated reloads Rex\'s config and asks again', function()
  reset()
  write('reply.1', answer({ failed = 'outdated' }))
  write('reply.3', answer({ text = 'after reload' }))
  notes = {}
  eq({ text = 'after reload' }, run('input', { title = 'T' }))
  eq('api call --timeout 1h client.action -\nconfig reload\napi call --timeout 1h client.action -\n', read('argv'))
  eq({}, notes)
end)

test('run: outdated after a reload is an error', function()
  rex_answers({ failed = 'outdated' })
  notes = {}
  eq({ cancelled = true }, run('input', { title = 'T' }))
  eq(3, calls())
  eq(vim.log.levels.ERROR, notes[1].level)
end)

test('run: a prompt Rex refuses is an error', function()
  rex_fails(1, 'Error: rex.ui.pick: duplicate id "1" (status=500 code=internal)')
  notes = {}
  eq({ cancelled = true }, run('pick', { title = 'T', items = {} }))
  eq({ { msg = 'neorex: Error: rex.ui.pick: duplicate id "1" (status=500 code=internal)', level = vim.log.levels.ERROR } }, notes)
end)

test('run: no rex to run is an error', function()
  prompt.rex = dir .. '/no-such-rex'
  notes = {}
  local got = run('input', { title = 'T' })
  prompt.rex = fake
  eq({ cancelled = true }, got)
  assert(notes[1] and notes[1].msg:find("couldn't run", 1, true), vim.inspect(notes))
end)

test('run: a list bigger than Rex takes sends the first items that fit, and says so', function()
  rex_answers({ ids = { '1' } })
  -- 2,000 items of about 690 bytes is about 1.4 MB: well over Rex's 1 MiB
  local deep = string.rep('deep/', 120) .. '<path>'
  local items = {}
  for i = 1, 2000 do
    items[i] = { id = tostring(i), title = ('file_%04d.rb'):format(i), subtitle = deep, icon = 'document' }
  end
  eq({ ids = { '1' } }, run('pick', { title = 'Files', items = items }))
  local stdin = read('stdin')
  -- as Rex's CLI encodes it: <, > and & as < and so on
  local _, specials = stdin:gsub('[<>&]', '')
  local size = #stdin + 5 * specials
  assert(size <= prompt.max_bytes, ('sent %d bytes'):format(size))
  assert(size > prompt.max_bytes - 1000, ('sent only %d bytes'):format(size))
  local p = sent().args.prompt
  assert(#p.items > 100 and #p.items < 2000, #p.items)
  eq(('Files (first %d of 2000)'):format(#p.items), p.title)
  eq(tostring(#p.items), p.items[#p.items].id, 'the first items, in order')
  eq(2000, #items, "the caller's list is left alone")
end)

test('fit: a list that fits is sent as it is', function()
  local spec = { title = 'T', items = { { id = '1', title = 'a' } } }
  eq(spec, prompt.fit('pick', spec))
  eq({ title = 'T', value = string.rep('x', 100000) }, prompt.fit('input', { title = 'T', value = string.rep('x', 100000) }))
end)

test('run: more items than Rex lists sends the first max_items, and says so', function()
  rex_answers({ ids = { '1' } })
  local items = {}
  for i = 1, prompt.max_items + 3 do items[i] = { id = tostring(i), title = 'x' } end
  eq({ ids = { '1' } }, run('pick', { title = 'Files', items = items }))
  local p = sent().args.prompt
  eq(prompt.max_items, #p.items)
  eq(('Files (first %d of %d)'):format(prompt.max_items, prompt.max_items + 3), p.title)
  eq(prompt.max_items + 3, #items, "the caller's list is left alone")
end)

test('probe: the version Rex runs, without asking', function()
  rex_answers({ version = 7 })
  local got
  prompt.probe(function(v) got = v end)
  wait(function() return got end)
  eq(7, got)
  eq({ action = 'neorex_prompt', args = { probe = true } }, sent())
end)

h.finish()
