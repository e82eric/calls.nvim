-- A function's call hierarchy in two floating windows, one over the other:
-- the tree above, and below it the source round the row the cursor is on.
--
--   local calls = require('calls')
--   vim.keymap.set('n', '<leader>ci', calls.incoming)  -- who calls it
--   vim.keymap.set('n', '<leader>co', calls.outgoing)  -- what it calls
--   vim.keymap.set('n', '<leader>cr', calls.resume)    -- the last one, as it was left
--
-- It opens at once, saying it is loading until the server answers (or, if
-- there is no function under the cursor to ask about, that there is none),
-- and then shows the whole tree, filled in as the rest of its answers come, but for
-- what is under a function outside the current directory, which is asked
-- about only when it is opened. In the tree:
--   l, <Tab>     open the function (<Tab> closes one that is open)
--   L            open it and all those under it
--   h            close it, or go to the one it is under
--   <CR>         go to the row's place, and close
--   s            the other way round: callers, or callees
--   <C-d>, <C-u> scroll the source
--   <C-w>        go into the source, to move about in it; there <C-w> comes
--                back, <CR> goes to the cursor's place, and q closes
--   q, <Esc>     close
-- A caller is shown where it calls the function it is under; a function
-- called, where it is. Among a function's callers are the interface and
-- base members it implements or overrides, marked as such, with their own
-- callers under them: a call through an interface is a call of the
-- interface's member, which a server does not count as a call of what
-- implements it. They are found only with a server that has the type
-- hierarchy and document symbols as well. Needs a server that answers
-- textDocument/prepareCallHierarchy.
local M = {}

-- How many levels show at first, and under a function opened with L: all
-- of them. And how many functions the server is asked about for them at
-- most, which is there to stop a tree that would never end, not to be met:
-- past it a function is left shut.
M.depth = math.huge
M.max_requests = 500

local api = vim.api
local ns = api.nvim_create_namespace('calls')

-- The line of the tree's row in the source, and its number. Set either to
-- something else to have it look otherwise.
api.nvim_set_hl(0, 'CallsLine', { default = true, link = 'Visual' })
api.nvim_set_hl(0, 'CallsLineNr', { default = true, link = 'CursorLineNr' })

-- The two ways the hierarchy is read. `item` is where a server's answer
-- names the other function.
local ways = {
  incoming = { method = 'callHierarchy/incomingCalls', item = 'from', title = 'Callers of', other = 'outgoing', others = 'callees' },
  outgoing = { method = 'callHierarchy/outgoingCalls', item = 'to', title = 'Callees of', other = 'incoming', others = 'callers' },
}

-- A file larger than this is shown without colour.
local MAX_COLOURED = 1024 * 1024

local state -- the hierarchy shown
local last -- the one last shown, for M.resume
local source_keys -- the keys of a buffer shown in the source window

local function key_of(item)
  local at = (item.selectionRange or item.range).start
  return string.format('%s:%d:%d', item.uri, at.line, at.character)
end

local function one_line(text)
  return vim.trim(((text or ''):gsub('%s+', ' ')))
end

-- A function of the tree: `range` in `uri` is the place it is shown at.
local function node_of(client, item, uri, range, parent)
  return {
    client = client, item = item, uri = uri or item.uri,
    range = range or item.selectionRange or item.range,
    parent = parent, depth = parent and parent.depth + 1 or 0,
  }
end

-- Whether `item` is `node` or a function it is under.
local function above(node, item)
  local key = key_of(item)
  while node do
    if key_of(node.item) == key then
      return true
    end
    node = node.parent
  end
  return false
end

local function where(node)
  return string.format('%s:%d', vim.fn.fnamemodify(vim.uri_to_fname(node.uri), ':~:.'), node.range.start.line + 1)
end

-- Whether a file is under the current directory.
local function inside(uri)
  local file = vim.fs.normalize(vim.uri_to_fname(uri))
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  if vim.fn.has('win32') == 1 then
    file, cwd = file:lower(), cwd:lower()
  end
  return vim.startswith(file, cwd:gsub('/$', '') .. '/')
end

