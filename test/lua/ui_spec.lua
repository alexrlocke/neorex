-- Tests for runtime/lua/neorex/ui.lua: run with `nvim --headless --clean -l`
-- from the repository's root (src/integration/lua.zig does, in `zig build
-- test`). test/lua/helpers.lua has the fake `rex` they ask.
package.path = 'test/lua/?.lua;' .. package.path
vim.opt.rtp:prepend('runtime')

local h = require('helpers')
local ui = require('neorex.ui')
local test, eq, wait = h.test, h.eq, h.wait
local write, read, reset, answer = h.write, h.read, h.reset, h.answer
local rex_answers, sent, calls = h.rex_answers, h.sent, h.calls
local stub_vim_ui, before = h.stub_vim_ui, h.before

local notes = {}
h.record_notes(function(note) notes[#notes + 1] = note end)

-- Calls vim.ui.select (or `select`) and returns what on_choice got.
local function choose(items, opts, select)
  local got
  ;(select or vim.ui.select)(items, opts, function(item, i) got = { item == nil and 'nil' or item, i == nil and 'nil' or i } end)
  wait(function() return got end)
  return got
end

test('ui.select: Rex picks an item', function()
  stub_vim_ui()
  ui.set('select', true)
  rex_answers({ ids = { '2' } })
  eq({ 'b', 2 }, choose({ 'a', 'b' }, { prompt = 'Pick: ', kind = 'codeaction', format_item = string.upper }))
  eq({ title = 'Pick', items = { { id = '1', title = 'A', icon = 'code' }, { id = '2', title = 'B', icon = 'code' } } }, sent().args.prompt)
  ui.set('select', false)
end)

test('ui.select: what only Rex shows, from opts.rex', function()
  rex_answers({ ids = { '1' } })
  local items = { { name = 'a.zig', dir = 'src' } }
  choose(items, {
    prompt = 'Files',
    format_item = function(it) return it.dir .. '/' .. it.name end,
    rex = {
      title = function(it) return it.name end,
      subtitle = function(it) return it.dir end,
      detail = function() return 'M' end,
      icon = function() return 'folder' end,
      placeholder = 'File',
    },
  }, ui.select)
  eq({ title = 'Files', placeholder = 'File', items = { { id = '1', title = 'a.zig', subtitle = 'src', detail = 'M', icon = 'folder' } } }, sent().args.prompt)
end)

test('ui.select: multiple gives a list of items and indexes', function()
  rex_answers({ ids = { '1', '3' } })
  eq({ { 'a', 'c' }, { 1, 3 } }, choose({ 'a', 'b', 'c' }, { rex = { multiple = true } }, ui.select))
  eq(true, sent().args.prompt.multiple)
  rex_answers({ ids = {} })
  eq({ {}, {} }, choose({ 'a' }, { rex = { multiple = true } }, ui.select), 'none chosen')
end)

test('ui.select: allow_other gives typed text and no index', function()
  rex_answers({ text = 'my own' })
  eq({ 'my own', 'nil' }, choose({ 'a' }, { rex = { allow_other = true } }, ui.select))
  eq(true, sent().args.prompt.allow_other)
end)

test('ui.select: closing the palette chooses nothing', function()
  stub_vim_ui()
  ui.set('select', true)
  rex_answers({ failed = 'cancelled' })
  eq({ 'nil', 'nil' }, choose({ 'a' }, {}))
  eq(nil, before.select, 'no fallback')
  ui.set('select', false)
end)

test('ui.select: with no app to ask, the vim.ui.select it replaced asks', function()
  stub_vim_ui()
  ui.set('select', true)
  rex_answers({ failed = 'no_client' })
  eq({ 'a', 1 }, choose({ 'a', 'b' }, { prompt = 'P' }))
  eq({ 'a', 'b' }, before.select[1])
  ui.set('select', false)
end)

test('ui.select: called directly, with no app to ask, vim.ui.select asks', function()
  stub_vim_ui()
  rex_answers({ failed = 'unsupported' })
  eq({ 'a', 1 }, choose({ 'a', 'b' }, { prompt = 'P' }, ui.select))
  eq({ 'a', 'b' }, before.select[1])
end)

test('ui.select: busy chooses nothing, and doesn\'t fall back', function()
  stub_vim_ui()
  rex_answers({ failed = 'busy' })
  eq({ 'nil', 'nil' }, choose({ 'a' }, {}, ui.select))
  eq(nil, before.select)
end)

test('filter: every word, in title, subtitle or detail, ignoring case unless capitalized', function()
  local rows = {
    { id = '1', title = 'user.rb', subtitle = 'packs/billing/app/models' },
    { id = '2', title = 'User.rb', subtitle = 'app/models' },
    { id = '3', title = 'invoice.rb', subtitle = 'packs/billing/app/models', detail = 'M' },
  }
  local ids = function(q) return vim.tbl_map(function(r) return r.id end, ui.filter(rows, q)) end
  eq({ '1', '2' }, ids('user'))
  eq({ '2' }, ids('User'))
  eq({ '1' }, ids('billing user'))
  eq({ '1', '3' }, ids('  billing  '))
  eq({ '3' }, ids('m invoice'))
  eq({}, ids('nothing'))
  eq({ '1', '2', '3' }, ids(''))
end)

-- 2,500 paths, more than Rex lists, and the opts files use.
local function many()
  local paths = {}
  for i = 1, 2500 do
    paths[i] = ('packs/pack_%04d/app/models/%s.rb'):format(i, i == 1500 and 'needle_model' or 'model')
  end
  return paths, {
    prompt = 'Files',
    rex = {
      title = function(p) return vim.fs.basename(p) end,
      subtitle = function(p) return vim.fs.dirname(p) end,
    },
  }
end

test('ui.select: a list too big for Rex asks for a search term, then lists the matches', function()
  reset()
  write('reply.1', answer({ text = 'needle' }))
  write('reply.2', answer({ ids = { '1500' } }))
  local paths, opts = many()
  eq({ paths[1500], 1500 }, choose(paths, opts, ui.select))
  local ask = vim.json.decode(read('stdin.1')).args
  eq('input', ask.kind)
  eq({ title = 'Files', placeholder = 'Too many to list (2500): type part of one' }, ask.prompt)
  local p = vim.json.decode(read('stdin.2')).args.prompt
  eq('Files: needle', p.title)
  eq({ { id = '1500', title = 'needle_model.rb', subtitle = 'packs/pack_1500/app/models' } }, p.items)
end)

test('ui.select: a search term that still matches too many lists the first that fit', function()
  reset()
  write('reply.1', answer({ text = 'model' }))
  write('reply.2', answer({ failed = 'cancelled' }))
  local paths, opts = many()
  eq({ 'nil', 'nil' }, choose(paths, opts, ui.select))
  local p = vim.json.decode(read('stdin.2')).args.prompt
  assert(p.title:match('^Files: model %(first 2000 of 2500%)$'), p.title)
end)

test('ui.select: a list too big for Rex: closing, no match, and no app', function()
  stub_vim_ui()
  local paths, opts = many()
  rex_answers({ failed = 'cancelled' })
  eq({ 'nil', 'nil' }, choose(paths, opts, ui.select), 'closed')
  eq(1, calls(), 'no list after closing')
  rex_answers({ text = 'nothing like this' })
  notes = {}
  eq({ 'nil', 'nil' }, choose(paths, opts, ui.select), 'no match')
  eq(1, calls(), 'no list without matches')
  eq('neorex: nothing matches nothing like this', notes[1].msg)
  rex_answers({ failed = 'no_client' })
  eq({ paths[1], 1 }, choose(paths, opts, ui.select), 'no app')
  eq(2500, #before.select[1], 'Neovim lists them all')
end)

test('ui.input: Rex answers, closes, or has no app to ask', function()
  stub_vim_ui()
  ui.set('input', true)
  local cases = {
    { name = 'answered', reply = { text = 'new name' }, want = 'new name' },
    { name = 'empty answer', reply = { text = '' }, want = '' },
    { name = 'closed', reply = { failed = 'cancelled' }, want = 'nil' },
    { name = 'busy', reply = { failed = 'busy' }, want = 'nil' },
    { name = 'no app', reply = { failed = 'no_client' }, want = 'from before' },
  }
  for _, c in ipairs(cases) do
    rex_answers(c.reply)
    local got
    vim.ui.input({ prompt = 'Rename to: ', default = 'old' }, function(s) got = s == nil and 'nil' or s end)
    wait(function() return got end)
    eq(c.want, got, c.name)
  end
  eq({ title = 'Rename to', value = 'old' }, sent().args.prompt)
  ui.set('input', false)
end)

test('ui.set: on twice, then off, gives back what it replaced', function()
  stub_vim_ui()
  local original = vim.ui.select
  ui.set('select', true)
  ui.set('select', true)
  eq(true, ui.active('select'))
  ui.set('select', false)
  eq(original, vim.ui.select, 'given back')
  ui.set('select', false)
  eq(original, vim.ui.select, 'off twice leaves it')
end)

test('ui.set: off leaves another plugin\'s replacement alone', function()
  stub_vim_ui()
  ui.set('select', true)
  local theirs = function() end
  vim.ui.select = theirs
  ui.set('select', false)
  eq(theirs, vim.ui.select)
end)

test('ui.set: a plugin replacing vim.ui.select as Neovim starts doesn\'t undo the choice', function()
  stub_vim_ui()
  ui.set('select', true)
  -- as snacks.nvim does
  local theirs_asked = false
  local theirs = function(items, _, on_choice) theirs_asked = true; on_choice(items[1], 1) end
  vim.api.nvim_create_autocmd('UIEnter', { once = true, callback = function() vim.ui.select = theirs end })
  vim.api.nvim_exec_autocmds('UIEnter', {})
  wait(function() return ui.active('select') end)
  -- and theirs is what asks when no app can
  rex_answers({ failed = 'no_client' })
  eq({ 'a', 1 }, choose({ 'a' }, {}))
  eq(true, theirs_asked)
  ui.set('select', false)
  eq(theirs, vim.ui.select, 'off gives theirs back')
  -- once Neovim has started, a later replacement is left alone
  ui.set('select', true)
  local later = function() end
  vim.ui.select = later
  vim.api.nvim_exec_autocmds('UIEnter', {})
  vim.wait(50)
  eq(later, vim.ui.select)
  vim.ui.select = theirs
  ui.set('select', false)
end)

h.finish()
