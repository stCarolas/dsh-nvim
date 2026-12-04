-- Markdown preview specs: the document projection, the preview buffer and its
-- wiring to the chat view.
-- Run with: nvim --headless -l scripts/markdown_spec.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
vim.opt.rtp:append(root)

local config = require("dsh.config")
config.setup({
  notifications = false,
  treesitter = false,
  chat = { open_in = "split", split = "vertical" },
  markdown = { preview = { split = "vertical", width = 100, height = 20 } },
})

local render = require("dsh.render")
local ui = require("dsh.ui.markdown")

local failures = 0
local checks = 0

local function check(name, condition, detail)
  checks = checks + 1
  if not condition then
    failures = failures + 1
    print(("FAIL %s%s"):format(name, detail and (" — " .. detail) or ""))
  else
    print("PASS " .. name)
  end
end

local function contains(lines, text)
  for _, line in ipairs(lines) do
    if line:find(text, 1, true) then
      return true
    end
  end
  return false
end

local function has_exact(lines, text)
  for _, line in ipairs(lines) do
    if line == text then
      return true
    end
  end
  return false
end

local function buffer_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function winbar_of(win)
  return vim.api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win }).str
end

-- 1. The document projection.
local entries = {
  { role = "title", text = "Retry loop" },
  { role = "user", text = "why does `retry` sleep twice?\n\nsee the log" },
  {
    role = "assistant",
    text = "Because **state** is copied.\n\n```lua\nlocal x = 1\n```\n\n| a | b |\n| - | - |\n| 1 | 2 |",
  },
  { role = "tool", name = "read", text = "path=src/retry.ts" },
  { role = "tool_result", text = "line one\n```lua\nnested fence\n```" },
  { role = "error", text = "the session failed" },
  { role = "notice", text = "compacted at step 3" },
}

local doc = render.document(entries)
check("title is a level-one heading", has_exact(doc, "# Retry loop"))
check("user message has its own heading", has_exact(doc, "## ▌ You"))
check("assistant message has its own heading", has_exact(doc, "## ▌ Assistant"))
check("prompt is quoted", has_exact(doc, "> why does `retry` sleep twice?"))
check("assistant Markdown survives verbatim", has_exact(doc, "Because **state** is copied."))
check("assistant table survives verbatim", has_exact(doc, "| a | b |"))
check("tool call is a heading", has_exact(doc, "### ⚙ read(path=src/retry.ts)"))
check("tool output is fenced", has_exact(doc, "line one"))
local long_fence = false
for _, line in ipairs(doc) do
  local marker = line:match("^(`+)$")
  if marker and #marker >= 4 then
    long_fence = true
  end
end
check("tool fence outgrows backticks in the output", long_fence, table.concat(doc, "\n"))
check("nested fence stays verbatim", has_exact(doc, "```lua"))
check("error is a callout", has_exact(doc, "> [!ERROR] the session failed"))
check("notice is a callout", has_exact(doc, "> [!NOTE] compacted at step 3"))

local interrupted = render.document({
  { role = "assistant", text = "partial", interrupted = true },
})
check("interrupted reply says so", has_exact(interrupted, "## ▌ Assistant (interrupted)"))

local empty = render.document({ { role = "assistant", text = "" } })
check("empty reply is named", has_exact(empty, "*(no text)*"))

local failed = render.document({
  { role = "tool", name = "bash", text = "false" },
  { role = "tool_result", text = "exit 1", is_error = true },
})
check("failed result is flagged", has_exact(failed, "> [!WARNING] tool call failed"))
check("failed result keeps its output", has_exact(failed, "exit 1"))

-- The toggles of the view shape the document too.
local hidden_output = render.document(entries, { show_tool_output = false })
check("hidden output becomes one line", has_exact(hidden_output, "*(… 4 lines hidden)*"))
check("hidden output drops the fence body", not has_exact(hidden_output, "nested fence"))

local hidden_tools = render.document(entries, { show_tool_exchange = false })
check("hidden exchanges collapse to a summary", has_exact(hidden_tools, "> ⚙ 1 tool call hidden"))
check("hidden exchanges drop call headings", not contains(hidden_tools, "### ⚙"))

config.options.chat.show_title = false
local no_title = render.document(entries)
config.options.chat.show_title = true
check("show_title = false omits the title", not contains(no_title, "# Retry loop"))

-- 2. The preview buffer and its renderer hook.
local sid = "session-11111111-2222-3333-4444-555555555555"
local anchor = vim.api.nvim_get_current_win()
local view = ui.open(sid, entries, { title = "Preview session", anchor = anchor })
check("preview buffer is Markdown", vim.bo[view.buf].filetype == "markdown")
check("preview buffer is a scratch buffer", vim.bo[view.buf].buftype == "nofile")
check("preview buffer is unlisted", vim.bo[view.buf].buflisted == false)
check("preview is shown in a window", ui.is_visible(sid))
check("preview carries the transcript", contains(buffer_lines(view.buf), "## ▌ Assistant"))
check("preview window says it is a preview", winbar_of(view.win):find("markdown", 1, true) ~= nil, winbar_of(view.win))