-- The calls of a node's function, asked of the server that named it and
-- kept: done(calls), or done(nil, why not).
local function ask(s, node, done)
  local key = s.direction .. ' ' .. node.client .. ' ' .. key_of(node.item)
  if s.known[key] then
    done(s.known[key])
    return
  end
  local client = vim.lsp.get_client_by_id(node.client)
  if not client then
    done(nil, 'its language server has gone')
    return
  end
  local buf = api.nvim_buf_is_valid(s.buf) and s.buf or 0
  local sent = client:request(ways[s.direction].method, { item = node.item }, function(err, result)
    if err then
      done(nil, err.message or tostring(err))
      return
    end
    s.known[key] = type(result) == 'table' and result or {}
    done(s.known[key])
  end, buf)
  if not sent then
    done(nil, 'its language server has gone')
  end
end

-- The members a function stands for ----------------------------------------
--
-- A call made through an interface, or a base class, is a call of the
-- member declared there, and a server does not count it among the calls of
-- a function that implements or overrides that member. So the callers of a
-- function are looked for under those members too. No request names them:
-- they are found from the types above the function's own (the type
-- hierarchy), where a member of its name, that the server says it
-- implements, is one.

-- Ask a node's server something else: done(result), or done(nil) if it has
-- no answer.
local function request(s, id, method, params, done)
  local client = vim.lsp.get_client_by_id(id)
  if not client or not client:supports_method(method) then
    done(nil)
    return
  end
  local buf = api.nvim_buf_is_valid(s.buf) and s.buf or 0
  local sent = client:request(method, params, function(err, result)
    done(not err and type(result) == 'table' and result or nil)
  end, buf)
  if not sent then
    done(nil)
  end
end

-- fn(one, next) for each of a list, all at once, and then done().
local function each(list, fn, done)
  local left = #list
  if left == 0 then
    done()
    return
  end
  for _, one in ipairs(list) do
    fn(one, function()
      left = left - 1
      if left == 0 then
        done()
      end
    end)
  end
end

local function same_file(a, b)
  a, b = vim.fs.normalize(vim.uri_to_fname(a)), vim.fs.normalize(vim.uri_to_fname(b))
  if vim.fn.has('win32') == 1 then
    a, b = a:lower(), b:lower()
  end
  return a == b
end

local function before(a, b)
  return a.line < b.line or (a.line == b.line and a.character < b.character)
end

local function holds(range, position)
  return not before(position, range.start) and not before(range['end'], position)
end

-- The text of a range of one line of a file: a name.
local function text_at(s, uri, range, encoding)
  if not range or range.start.line ~= range['end'].line then
    return nil
  end
  local key = 'lines ' .. uri
  if not s.known[key] then
    local path = vim.uri_to_fname(uri)
    local loaded = vim.fn.bufexists(path) == 1 and vim.fn.bufnr(path) or -1
    local read, lines = true, nil
    if loaded > 0 and api.nvim_buf_is_loaded(loaded) then
      lines = api.nvim_buf_get_lines(loaded, 0, -1, false)
    else
      read, lines = pcall(vim.fn.readfile, path)
    end
    s.known[key] = read and lines or {}
  end
  local line = s.known[key][range.start.line + 1]
  if not line then
    return nil
  end
  local found, from = pcall(vim.str_byteindex, line, encoding, range.start.character, false)
  local ended, to = pcall(vim.str_byteindex, line, encoding, range['end'].character, false)
  return found and ended and line:sub(from + 1, to) or nil
end

-- A file's symbols, as a tree: done(nil) if the server gives a flat list.
local function symbols(s, id, uri, done)
  local key = 'symbols ' .. id .. ' ' .. uri
  if s.known[key] ~= nil then
    done(s.known[key] or nil)
    return
  end
  request(s, id, 'textDocument/documentSymbol', { textDocument = { uri = uri } }, function(result)
    s.known[key] = result and result[1] and result[1].selectionRange and result or false
    done(s.known[key] or nil)
  end)
end

local type_kinds = { [5] = true, [11] = true, [23] = true } -- class, interface, struct
local member_kinds = { [6] = true, [7] = true, [12] = true, [24] = true } -- method, property, function, event

