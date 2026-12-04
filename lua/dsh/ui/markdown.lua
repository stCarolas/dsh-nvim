--- Live Markdown preview of a session view, behind `:DshMarkdown`.
---
--- The preview is the same transcript as a Markdown document
--- (`render.document`), in a read-only `filetype=markdown` buffer beside the
--- session view. A Markdown renderer can then present it like any other
--- document; render-markdown.nvim is asked to render it on every paint when
--- the plugin is installed, and the buffer still reads as Markdown source
--- when it is not.
---
--- The preview follows one view: the chat stream repaints it through
--- `M.update`, the tool toggles are part of the projection, and closing the
--- view closes the preview. It is deliberately not an editing surface — the
--- session buffer stays the place where prompts and keys act on the session.
local M = {}

local config = require("dsh.config")
local render = require("dsh.render")
local session = require("dsh.session")

--- Open previews by session id.
--- @type table<string, table>
local state = { views = {} }

--- Name for a preview buffer. The scheme keeps the name from being resolved
--- as a file path relative to the working directory.
--- @param session_id string
--- @return string
local function buffer_name(session_id)
  return "dsh-markdown://" .. session.short_id(session_id)
end

--- Whether another buffer already uses `name`.
--- @param name string
--- @param buf integer
--- @return boolean
local function name_taken(name, buf)
  for _, other in ipairs(vim.api.nvim_list_bufs()) do
    if other ~= buf and vim.api.nvim_buf_is_valid(other) and vim.api.nvim_buf_get_name(other) == name then
      return true
    end
  end
  return false
end

--- Session id of the preview owning `buf`, if any.
--- @param buf integer
--- @return string|nil
function M.session_of(buf)
  for session_id, view in pairs(state.views) do
    if view.buf == buf then
      return session_id
    end
  end
  return nil
end

--- Whether a preview exists for the session.
--- @param session_id string
--- @return boolean
function M.is_open(session_id)
  local view = state.views[session_id]
  return view ~= nil and view.buf ~= nil and vim.api.nvim_buf_is_valid(view.buf)
end

--- Whether a preview window currently shows the session's preview.
--- @param session_id string
--- @return boolean
function M.is_visible(session_id)
  local view = state.views[session_id]
  return view ~= nil
    and view.buf ~= nil
    and vim.api.nvim_buf_is_valid(view.buf)
    and view.win ~= nil
    and vim.api.nvim_win_is_valid(view.win)
    and vim.api.nvim_win_get_buf(view.win) == view.buf
end

--- The winbar of one preview window.
---
--- The chat winbar already says which session this is; the preview repeats it
--- because its window can be focused on its own, and adds the transcript
--- status while a turn runs.
--- @param view table
local function update_winbar(view)
  local win = view.win
  if not (win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == view.buf) then
    return
  end
  local title = type(view.title) == "string" and vim.trim(view.title) ~= "" and vim.trim(view.title) or "untitled"
  local status = type(view.status) == "string" and view.status or ""
  local text = (" dsh · markdown · %s%s "):format(
    render.literal(title),
    status ~= "" and (" · " .. render.literal(status)) or ""
  )
  -- `'winbar'` is evaluated like `'statusline'`; a rejected assignment must not
  -- abort a stream update.
  pcall(function()
    vim.wo[win].winbar = text
  end)
end

--- Window options that make a Markdown document readable.
---
--- `'conceallevel'` is left alone: render-markdown.nvim sets its own
--- window options when it renders, and without the plugin the source should
--- stay visible as written.
--- @param win integer
local function setup_window(win)
  vim.wo[win].wrap = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
end

--- The chat module, loaded lazily: the chat view requires this module, so a
--- top-level require would be a cycle.
--- @return table
local function chat()
  return require("dsh.ui.chat")
end