local rendered = {}
package.loaded["render-markdown.api"] = {
  render = function(ctx)
    rendered[#rendered + 1] = ctx
  end,
}

local updated_entries = {
  { role = "assistant", text = "Second reply." },
}
ui.update(sid, updated_entries, { title = "Renamed session", status = "streaming" })
check("preview was repainted", contains(buffer_lines(view.buf), "Second reply."))
check("render-markdown was asked to render", #rendered > 0)
check("the preview buffer is the render target", rendered[#rendered].buf == view.buf)
check("the render event is named", rendered[#rendered].event == "DshMarkdown")
check("preview winbar shows the status", winbar_of(view.win):find("streaming", 1, true) ~= nil, winbar_of(view.win))
check("preview winbar shows the new title", winbar_of(view.win):find("Renamed session", 1, true) ~= nil, winbar_of(view.win))

local wins_before = #vim.api.nvim_list_wins()
ui.close(sid)
check("close removes the preview state", not ui.is_open(sid))
check("close removes its window", #vim.api.nvim_list_wins() == wins_before - 1)

-- 3. Wiring to the chat view, with the transports stubbed.
package.loaded["dsh.server"] = {
  context = function(callback)
    callback(nil, {
      url = "http://127.0.0.1:1",
      cookie = "cookie",
      mint = function()
        return "minted"
      end,
    })
  end,
  describe = function()
    return { running = false }
  end,
  is_running = function()
    return false
  end,
  start = function() end,
  stop = function() end,
  mint_cookie = function()
    return "minted"
  end,
}
local follow_attachments = {}
package.loaded["dsh.follow"] = {
  attach = function(_, session_id, callbacks)
    follow_attachments[session_id] = callbacks
    return { detach = function() end, state = {} }
  end,
}
package.loaded["dsh.mux"] = {
  close = function() end,
  is_connected = function()
    return false
  end,
  acquire = function(_, callback)
    callback(nil)
  end,
  stream = function()
    return "events-stream"
  end,
  cancel = function() end,
  credential = function()
    return "minted"
  end,
}

local chat = require("dsh.ui.chat")
local sid2 = "session-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
chat.open(sid2)
local callbacks = follow_attachments[sid2]
check("chat view attached its stream", callbacks ~= nil)

callbacks.on_update({
  entries = {
    { role = "title", text = "Wired session" },
    { role = "user", text = "hello" },
    { role = "assistant", text = "First reply." },
  },
  title = "Wired session",
  status = "idle",
})

local preview = chat.markdown(sid2)
check(":DshMarkdown opens a preview", preview ~= nil and ui.is_open(sid2))
check("the preview follows the view's transcript", contains(buffer_lines(preview.buf), "First reply."))

callbacks.on_update({
  entries = {
    { role = "title", text = "Wired session" },
    { role = "assistant", text = "Streamed reply." },
  },
  title = "Wired session",
  status = "streaming",
})
check("stream updates reach the preview", contains(buffer_lines(preview.buf), "Streamed reply."))
check("the preview drops stale text", not contains(buffer_lines(preview.buf), "First reply."))

callbacks.on_update({
  entries = {
    { role = "assistant", text = "Using a tool." },
    { role = "tool", name = "read", text = "path=a.txt" },
    { role = "tool_result", text = "contents" },
  },
  title = "Wired session",
  status = "idle",
})
chat.toggle_tools(sid2)
check("tool toggles reach the preview", contains(buffer_lines(preview.buf), "> ⚙ 1 tool call hidden"))
check("hidden tools drop their output", not contains(buffer_lines(preview.buf), "contents"))

chat.close(sid2)
check("closing the view closes the preview", not ui.is_open(sid2))

-- Toggling from the preview buffer closes that preview.
local sid3 = "session-99999999-8888-7777-6666-555555555555"
chat.open(sid3)
if follow_attachments[sid3] then
  follow_attachments[sid3].on_update({
    entries = { { role = "assistant", text = "Preview me." } },
    title = "Toggle host",
    status = "idle",
  })
end
local chat_win = vim.api.nvim_get_current_win()
local third = chat.markdown(sid3)
check("preview opened for toggling", third ~= nil and ui.is_open(sid3))
if third then
  vim.api.nvim_set_current_win(chat_win)
end
local focused = chat.markdown(sid3)
check("running it again focuses the open preview", focused ~= nil and vim.api.nvim_get_current_win() == third.win)
chat.markdown()
check("running it from the preview closes it", not ui.is_open(sid3))
chat.close(sid3)

chat.shutdown()
ui.close_all()

-- 4. Config normalization: a typo cannot silently move or hide the preview.
config.setup({
  notifications = false,
  markdown = { preview = { split = "sideways", width = 0, height = "tall" } },
})
check("bad preview split falls back", config.options.markdown.preview.split == "vertical")
check("preview width falls back", config.options.markdown.preview.width == 100)
check("preview height falls back", config.options.markdown.preview.height == 20)

print(("\n%d checks, %d failed"):format(checks, failures))
if failures > 0 then
  vim.cmd("cq")
end