-- The innermost type a position of a file is in.
local function type_at(list, position)
  for _, symbol in ipairs(list or {}) do
    if symbol.range and holds(symbol.range, position) then
      return type_at(symbol.children, position) or (type_kinds[symbol.kind] and symbol or nil)
    end
  end
end

-- All the types above the one named at a place: done(list).
local function supertypes(s, id, uri, position, done)
  local key = string.format('supertypes %s %s:%d:%d', id, uri, position.line, position.character)
  if s.known[key] then
    done(s.known[key])
    return
  end
  local found, seen = {}, {}
  local function climb(type_item, next)
    request(s, id, 'typeHierarchy/supertypes', { item = type_item }, function(list)
      local fresh = {}
      for _, above_it in ipairs(list or {}) do
        local at = key_of(above_it)
        if not seen[at] then
          seen[at] = true
          found[#found + 1] = above_it
          fresh[#fresh + 1] = above_it
        end
      end
      each(fresh, climb, next)
    end)
  end
  request(s, id, 'textDocument/prepareTypeHierarchy', { textDocument = { uri = uri }, position = position }, function(types)
    each(types or {}, climb, function()
      s.known[key] = found
      done(found)
    end)
  end)
end

-- Whether the member at a place is implemented, or overridden, by a
-- function. A server that cannot say is taken at the name's word.
local function implemented_by(s, id, place, item, done)
  local client = vim.lsp.get_client_by_id(id)
  if not client or not client:supports_method('textDocument/implementation') then
    done(true)
    return
  end
  request(s, id, 'textDocument/implementation', place, function(locations)
    if locations and locations.uri then
      locations = { locations }
    end
    for _, location in ipairs(locations or {}) do
      local uri = location.uri or location.targetUri
      local range = location.range or location.targetSelectionRange
      if uri and range and same_file(uri, item.uri) and holds(item.range or item.selectionRange, range.start) then
        done(true)
        return
      end
    end
    done(false)
  end)
end

-- The members a node's function implements or overrides, each as
-- { item = its call hierarchy item, interface = whether of an interface }:
-- done(list), which is empty where there are none, or no way to tell.
local function bases(s, node, done)
  local id, item = node.client, node.item
  local key = 'bases ' .. id .. ' ' .. key_of(item)
  if s.known[key] then
    done(s.known[key])
    return
  end
  local found = {}
  local function finish()
    table.sort(found, function(a, b)
      return a.item.name < b.item.name
    end)
    s.known[key] = found
    done(found)
  end
  local client = vim.lsp.get_client_by_id(id)
  local named = item.selectionRange or item.range
  local name = client and client:supports_method('textDocument/prepareTypeHierarchy')
    and text_at(s, item.uri, named, client.offset_encoding)
  if not name or name == '' then
    finish()
    return
  end
  symbols(s, id, item.uri, function(list)
    local own = type_at(list, named.start)
    if not own then
      finish()
      return
    end
    supertypes(s, id, item.uri, own.selectionRange.start, function(types)
      each(types, function(type_item, next)
        symbols(s, id, type_item.uri, function(theirs)
          local owner = type_at(theirs, (type_item.selectionRange or type_item.range).start)
          local members = {}
          for _, member in ipairs(owner and owner.children or {}) do
            if member_kinds[member.kind] and member.selectionRange
              and (text_at(s, type_item.uri, member.selectionRange, client.offset_encoding) == name
                or member.name:match('^[%w_]+') == name) then
              members[#members + 1] = member
            end
          end
          each(members, function(member, next_member)
            local place = { textDocument = { uri = type_item.uri }, position = member.selectionRange.start }
            implemented_by(s, id, place, item, function(is)
              if not is then
                next_member()
                return
              end
              request(s, id, 'textDocument/prepareCallHierarchy', place, function(items)
                for _, base in ipairs(items or {}) do
                  if key_of(base) ~= key_of(item) then
                    found[#found + 1] = { item = base, interface = type_item.kind == 11 }
                  end
                end
                next_member()
              end)
            end)
          end, next)
        end)
      end, finish)
    end)
  end)
end

local function node_at_cursor(s)
  if not (s.tree_win and api.nvim_win_is_valid(s.tree_win)) then
    return nil
  end
  return s.rows[api.nvim_win_get_cursor(s.tree_win)[1]]
end

-- The source ---------------------------------------------------------------

-- A buffer holding a file's text, coloured as the file is, and nothing more
-- of it: no filetype is set, so no server is started for a file passed over.
local function source(s, path)
  local buf = s.sources[path]
  if buf and api.nvim_buf_is_valid(buf) then
    return buf
  end
  local lines, size
  -- As it is in Neovim, if Neovim has it: it may have changes.
  local loaded = vim.fn.bufexists(path) == 1 and vim.fn.bufnr(path) or -1
  if loaded > 0 and api.nvim_buf_is_loaded(loaded) then
    lines = api.nvim_buf_get_lines(loaded, 0, -1, false)
    size = api.nvim_buf_get_offset(loaded, #lines)
  else
    local stat = vim.uv.fs_stat(path)
    if not stat or stat.type ~= 'file' then
      return nil
    end
    local read
    read, lines = pcall(vim.fn.readfile, path)
    if not read then
      return nil
    end
    size = stat.size
    for i, line in ipairs(lines) do
      if line:sub(-1) == '\r' then
        lines[i] = line:sub(1, -2)
      end
    end
  end
  buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  if size <= MAX_COLOURED then
    local filetype = vim.filetype.match({ filename = path, buf = buf })
    if filetype then
      local language = vim.treesitter.language.get_lang(filetype) or filetype
      if not pcall(vim.treesitter.start, buf, language) then
        vim.bo[buf].syntax = filetype
      end
    end
  end
  source_keys(s, buf, path)
  s.sources[path] = buf
  return buf
end

-- A buffer that says why there is no source to show.
local function blank(s, said)
  if not (s.blank and api.nvim_buf_is_valid(s.blank)) then
    s.blank = api.nvim_create_buf(false, true)
    source_keys(s, s.blank)
  end
  vim.bo[s.blank].modifiable = true
  api.nvim_buf_set_lines(s.blank, 0, -1, false, { said })
  vim.bo[s.blank].modifiable = false
  return s.blank
end

local function dress_source(win, numbered)
  local wo = vim.wo[win]
  wo.number, wo.relativenumber, wo.cursorline = numbered, false, numbered
  wo.wrap, wo.signcolumn, wo.foldenable, wo.spell, wo.list = false, 'no', false, false, false
end

-- A column a server gave, as bytes into the line.
local function byte_of(buf, line, character, encoding)
  local text = api.nvim_buf_get_lines(buf, line, line + 1, false)[1]
  if not text then
    return nil
  end
  local found, byte = pcall(vim.str_byteindex, text, encoding, character, false)
  return found and byte or math.min(character, #text)
end

-- Show the source round the row the cursor is on, its place marked.
local function preview(s)
  if state ~= s or not api.nvim_win_is_valid(s.preview_win) then
    return
  end
  local node = node_at_cursor(s)
  if not node or node == s.previewed then
    return
  end
  s.previewed = node
  local path = vim.uri_to_fname(node.uri)
  local buf = source(s, path)
  if not buf then
    api.nvim_win_set_buf(s.preview_win, blank(s, 'Nothing to show for ' .. path))
    dress_source(s.preview_win, false)
    pcall(api.nvim_win_set_config, s.preview_win, { title = ' ' .. where(node) .. ' ', title_pos = 'center' })
    return
  end
  api.nvim_win_set_buf(s.preview_win, buf)
  dress_source(s.preview_win, true)
  local count = api.nvim_buf_line_count(buf)
  local line = math.min(node.range.start.line, count - 1)
  api.nvim_win_set_cursor(s.preview_win, { line + 1, 0 })
  api.nvim_win_call(s.preview_win, function()
    vim.cmd('normal! zz')
  end)
  -- The row's line, to be seen wherever the source is scrolled or the cursor
  -- moved to, and in it the call itself, or the function's name.
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  pcall(api.nvim_buf_set_extmark, buf, ns, line, 0, { line_hl_group = 'CallsLine', number_hl_group = 'CallsLineNr' })
  local client = vim.lsp.get_client_by_id(node.client)
  local encoding = client and client.offset_encoding or 'utf-16'
  local finish = node.range['end']
  if finish and finish.line == line then
    local from = byte_of(buf, line, node.range.start.character, encoding)
    local to = byte_of(buf, line, finish.character, encoding)
    if from and to and to > from then
      pcall(api.nvim_buf_set_extmark, buf, ns, line, from, { end_col = to, hl_group = 'Search' })
    end
  end
  pcall(api.nvim_win_set_config, s.preview_win, { title = ' ' .. where(node) .. ' ', title_pos = 'center' })
end

-- The tree -------------------------------------------------------------------

-- Write the tree as it is now: a function to a line, those under it
-- indented, each with the place it is shown at.
local function render(s)
  if state ~= s or not api.nvim_buf_is_valid(s.tree_buf) then
    return
  end
  local held = node_at_cursor(s)
  local rows, lines, marks = {}, {}, {}
  local function add(node)
    local marker = node.again and '↻' or node.loading and '…' or node.failed and '!'
      or (node.children and #node.children == 0) and ' '
      or node.expanded and '▾' or '▸'
    local head = string.rep('  ', node.depth) .. marker .. ' '
    local name = node.item.name
    local tail = '  ' .. where(node)
    if node.again then
      tail = tail .. '  (recursive)'
    elseif node.base then
      tail = tail .. '  (' .. node.base .. ')'
    end
    if node.again then
      -- Nothing more is said of it.
    elseif node.failed then
      tail = tail .. '  ' .. one_line(node.failed)
    end
    lines[#lines + 1] = head .. name .. tail
    rows[#rows + 1] = node
    marks[#marks + 1] = { #head, #head + #name, node.failed and 'WarningMsg' or 'Comment' }
    if node.expanded then
      for _, child in ipairs(node.children or {}) do
        add(child)
      end
    end
  end
  for _, root in ipairs(s.roots) do
    add(root)
  end
  -- The server has not yet said what the function is, or has said that
  -- there is none.
  if #s.roots == 0 then
    lines[1] = s.failed or 'Loading...'
  end
  s.rows = rows
  vim.bo[s.tree_buf].modifiable = true
  api.nvim_buf_set_lines(s.tree_buf, 0, -1, false, lines)
  vim.bo[s.tree_buf].modifiable = false
  -- The cursor stays on its function, whatever came in above it.
  if held and api.nvim_win_is_valid(s.tree_win) then
    for row, node in ipairs(rows) do
      if node == held then
        if api.nvim_win_get_cursor(s.tree_win)[1] ~= row then
          api.nvim_win_set_cursor(s.tree_win, { row, 0 })
        end
        break
      end
    end
  end
  api.nvim_buf_clear_namespace(s.tree_buf, ns, 0, -1)
  if #s.roots == 0 then
    api.nvim_buf_set_extmark(s.tree_buf, ns, 0, 0, { end_col = #lines[1], hl_group = s.failed and 'WarningMsg' or 'Comment' })
  end
  for row, mark in ipairs(marks) do
    api.nvim_buf_set_extmark(s.tree_buf, ns, row - 1, 0, { end_col = mark[1], hl_group = 'NonText' })
    api.nvim_buf_set_extmark(s.tree_buf, ns, row - 1, mark[2], { end_col = #lines[row], hl_group = mark[3] })
  end
  preview(s)
end

-- Write the tree soon: once for all the answers that come together.
local function redraw(s)
  if s.redrawing then
    return
  end
  s.redrawing = true
  vim.schedule(function()
    s.redrawing = false
    render(s)
  end)
end

-- Open a function: ask what calls it, or what it calls, the first time.
-- With `more`, those under it are opened too, that many levels down; they
-- are opened `unasked`, which stops at a function outside the current
-- directory, and once s.budget functions have been asked about, so a
-- function with many under it does not ask for hundreds.
local function expand(s, node, more, unasked)
  if node.again or node.loading then
    return
  end
  more = more or 0
  local function under()
    if more > 0 then
      for _, child in ipairs(node.children or {}) do
        expand(s, child, more - 1, true)
      end
    end
  end
  if node.children then
    node.expanded = true
    under()
    redraw(s)
    return
  end
  if unasked then
    -- What is not the project's (a library's, the toolchain's) is left
    -- shut: it is opened when it is asked for.
    if s.budget <= 0 or not inside(node.uri) then
      return
    end
    s.budget = s.budget - 1
  end
  local direction = s.direction
  node.loading = true
  redraw(s)
  ask(s, node, function(calls, why)
    -- Turned the other way round since: the answer is to another question.
    if s.direction ~= direction then
      node.loading = false
      return
    end
    if not calls then
      node.loading = false
      node.failed = why
      redraw(s)
      return
    end
    local children = {}
    for _, call in ipairs(calls) do
      local item = call[ways[direction].item]
      if item then
        -- A caller, at where it calls; what is called, at where it is.
        local at = direction == 'incoming' and call.fromRanges and call.fromRanges[1] or nil
        local child = node_of(node.client, item, item.uri, at, node)
        child.again = above(node, item)
        children[#children + 1] = child
      end
    end
    local function show()
      node.loading = false
      if s.direction ~= direction then
        return
      end
      node.failed = nil
      node.children = children
      node.expanded = true
      under()
      redraw(s)
    end
    if direction ~= 'incoming' then
      show()
      return
    end
    -- And the members it implements or overrides, whose callers call it.
    bases(s, node, function(members)
      for _, base in ipairs(members) do
        local child = node_of(node.client, base.item, base.item.uri, nil, node)
        child.base = base.interface and 'interface member' or 'base member'
        child.again = above(node, base.item)
        children[#children + 1] = child
      end
      show()
    end)
  end)
end

-- Open a function and those under it, M.depth levels in all.
local function unfold(s, node)
  s.budget = M.max_requests
  expand(s, node, M.depth - 1)
end

local function line_of(s, node)
  for row, other in ipairs(s.rows) do
    if other == node then
      return row
    end
  end
end

-- The windows ---------------------------------------------------------------

-- Where the two windows go: together four fifths of the screen, in the
-- middle of it, the tree two fifths of that.
local function layout()
  local columns = vim.o.columns
  local lines = vim.o.lines - vim.o.cmdheight - (vim.o.laststatus > 0 and 1 or 0)
  local width = math.max(1, math.min(columns - 4, math.max(40, math.floor(columns * 0.8))))
  -- Both windows' rows, their four border rows beside.
  local height = math.max(2, math.min(lines - 4, math.max(12, math.floor(lines * 0.8))))
  local tree = math.max(1, math.min(height - 1, math.max(4, math.floor(height * 0.4))))
  local row = math.max(0, math.floor((lines - height - 4) / 2))
  local col = math.max(0, math.floor((columns - width - 2) / 2))
  return { relative = 'editor', row = row, col = col, width = width, height = tree },
    { relative = 'editor', row = row + tree + 2, col = col, width = width, height = height - tree }
end

local function titles(s)
  local way = ways[s.direction]
  -- Until the server has said what the function is, the word it was asked at.
  local name = s.roots[1] and s.roots[1].item.name or s.word or ''
  return {
    title = string.format(' %s %s ', way.title, name), title_pos = 'center',
    footer = string.format(' l open  L open all under  h close  s %s  <C-w> source  <CR> go  q quit ', way.others),
    footer_pos = 'center',
  }
end

local function close()
  local s = state
  if not s then
    return
  end
  state = nil
  if #s.roots > 0 then
    last = s
  end
  pcall(api.nvim_del_augroup_by_id, s.group)
  local current = api.nvim_get_current_win()
  local ours = current == s.tree_win or current == s.preview_win
  if api.nvim_win_is_valid(s.tree_win) then
    s.cursor = api.nvim_win_get_cursor(s.tree_win)[1]
  end
  for _, win in ipairs({ s.tree_win, s.preview_win }) do
    if api.nvim_win_is_valid(win) then
      pcall(api.nvim_win_close, win, true)
    end
  end
  local buffers = { s.tree_buf, s.blank }
  for _, buf in pairs(s.sources) do
    buffers[#buffers + 1] = buf
  end
  for _, buf in pairs(buffers) do
    if api.nvim_buf_is_valid(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
  s.sources, s.blank, s.previewed, s.tree_win, s.preview_win = {}, nil, nil, nil, nil
  if ours and api.nvim_win_is_valid(s.origin_win) then
    pcall(api.nvim_set_current_win, s.origin_win)
  end
end

local function go(s)
  local node = node_at_cursor(s)
  if not node then
    return
  end
  close()
  local client = vim.lsp.get_client_by_id(node.client)
  vim.lsp.util.show_document({ uri = node.uri, range = node.range },
    client and client.offset_encoding or 'utf-16', { focus = true })
end

-- In the source window: back to the tree, close, and, where a file is
-- shown, go to the place the cursor is at in it.
function source_keys(s, buf, path)
  local function key(keys, what)
    for _, lhs in ipairs(type(keys) == 'table' and keys or { keys }) do
      vim.keymap.set('n', lhs, what, { buffer = buf, nowait = true, silent = true })
    end
  end
  key('<C-w>', function()
    if api.nvim_win_is_valid(s.tree_win) then
      api.nvim_set_current_win(s.tree_win)
    end
  end)
  key({ 'q', '<Esc>' }, close)
  if path then
    key('<CR>', function()
      local at = api.nvim_win_get_cursor(0)
      local place = { line = at[1] - 1, character = at[2] }
      close()
      vim.lsp.util.show_document({ uri = vim.uri_from_fname(path), range = { start = place, ['end'] = place } },
        'utf-8', { focus = true })
    end)
  end
end

-- The other way round, from the same function.
local function turn(s)
  s.direction = ways[s.direction].other
  for _, root in ipairs(s.roots) do
    root.children, root.expanded, root.failed, root.loading = nil, false, nil, false
  end
  s.previewed = nil
  pcall(api.nvim_win_set_config, s.tree_win, titles(s))
  api.nvim_win_set_cursor(s.tree_win, { 1, 0 })
  for _, root in ipairs(s.roots) do
    unfold(s, root)
  end
end

local function scroll(s, keys)
  if api.nvim_win_is_valid(s.preview_win) then
    api.nvim_win_call(s.preview_win, function()
      pcall(vim.cmd, 'normal! ' .. vim.keycode(keys))
    end)
  end
end

local function open(s)
  close()
  state = s
  s.rows, s.sources, s.redrawing = {}, {}, false
  s.tree_buf = api.nvim_create_buf(false, true)
  vim.bo[s.tree_buf].bufhidden = 'wipe'
  local above_it, below = layout()
  local dressed = { style = 'minimal', border = 'rounded' }
  s.preview_win = api.nvim_open_win(blank(s, ''), false,
    vim.tbl_extend('force', below, dressed, {
      title = ' ', title_pos = 'center', footer = ' <C-w> tree  <CR> go here  q quit ', footer_pos = 'center',
    }))
  s.tree_win = api.nvim_open_win(s.tree_buf, true, vim.tbl_extend('force', above_it, dressed, titles(s)))
  vim.wo[s.tree_win].cursorline = true
  vim.wo[s.tree_win].wrap = false

  local function key(keys, what)
    for _, lhs in ipairs(type(keys) == 'table' and keys or { keys }) do
      vim.keymap.set('n', lhs, what, { buffer = s.tree_buf, nowait = true, silent = true })
    end
  end
  key('l', function()
    local node = node_at_cursor(s)
    if node then
      expand(s, node)
    end
  end)
  key('L', function()
    local node = node_at_cursor(s)
    if node then
      unfold(s, node)
    end
  end)
  key('<Tab>', function()
    local node = node_at_cursor(s)
    if node and node.expanded then
      node.expanded = false
      render(s)
    elseif node then
      expand(s, node)
    end
  end)
  key('h', function()
    local node = node_at_cursor(s)
    if not node then
      return
    end
    if node.expanded and node.children and #node.children > 0 then
      node.expanded = false
      render(s)
    elseif node.parent then
      api.nvim_win_set_cursor(s.tree_win, { line_of(s, node.parent) or 1, 0 })
    end
  end)
  key('<CR>', function()
    go(s)
  end)
  key('s', function()
    turn(s)
  end)
  key('<C-d>', function()
    scroll(s, '<C-d>')
  end)
  key('<C-u>', function()
    scroll(s, '<C-u>')
  end)
  key('<C-w>', function()
    if api.nvim_win_is_valid(s.preview_win) then
      api.nvim_set_current_win(s.preview_win)
    end
  end)
  key({ 'q', '<Esc>' }, close)

  s.group = api.nvim_create_augroup('calls', { clear = true })
  api.nvim_create_autocmd('CursorMoved', {
    group = s.group, buffer = s.tree_buf,
    callback = function()
      preview(s)
    end,
  })
  -- It is over the code, so it goes when both its windows are left.
  api.nvim_create_autocmd('WinLeave', {
    group = s.group,
    callback = function()
      vim.schedule(function()
        local current = api.nvim_get_current_win()
        if state == s and current ~= s.tree_win and current ~= s.preview_win then
          close()
        end
      end)
    end,
  })
  api.nvim_create_autocmd('WinClosed', {
    group = s.group, pattern = { tostring(s.tree_win), tostring(s.preview_win) },
    callback = function()
      vim.schedule(function()
        if state == s then
          close()
        end
      end)
    end,
  })
  api.nvim_create_autocmd('VimResized', {
    group = s.group,
    callback = function()
      if state ~= s then
        return
      end
      local tree, source_window = layout()
      pcall(api.nvim_win_set_config, s.tree_win, tree)
      pcall(api.nvim_win_set_config, s.preview_win, source_window)
    end,
  })
  render(s)
end

-- The hierarchy of the function under the cursor, one way.
local function start(direction)
  local buf, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
  local prepare = 'textDocument/prepareCallHierarchy'
  if #vim.lsp.get_clients({ bufnr = buf, method = prepare }) == 0 then
    vim.notify('No language server here answers ' .. prepare, vim.log.levels.WARN)
    return
  end
  -- Shown at once, loading, however long the server takes.
  local s = {
    direction = direction, buf = buf, origin_win = win, roots = {}, known = {},
    word = vim.fn.expand('<cword>'),
  }
  local position = {}
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    position[client.id] = vim.lsp.util.make_position_params(win, client.offset_encoding)
  end
  open(s)
  vim.lsp.buf_request_all(buf, prepare, function(client)
    return position[client.id]
  end, function(results)
    -- Closed since: nothing is said of it.
    if state ~= s then
      return
    end
    local roots, said = {}, nil
    for id, answered in pairs(results) do
      if answered.err then
        said = said or answered.err.message
      elseif type(answered.result) == 'table' then
        for _, item in ipairs(answered.result) do
          roots[#roots + 1] = node_of(id, item)
        end
      end
    end
    -- Nothing to show: said in the window, which stays until it is closed.
    if #roots == 0 then
      s.failed = said and one_line(prepare .. ': ' .. said)
        or string.format('No call hierarchy for %s: the language server found no function here',
          s.word ~= '' and s.word or 'this')
      render(s)
      return
    end
    s.roots = roots
    pcall(api.nvim_win_set_config, s.tree_win, titles(s))
    for _, root in ipairs(roots) do
      unfold(s, root)
    end
  end)
end

-- Who calls the function under the cursor.
function M.incoming()
  start('incoming')
end

-- What the function under the cursor calls.
function M.outgoing()
  start('outgoing')
end

-- The last hierarchy shown, as it was left: what was open, and the row.
function M.resume()
  if state then
    return
  end
  if not last then
    vim.notify('No call hierarchy to show again')
    return
  end
  local s = last
  s.origin_win = api.nvim_get_current_win()
  open(s)
  pcall(api.nvim_win_set_cursor, s.tree_win, { math.min(s.cursor or 1, math.max(#s.rows, 1)), 0 })
  preview(s)
end

-- For tests: the hierarchy shown.
function M._state()
  return state
end

return M