--- Buffer-local keys of a preview.
---
--- They act on the session the preview belongs to rather than on the buffer,
--- so a prompt or a toggle works from the preview without switching windows.
--- @param view table
local function attach_keymaps(view)
  local keys = config.options.keymaps
  if type(keys) ~= "table" then
    return
  end
  local session_id = view.session_id

  local function map(lhs, callback, description)
    if not lhs or lhs == "" then
      return
    end
    vim.keymap.set("n", lhs, callback, {
      buffer = view.buf,
      nowait = true,
      silent = true,
      desc = description,
    })
  end

  map(keys.prompt, function()
    chat().prompt(session_id)
  end, "DSH: send prompt")
  map(keys.refresh, function()
    chat().refresh(session_id)
  end, "DSH: refresh history")
  map(keys.cancel, function()
    chat().cancel(session_id)
  end, "DSH: cancel running turn")
  map(keys.output, function()
    chat().toggle_output(session_id)
  end, "DSH: show or hide tool output")
  map(keys.tools, function()
    chat().toggle_tools(session_id)
  end, "DSH: show or hide tool calls and output")
  map(keys.sessions, function()
    chat().pick()
  end, "DSH: pick session")
  map(keys.close, function()
    M.close(session_id)
  end, "DSH: close the markdown preview")
end

--- Create the preview buffer of a session.
--- @param session_id string
--- @return table
local function ensure_buffer(session_id)
  local view = {
    buf = vim.api.nvim_create_buf(false, true),
    session_id = session_id,
    title = nil,
    status = nil,
  }
  local buf = view.buf
  vim.bo[buf].swapfile = false
  -- The buffer outlives its window: closing the preview window hides it, and
  -- `:DshMarkdown` shows the same buffer again with the newest transcript.
  vim.bo[buf].bufhidden = "hide"
  -- A preview is a surface, not a document: keep it out of `:ls` and buffer
  -- lists, like a session buffer.
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "markdown"
  vim.b[buf].dsh_markdown_session = session_id

  local name = buffer_name(session_id)
  local suffix = 1
  while name_taken(name, buf) do
    suffix = suffix + 1
    name = ("%s-%d"):format(buffer_name(session_id), suffix)
  end
  pcall(vim.api.nvim_buf_set_name, buf, name)

  state.views[session_id] = view

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      if state.views[session_id] == view then
        state.views[session_id] = nil
      end
    end,
  })

  attach_keymaps(view)
  return view
end

--- Ask render-markdown.nvim to render the buffer, when it is installed.
---
--- The plugin is optional: the preview is Markdown source either way, and a
--- renderer that is missing, lazy-loaded or misconfigured must not turn a
--- stream update into an error. Its `debounce` coalesces the calls a stream
--- tick makes.
--- @param buf integer
local function external_render(buf)
  local ok, api = pcall(require, "render-markdown.api")
  if not ok or type(api) ~= "table" or type(api.render) ~= "function" then
    return
  end
  pcall(api.render, { buf = buf, event = "DshMarkdown" })
end

