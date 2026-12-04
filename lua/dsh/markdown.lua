--- Markdown renderer for agent output.
---
--- DSH answers in Markdown, so rendering it as raw text wastes the buffer. This
--- module turns one Markdown message into presentation lines plus styled spans:
--- headings, lists, quotes, rules, fenced code, and inline emphasis. It depends on
--- nothing beyond Neovim; fenced code is highlighted with treesitter when a parser
--- for that language happens to be installed.
local M = {}

--- Group used for inline code and for fenced blocks respectively.
local INLINE_CODE = "DshCode"
local BLOCK_CODE = "DshCodeBlock"
local LINK = "DshLink"
local BOLD = "DshBold"
local ITALIC = "DshItalic"
local STRIKE = "DshStrike"
local BULLET = "DshBullet"

--- Bytes that can start an inline construct.
local SPECIAL = "[`!<*_~\\[]"

--- Length in bytes of the UTF-8 character whose first byte is `byte`.
--- @param byte integer
--- @return integer
local function utf8_size(byte)
  if byte >= 0xF0 then
    return 4
  elseif byte >= 0xE0 then
    return 3
  elseif byte >= 0xC0 then
    return 2
  end
  return 1
end

--- Parse inline Markdown, appending spans with absolute rows.
---
--- The scan is linear: patterns are anchored and given an init index instead of
--- re-slicing the remaining text at every byte, and a run of plain characters is
--- emitted in one slice. The previous version copied the whole suffix per byte,
--- which made rendering quadratic in message size.
--- @param text string
--- @param row number 1-based row the rendered text lands on
--- @param offset number column where the text starts (after any prefix)
--- @param spans table[] accumulator of {row, start_col, end_col, group}
--- @return string rendered text
local function inline(text, row, offset, spans)
  local out = {}
  local col = offset
  local index = 1
  local length = #text

  -- Link and image syntax needs a "]( " somewhere. Without that literal, the
  -- lazy scans below would backtrack over the whole remainder at every "[",
  -- which a bracketed message turns quadratic.
  local may_link = text:find("](", 1, true) ~= nil

  local function emit(chunk, group)
    if chunk == "" then
      return
    end
    out[#out + 1] = chunk
    if group then
      spans[#spans + 1] = { row = row, start_col = col, end_col = col + #chunk, group = group }
    end
    col = col + #chunk
  end

  while index <= length do
    local consumed, chunk, group
    local char = text:sub(index, index)

    -- An anchored pattern with an init index tries only at that index, so
    -- `finish - index + 1` is exactly the number of bytes consumed. A trailing
    -- `()` position capture must not be used here: it is a 1-based "one past
    -- the end" index, so treating it as a length skips the byte after each run
    -- — the space (or comma, or letter) that follows inline code, emphasis or
    -- a link.
    if char == "`" then
      local _, finish, code = text:find("^`([^`]+)`", index)
      if finish then
        consumed, chunk, group = finish - index + 1, code, INLINE_CODE
      end
    elseif may_link and char == "[" then
      local _, finish, label, target = text:find("^%[(.-)%]%((.-)%)", index)
      if finish then
        consumed, chunk, group = finish - index + 1, label ~= "" and label or target, LINK
      end
    elseif may_link and char == "!" and text:sub(index + 1, index + 1) == "[" then
      local _, finish, alt = text:find("^!%[(.-)%]%((.-)%)", index)
      if finish then
        consumed, chunk, group = finish - index + 1, alt ~= "" and alt or "image", LINK
      end
    elseif char == "<" then
      local _, finish, auto = text:find("^<(https?://[^>]+)>", index)
      if finish then
        consumed, chunk, group = finish - index + 1, auto, LINK
      end
    elseif char == "*" or char == "_" then
      local _, finish, bold
      if char == "*" then
        _, finish, bold = text:find("^%*%*(.-)%*%*", index)
      end
      if not finish then
        _, finish, bold = text:find("^__(.-)__", index)
      end
      if finish then
        consumed, chunk, group = finish - index + 1, bold, BOLD
      elseif char == "*" then
        local _, italic_finish, italic = text:find("^%*(.-)%*", index)
        if italic_finish then
          consumed, chunk, group = italic_finish - index + 1, italic, ITALIC
        end
      end
    elseif char == "~" then
      local _, finish, strike = text:find("^~~(.-)~~", index)
      if finish then
        consumed, chunk, group = finish - index + 1, strike, STRIKE
      end
    elseif char == "\\" then
      local _, finish, escaped = text:find("^\\(.)", index)
      if finish then
        consumed, chunk, group = finish - index + 1, escaped, nil
      end
    end

    if consumed then
      emit(chunk, group)
      index = index + consumed
    else
      -- No construct starts here: copy plain bytes up to the next candidate in
      -- one slice. The search starts past this character so a lone special
      -- character is still emitted as text, and it stops before an ASCII byte,
      -- which can never split a UTF-8 sequence.
      local stop = text:find(SPECIAL, index + utf8_size(text:byte(index))) or (length + 1)
      emit(text:sub(index, stop - 1))
      index = stop
    end
  end

  return table.concat(out)
end

--- Highlight one fenced block with its language parser, when available.
--- @param code string[] block lines without the fence
--- @param lang string
--- @param first_row number row of the first rendered code line
--- @param spans table[] accumulator
--- @return boolean highlighted
local function highlight_code(code, lang, first_row, spans)
  local ok = pcall(function()
    if not vim.treesitter.language.add(lang) then
      error("no parser")
    end

    local source = table.concat(code, "\n") .. "\n"
    local parser = vim.treesitter.get_string_parser(source, lang)
    local tree = parser:parse()[1]
    local query = vim.treesitter.query.get(lang, "highlights")
    if not tree or not query then
      error("no query")
    end

    for id, node in query:iter_captures(tree:root(), source, 0, -1) do
      local name = query.captures[id]
      if name and not name:find("spell", 1, true) and not name:find("injection", 1, true) then
        local start_row, start_col, end_row, end_col = node:range()
        local group = "@" .. name .. "." .. lang
        if start_row == end_row then
          spans[#spans + 1] = {
            row = first_row + start_row,
            start_col = 2 + start_col,
            end_col = 2 + end_col,
            group = group,
          }
        else
          for row = start_row, end_row do
            local from = row == start_row and start_col or 0
            local to = row == end_row and end_col or #(code[row + 1] or "")
            spans[#spans + 1] = {
              row = first_row + row,
              start_col = 2 + from,
              end_col = 2 + to,
              group = group,
            }
          end
        end
      end
    end
  end)
  return ok
end

--- Group for a table's header row and the borders drawn with it.
local TABLE_HEAD = "DshTableHead"

--- Split a table row into raw cells.
---
--- A pipe is a cell boundary only when it is not backslash-escaped and not
--- inside a code span: GFM leaves `\|` and pipes inside backticks in the cell.
--- @param raw string
--- @return string[] cells
--- @return boolean has_pipe
local function split_table_row(raw)
  local cells = {}
  local has_pipe = false
  local tick = 0
  local start = 1
  local index = 1
  local length = #raw

  while index <= length do
    local char = raw:sub(index, index)
    if char == "\\" then
      -- The escaped byte is content, a pipe after it is not a boundary.
      index = index + 2
    elseif char == "`" then
      local stop = index
      while stop + 1 <= length and raw:sub(stop + 1, stop + 1) == "`" do
        stop = stop + 1
      end
      local run = stop - index + 1
      if tick == 0 then
        tick = run
      elseif run == tick then
        tick = 0
      end
      index = stop + 1
    elseif char == "|" and tick == 0 then
      has_pipe = true
      cells[#cells + 1] = raw:sub(start, index - 1)
      start = index + 1
      index = index + 1
    else
      index = index + 1
    end
  end
  cells[#cells + 1] = raw:sub(start)

  -- A leading or trailing pipe frames the row; it is not an empty cell.
  if has_pipe and #cells > 1 and vim.trim(cells[1]) == "" then
    table.remove(cells, 1)
  end
  if has_pipe and #cells > 0 and vim.trim(cells[#cells]) == "" then
    table.remove(cells)
  end
  return cells, has_pipe
end

--- Whether `raw` starts a block that ends a table, or keeps a line from being
--- its header. GFM parses block structure before table rows, so a line that
--- begins a heading, quote, fence or list is not a row.
--- @param raw string
--- @return boolean
local function block_start(raw)
  if vim.trim(raw) == "" then
    return true
  end
  return raw:match("^%s*#+%s") ~= nil
    or raw:match("^%s*>") ~= nil
    or raw:match("^%s*```") ~= nil
    or raw:match("^%s*[-*+]%s+") ~= nil
    or raw:match("^%s*%d+[.)]%s+") ~= nil
    or raw:match("^%s*[-*_]%s*[-*_]%s*[-*_][%s%-%*_]*$") ~= nil
end

--- Alignments of a table delimiter row, or nil when `raw` is not one.
---
--- The row is the `| --- | :-: |` line under a header: every cell is dashes
--- with optional alignment colons.
--- @param raw string
--- @return string[]|nil alignments
--- @return boolean has_pipe
local function table_delimiter(raw)
  local cells, has_pipe = split_table_row(raw)
  if #cells == 0 then
    return nil
  end

  local alignments = {}
  for _, cell in ipairs(cells) do
    local value = vim.trim(cell)
    if not value:match("^:?%-+:?$") then
      return nil
    end
    local left = value:sub(1, 1) == ":"
    local right = value:sub(-1) == ":"
    if left and right then
      alignments[#alignments + 1] = "center"
    elseif right then
      alignments[#alignments + 1] = "right"
    elseif left then
      alignments[#alignments + 1] = "left"
    else
      alignments[#alignments + 1] = "default"
    end
  end
  return alignments, has_pipe
end

--- Whether `raw` is another row of the table in progress.
--- @param raw string
--- @return boolean
local function table_continues(raw)
  if block_start(raw) then
    return false
  end
  local _, has_pipe = split_table_row(raw)
  return has_pipe
end

--- One rendered table cell and the inline spans it produced.
--- @param source string|nil
--- @return {text: string, width: integer, spans: table[]}
local function table_cell(source)
  local spans = {}
  local text = inline(vim.trim(source or ""), 0, 0, spans)
  return { text = text, width = vim.fn.strdisplaywidth(text), spans = spans }
end

--- Byte ranges of `text` split into display-width characters.
--- @param text string
--- @return {text: string, width: integer, first: integer, last: integer}[]
local function text_units(text)
  local units = {}
  local byte = 1
  for _, char in ipairs(vim.fn.split(text, "\\zs")) do
    units[#units + 1] = {
      text = char,
      width = vim.fn.strdisplaywidth(char),
      first = byte,
      last = byte + #char - 1,
    }
    byte = byte + #char
  end
  return units
end

--- The part of a cell's spans that falls inside one byte range.
--- @param spans table[] spans of the whole cell, byte columns relative to it
--- @param first integer 1-based first byte of the fragment
--- @param last integer 1-based last byte of the fragment
--- @return table[]
local function slice_spans(spans, first, last)
  local out = {}
  local from = first - 1
  local to = last
  for _, span in ipairs(spans) do
    local start_col = math.max(span.start_col, from)
    local end_col = math.min(span.end_col, to)
    if end_col > start_col then
      out[#out + 1] = {
        start_col = start_col - from,
        end_col = end_col - from,
        group = span.group,
      }
    end
  end
  return out
end

--- Wrap one rendered cell into fragments no wider than `width` display cells.
---
--- Breaks at whitespace when there is some, hard-splits a word that is longer
--- than the column, and cuts the cell's spans along with its text so inline
--- styling survives a wrapped cell.
--- @param cell {text: string, width: integer, spans: table[]}
--- @param width integer
--- @return {text: string, width: integer, spans: table[]}[]
local function wrap_cell(cell, width)
  if cell.width <= width then
    return { cell }
  end

  local units = text_units(cell.text)
  local fragments = {}
  local index = 1
  local total = #units

  while index <= total do
    -- Whitespace at a fragment boundary is not content.
    while index <= total and units[index].text:match("^%s$") do
      index = index + 1
    end
    if index > total then
      break
    end

    local first = index
    local last = first - 1
    local used = 0
    local space = nil
    while last + 1 <= total and used + units[last + 1].width <= width do
      last = last + 1
      used = used + units[last].width
      if units[last].text:match("^%s$") then
        space = last
      end
    end
    if last < first then
      -- A character wider than the whole column gets a line of its own rather
      -- than looping forever.
      last = first
    end

    local next_index = last + 1
    if last < total and space and space > first then
      -- Break at the last space so a word that fits whole is not split.
      last = space - 1
      next_index = space + 1
    end
    while last >= first and units[last].text:match("^%s$") do
      last = last - 1
    end
    if last < first then
      index = next_index
    else
      local text = cell.text:sub(units[first].first, units[last].last)
      fragments[#fragments + 1] = {
        text = text,
        width = vim.fn.strdisplaywidth(text),
        spans = slice_spans(cell.spans, units[first].first, units[last].last),
      }
      index = next_index
    end
  end

  if #fragments == 0 then
    fragments[1] = { text = "", width = 0, spans = {} }
  end
  return fragments
end

--- Shrink natural column widths until the table fits `available` cells.
---
--- Returns nil when the table cannot fit even at one character per column; the
--- caller then keeps the Markdown source rather than drawing a grid wider than
--- the window.
--- @param widths integer[]
--- @param available integer|nil
--- @return integer[]|nil
local function table_layout(widths, available)
  local total = #widths + 1
  for _, width in ipairs(widths) do
    total = total + width + 2
  end
  if not available or available <= 0 or total <= available then
    return widths
  end

  while total > available do
    local widest, at
    for index, width in ipairs(widths) do
      if width > 1 and (not widest or width > widest) then
        widest, at = width, index
      end
    end
    if not at then
      return nil
    end
    widths[at] = widest - 1
    total = total - 1
  end
  return widths
end

--- One line of a top or bottom border.
--- @param left string
--- @param middle string
--- @param right string
--- @param widths integer[]
--- @param group string|nil
--- @param rendered {lines: string[], groups: table<number,string>}
local function table_border_line(left, middle, right, widths, group, rendered)
  local parts = { left }
  for index, width in ipairs(widths) do
    parts[#parts + 1] = string.rep("─", width + 2)
    parts[#parts + 1] = index < #widths and middle or right
  end
  local row = #rendered.lines + 1
  rendered.lines[row] = table.concat(parts)
  if group then
    rendered.groups[row] = group
  end
end

--- The line between the header and the body.
---
--- Alignment colons become heavy horizontal bars at the edge they align to, so
--- the header row says how its cells sit without showing the delimiter row.
--- @param widths integer[]
--- @param alignments string[]
--- @param rendered {lines: string[], groups: table<number,string>}
local function table_delimiter_line(widths, alignments, rendered)
  local parts = { "├" }
  for index, width in ipairs(widths) do
    local alignment = alignments[index]
    local segment
    if alignment == "left" then
      segment = "━" .. string.rep("─", width + 1)
    elseif alignment == "right" then
      segment = string.rep("─", width + 1) .. "━"
    elseif alignment == "center" then
      segment = "━" .. string.rep("─", width) .. "━"
    else
      segment = string.rep("─", width + 2)
    end
    parts[#parts + 1] = segment
    parts[#parts + 1] = index < #widths and "┼" or "┤"
  end
  local row = #rendered.lines + 1
  rendered.lines[row] = table.concat(parts)
  rendered.groups[row] = TABLE_HEAD
end

--- One logical table row, wrapped over as many lines as its tallest cell.
--- @param cells {fragments: table[]}[] one entry per column
--- @param widths integer[]
--- @param alignments string[]
--- @param group string|nil
--- @param rendered {lines: string[], groups: table<number,string>, spans: table[]}
local function table_row_lines(cells, widths, alignments, group, rendered)
  local height = 1
  for index = 1, #widths do
    height = math.max(height, #cells[index].fragments)
  end

  for fragment = 1, height do
    local row = #rendered.lines + 1
    local parts = {}
    local byte = 0
    local function add(text)
      parts[#parts + 1] = text
      byte = byte + #text
    end

    add("│")
    for index = 1, #widths do
      local cell = cells[index].fragments[fragment] or { text = "", width = 0, spans = {} }
      local extra = widths[index] - cell.width
      local left = 0
      if alignments[index] == "right" then
        left = extra
      elseif alignments[index] == "center" then
        left = math.floor(extra / 2)
      end
      add(" ")
      add(string.rep(" ", left))
      local content_start = byte
      add(cell.text)
      for _, span in ipairs(cell.spans) do
        rendered.spans[#rendered.spans + 1] = {
          row = row,
          start_col = content_start + span.start_col,
          end_col = content_start + span.end_col,
          group = span.group,
        }
      end
      add(string.rep(" ", extra - left))
      add(" ")
      add("│")
    end

    rendered.lines[row] = table.concat(parts)
    if group then
      rendered.groups[row] = group
    end
  end
end

--- Draw a GFM pipe table as a box with aligned, padded columns.
---
--- The header row, the top border and the delimiter line share `DshTableHead`,
--- which mirrors render-markdown.nvim: the header is the accented part of the
--- table, the body and the bottom border stay in normal text. Cells keep their
--- inline styling, and when the table is wider than `available` the columns
--- shrink and their cells wrap.
--- @param header string
--- @param alignments string[]
--- @param body string[]
--- @param available integer|nil
--- @param indent string|nil leading whitespace of the table in the message
--- @return {lines: string[], groups: table<number,string>, spans: table[]}|nil
local function render_table(header, alignments, body, available, indent)
  local columns = #alignments
  local rows = {}

  local function add_row(raw)
    local cells = split_table_row(raw)
    local row = {}
    for index = 1, columns do
      row[index] = table_cell(cells[index])
    end
    rows[#rows + 1] = row
  end

  add_row(header)
  for _, raw in ipairs(body) do
    add_row(raw)
  end

  local widths = {}
  for index = 1, columns do
    local width = 1
    for _, row in ipairs(rows) do
      width = math.max(width, row[index].width)
    end
    widths[index] = width
  end

  if available and available <= 0 then
    return nil
  end
  widths = table_layout(widths, available)
  if not widths then
    return nil
  end

  local cells = {}
  for row_index, row in ipairs(rows) do
    cells[row_index] = {}
    for index = 1, columns do
      cells[row_index][index] = { fragments = wrap_cell(row[index], widths[index]) }
    end
  end

  local rendered = { lines = {}, groups = {}, spans = {} }
  table_border_line("┌", "┬", "┐", widths, TABLE_HEAD, rendered)
  table_row_lines(cells[1], widths, alignments, TABLE_HEAD, rendered)
  table_delimiter_line(widths, alignments, rendered)
  for row_index = 2, #rows do
    table_row_lines(cells[row_index], widths, alignments, nil, rendered)
  end
  table_border_line("└", "┴", "┘", widths, nil, rendered)

  indent = indent or ""
  if indent ~= "" then
    local shift = #indent
    for row, line in ipairs(rendered.lines) do
      rendered.lines[row] = indent .. line
    end
    for _, span in ipairs(rendered.spans) do
      span.start_col = span.start_col + shift
      span.end_col = span.end_col + shift
    end
  end
  return rendered
end

--- Render Markdown text into presentation lines.
--- @param text string
--- @param opts {code_highlight: boolean|nil, show_language: boolean|nil, max_highlight_lines: number|nil, width: integer|nil}|nil
--- `width` is the available display columns; tables wider than it wrap their
--- cells. Without it the table uses its natural width.
--- @return {lines: string[], spans: table[], virt: table[], groups: table<number,string>}
function M.render(text, opts)
  opts = opts or {}
  local max_highlight = opts.max_highlight_lines or 300

  local lines, spans, virt, groups = {}, {}, {}, {}

  local function row_count()
    return #lines
  end

  --- Emit one line built from a prefix plus inline Markdown.
  local function emit(source, prefix, group, bullet)
    local row = row_count() + 1
    local prefix_text = prefix or ""
    local rendered = inline(source or "", row, #prefix_text, spans)
    lines[row] = prefix_text .. rendered
    if group then
      groups[row] = group
    end
    if bullet and #prefix_text > 0 then
      spans[#spans + 1] = { row = row, start_col = 0, end_col = #prefix_text, group = BULLET }
    end
    return row
  end

  local in_fence = false
  local fence_marker = nil
  local fence_lang = nil
  local code = {}

  local function flush_code()
    in_fence = false
    if #code == 0 then
      code = {}
      return
    end

    local first_row = row_count() + 1
    for _, line in ipairs(code) do
      lines[#lines + 1] = "  " .. line
      groups[#lines] = BLOCK_CODE
    end

    if opts.code_highlight ~= false and #code <= max_highlight then
      highlight_code(code, fence_lang, first_row, spans)
    end

    if opts.show_language ~= false and fence_lang and fence_lang ~= "" then
      local target = lines[first_row] or ""
      virt[#virt + 1] = { row = first_row, col = #target, text = " " .. fence_lang .. " ", group = "DshCodeLang" }
    end

    code = {}
  end

  local source_lines = {}
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    source_lines[#source_lines + 1] = (raw:gsub("\r$", ""))
  end

  local index = 1
  while index <= #source_lines do
    local raw = source_lines[index]

    if in_fence then
      local closing = raw:match("^%s*(`+)%s*$")
      if closing and #closing >= #fence_marker then
        flush_code()
      else
        code[#code + 1] = raw
      end
      index = index + 1
    else
      local alignments, delimiter_pipe = table_delimiter(source_lines[index + 1] or "")
      local header_cells, header_pipe = split_table_row(raw)
      if
        alignments
        and not block_start(raw)
        and #header_cells == #alignments
        and (header_pipe or delimiter_pipe)
      then
        local body = {}
        local next_index = index + 2
        while next_index <= #source_lines and table_continues(source_lines[next_index]) do
          body[#body + 1] = source_lines[next_index]
          next_index = next_index + 1
        end

        local indent = raw:match("^(%s*)") or ""
        local available = opts.width and (opts.width - vim.fn.strdisplaywidth(indent)) or nil
        local table_lines = render_table(raw, alignments, body, available, indent)
        if table_lines then
          -- The border lines take the place of the blank lines Markdown puts
          -- around a block: one empty line above becomes the top border, one
          -- below becomes the bottom border, so the table sits flush.
          if #lines > 0 and lines[#lines] == "" then
            table.remove(lines)
          end
          local offset = #lines
          for row, line in ipairs(table_lines.lines) do
            lines[offset + row] = line
          end
          for row, group in pairs(table_lines.groups) do
            groups[offset + row] = group
          end
          for _, span in ipairs(table_lines.spans) do
            spans[#spans + 1] = {
              row = offset + span.row,
              start_col = span.start_col,
              end_col = span.end_col,
              group = span.group,
            }
          end
          if next_index <= #source_lines and vim.trim(source_lines[next_index]) == "" then
            next_index = next_index + 1
          end
          index = next_index
        else
          -- Too many columns for the window: keep the source, which is more
          -- useful than a grid that cannot fit.
          emit(raw, nil, nil)
          index = index + 1
        end
      else
        local open_marker, lang = raw:match("^%s*(`+)([%w_+%-]*)%s*$")
        if open_marker and #open_marker >= 3 then
          in_fence = true
          fence_marker = open_marker
          fence_lang = (lang ~= "" and lang) or nil
        elseif raw:match("^%s*$") then
          -- Collapse runs of blank lines.
          if row_count() > 0 and lines[#lines] ~= "" then
            lines[#lines + 1] = ""
          end
        else
          local hashes, heading = raw:match("^(#+)%s+(.*)$")
          if hashes then
            local level = math.min(#hashes, 6)
            local body = heading:gsub("%s*#+%s*$", "")
            emit(body, nil, "DshH" .. level)
          elseif raw:match("^%s*[-*_]%s*[-*_]%s*[-*_][%s%-%*_]*$") then
            lines[#lines + 1] = string.rep("─", 40)
            groups[#lines] = "DshHr"
          else
            local quote_indent, quoted = raw:match("^(%s*)>%s?(.*)$")
            if quote_indent then
              emit(quoted, quote_indent .. "│ ", "DshQuote")
            else
              local task_indent, tick, task = raw:match("^(%s*)[-*+]%s+%[([ xX])%]%s+(.*)$")
              if task_indent then
                local box = (tick == "x" or tick == "X") and "☑ " or "☐ "
                emit(task, task_indent .. box, nil, true)
              else
                local bullet_indent, _, bullet_body = raw:match("^(%s*)([-*+])%s+(.*)$")
                local ordered_indent, number, ordered_body = raw:match("^(%s*)(%d+[.)])%s+(.*)$")
                if bullet_indent then
                  emit(bullet_body, bullet_indent .. "• ", nil, true)
                elseif ordered_indent then
                  emit(ordered_body, ordered_indent .. number .. " ", nil, true)
                else
                  emit(raw, nil, nil)
                end
              end
            end
          end
        end
        index = index + 1
      end
    end
  end

  if in_fence then
    flush_code()
  end

  -- Leading blanks cannot occur (they are skipped above); trim trailing ones.
  while #lines > 0 and lines[#lines] == "" do
    table.remove(lines)
  end

  return { lines = lines, spans = spans, virt = virt, groups = groups }
end

M.inline = inline

return M