--- Replace the preview buffer with the document, keeping the tail in view when
--- the cursor was already there.
--- @param view table
--- @param lines string[]
local function paint(view, lines)
  local buf = view.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end

  local win = view.win
  local at_bottom = true
  if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
    local cursor = vim.api.nvim_win_get_cursor(win)
    at_bottom = cursor[1] >= vim.api.nvim_buf_line_count(buf)
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf and at_bottom then
    vim.api.nvim_win_set_cursor(win, { math.max(1, #lines), 0 })
  end
end

--- Close the window showing the preview, without closing the last window.
--- @param win integer
local function close_window(win)
  if not vim.api.nvim_win_is_valid(win) then
    return
  end
  local tabpage = vim.api.nvim_win_get_tabpage(win)
  if #vim.api.nvim_tabpage_list_wins(tabpage) > 1 then
    pcall(vim.api.nvim_win_close, win, true)
  elseif #vim.api.nvim_list_tabpages() > 1 then
    pcall(vim.cmd, "tabclose " .. vim.api.nvim_tabpage_get_number(tabpage))
  end
end

--- Show the preview beside the session view, or focus its window.
--- @param view table
--- @param anchor integer|nil window of the session view, when known
local function show(view, anchor)
  local win = view.win
  if win and vim.api.nvim_win_is_valid(win) then
    local tabpage = vim.api.nvim_win_get_tabpage(win)
    if vim.api.nvim_get_current_tabpage() ~= tabpage then
      vim.api.nvim_set_current_tabpage(tabpage)
    end
    vim.api.nvim_set_current_win(win)
    if vim.api.nvim_win_get_buf(win) ~= view.buf then
      -- The window was reused for another buffer while the preview was hidden.
      pcall(vim.api.nvim_win_set_buf, win, view.buf)
    end
    setup_window(win)
    update_winbar(view)
    external_render(view.buf)
    return
  end

  -- Open beside the session view even when the command runs from another tab
  -- or a prompt window: the preview belongs to the conversation, not to
  -- wherever the cursor happened to be.
  if anchor and vim.api.nvim_win_is_valid(anchor) then
    local tabpage = vim.api.nvim_win_get_tabpage(anchor)
    if vim.api.nvim_get_current_tabpage() ~= tabpage then
      vim.api.nvim_set_current_tabpage(tabpage)
    end
    vim.api.nvim_set_current_win(anchor)
  end

  local layout = config.options.markdown.preview
  if layout.split == "horizontal" then
    vim.cmd(("botright %dsplit"):format(layout.height))
  else
    vim.cmd(("botright %dvsplit"):format(layout.width))
  end

  local created = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(created, view.buf)
  view.win = created
  setup_window(created)
  update_winbar(view)
  -- A preview opens on the newest part of the conversation, like a session
  -- view; a preview that was hidden and is shown again returns there too.
  vim.api.nvim_win_set_cursor(created, { math.max(1, vim.api.nvim_buf_line_count(view.buf)), 0 })
  external_render(view.buf)
end

--- Open, re-show or repaint the preview of a session.
--- @param session_id string
--- @param entries table[]
--- @param opts {title: string|nil, status: string|nil, anchor: integer|nil, show_tool_output: boolean|nil, show_tool_exchange: boolean|nil}|nil
--- @return table view
function M.open(session_id, entries, opts)
  opts = type(opts) == "table" and opts or {}
  local view = state.views[session_id]
  if not (view and view.buf and vim.api.nvim_buf_is_valid(view.buf)) then
    view = ensure_buffer(session_id)
  end

  view.title = opts.title or view.title
  view.status = opts.status or view.status
  local lines = render.document(entries or {}, opts)
  paint(view, lines)
  show(view, opts.anchor)
  return view
end

--- Focus the preview window of a session, when it is on screen.
--- @param session_id string
--- @return table|nil view
function M.focus(session_id)
  local view = state.views[session_id]
  if not (view and view.buf and vim.api.nvim_buf_is_valid(view.buf)) then
    return nil
  end
  show(view)
  return view
end

--- Repaint an open preview after its session view changed.
---
--- Runs on every chat paint, including stream ticks. Rendering a hidden
--- preview only rewrites its buffer; render-markdown.nvim renders windows, so
--- nothing is drawn until the preview is shown again — and when it is, the
--- plugin's own `BufWinEnter` handling catches up.
--- @param session_id string
--- @param entries table[]
--- @param opts {title: string|nil, status: string|nil, show_tool_output: boolean|nil, show_tool_exchange: boolean|nil}|nil
function M.update(session_id, entries, opts)
  opts = type(opts) == "table" and opts or {}
  local view = state.views[session_id]
  if not (view and view.buf and vim.api.nvim_buf_is_valid(view.buf)) then
    return
  end
  view.title = opts.title or view.title
  view.status = opts.status or view.status
  paint(view, render.document(entries or {}, opts))
  update_winbar(view)
  if M.is_visible(session_id) then
    external_render(view.buf)
  end
end

--- Close the preview of one session: its window and its buffer.
--- @param session_id string
function M.close(session_id)
  local view = state.views[session_id]
  if not view then
    return
  end
  state.views[session_id] = nil
  if view.win and vim.api.nvim_win_is_valid(view.win) then
    close_window(view.win)
  end
  if view.buf and vim.api.nvim_buf_is_valid(view.buf) then
    pcall(vim.api.nvim_buf_delete, view.buf, { force = true })
  end
end

--- Close every preview; used when the plugin shuts down.
function M.close_all()
  for session_id in pairs(state.views) do
    M.close(session_id)
  end
end

return M
