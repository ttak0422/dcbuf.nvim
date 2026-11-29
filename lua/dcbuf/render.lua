local M = {}
local api = vim.api
local ns = api.nvim_create_namespace("dcbuf")

local function printable(s)
  return (s or ""):gsub("\r", ""):gsub("[%z\1-\8\11\12\14-\31\127]", "")
end

function M.compose(route)
  return route.kind == "history"
end

function M.draft(s)
  if not s.prefix or not M.compose(s.route) then
    return { "" }
  end
  local lines = api.nvim_buf_get_lines(s.buf, 0, -1, false)
  for i, line in ipairs(s.prefix) do
    if lines[i] ~= line then
      return nil
    end
  end
  local draft = vim.list_slice(lines, #s.prefix + 1)
  return #draft > 0 and draft or { "" }
end

function M.status(s, text)
  api.nvim_buf_clear_namespace(s.buf, s.status_ns, 0, -1)
  if text then
    api.nvim_buf_set_extmark(s.buf, s.status_ns, 0, 0, {
      virt_text = { { "  " .. text, "DcBufHint" } },
      virt_text_pos = "eol",
    })
  end
end

function M.draw(s, draft, focus)
  local lines, highlights, rows = {}, {}, {}
  local function put(line, hl)
    lines[#lines + 1] = line
    if hl then
      highlights[#highlights + 1] = { #lines - 1, hl }
    end
    return #lines
  end
  local route = s.route
  put(printable(route.title):gsub("\n", " "), "DcBufTitle")
  put(
    M.compose(route) and "<Enter> Thread  ·  - Back  ·  K Older  ·  R Refresh  ·  q Close"
      or route.kind == "channels" and "<Enter> Open  ·  T Threads  ·  - Back  ·  R Refresh  ·  q Close"
      or "<Enter> Open  ·  - Back  ·  R Refresh  ·  q Close",
    "DcBufHint"
  )
  put("")
  if #s.items == 0 then
    put("No entries", "DcBufHint")
  end
  if M.compose(route) then
    local date
    for _, item in ipairs(s.items) do
      local ts = item.timestamp or ""
      if #ts >= 16 and date ~= ts:sub(1, 10) then
        date = ts:sub(1, 10)
        put("── " .. date .. " ──", "DcBufHint")
      end
      local author = item.author or {}
      local name = author.global_name ~= "" and author.global_name or author.username
      local label = printable(name or "Unknown"):gsub("\n", " ")
      local header = label .. (author.bot and " [BOT]" or "") .. "  " .. ts:sub(12, 16)
      for _, reaction in ipairs(item.reactions or {}) do
        local emoji = reaction.emoji or {}
        local fallback = type(emoji.id) == "string" and (":" .. (emoji.name or "unknown") .. ":")
          or emoji.name
        header = header
          .. "  "
          .. printable(s.config.reactions[emoji.name or ""] or fallback or "?"):gsub("\n", " ")
        if reaction.count > 1 then
          header = header .. " " .. reaction.count
        end
      end
      local row = put(header, "DcBufAuthor")
      rows[row] = { key = item.id }
      for _, line in ipairs(vim.split(printable(item.content), "\n", { plain = true })) do
        rows[put("  " .. line)] = { key = item.id }
      end
      for _, attachment in ipairs(item.attachments or {}) do
        rows[put("  [Attachment: " .. printable(attachment.filename):gsub("\n", " ") .. "]", "DcBufHint")] =
          { key = item.id }
      end
      if type(item.thread) == "table" then
        local thread = {
          kind = "history",
          id = item.thread.id,
          title = route.title .. " › " .. item.thread.name,
          thread = true,
        }
        rows[put("  ↳ " .. printable(item.thread.name):gsub("\n", " "), "DcBufThread")] = {
          key = item.id,
          target = thread,
        }
      end
      put("")
    end
    put(route.thread and "── Reply in thread ──" or "── New message ──", "DcBufHint")
  else
    for _, item in ipairs(s.items) do
      local thread = item.type and item.type >= 10 and item.type <= 12
      local prefix = route.kind == "guilds" and "" or (thread and "↳ " or "#")
      local name = printable(item.name):gsub("\n", " ")
      local kind = route.kind == "guilds" and "channels"
        or ((item.type == 15 or item.type == 16) and "threads" or "history")
      rows[put(prefix .. name, thread and "DcBufThread" or nil)] = {
        key = item.id,
        target = { kind = kind, id = item.id, title = route.title .. " › " .. name, thread = thread },
      }
    end
  end
  local view = api.nvim_win_call(s.win, vim.fn.winsaveview)
  local old_line, old_col = view.lnum, view.col
  local old_rows = s.rows or {}
  local old_prefix = s.prefix and #s.prefix or math.huge
  s.rows = rows
  s.prefix = vim.list_slice(lines, 1)
  local edit = M.compose(route)
  if edit then
    vim.list_extend(lines, draft or { "" })
  end
  local bo = vim.bo[s.buf]
  bo.modifiable = true
  -- Generated history should not be undoable as if it were a user edit.
  local undo = bo.undolevels
  bo.undolevels = -1
  s.painting = true
  api.nvim_buf_set_lines(s.buf, 0, -1, false, lines)
  s.painting = false
  s.last_draft = draft or { "" }
  bo.undolevels = undo
  bo.modifiable = edit
  bo.modified = edit and vim.trim(table.concat(draft or {}, "\n")) ~= ""
  api.nvim_buf_clear_namespace(s.buf, ns, 0, -1)
  for _, hl in ipairs(highlights) do
    api.nvim_buf_set_extmark(s.buf, ns, hl[1], 0, {
      end_row = hl[1] + 1,
      end_col = 0,
      hl_group = hl[2],
      hl_eol = false,
    })
  end
  local dest = focus == "end" and #lines or tonumber(focus)
  if not dest and old_line > old_prefix and edit then
    dest = #s.prefix + (old_line - old_prefix)
  end
  local function anchored(line)
    local old = old_rows[line]
    if not old then
      return line
    end
    local first = line
    while old_rows[first - 1] and old_rows[first - 1].key == old.key do
      first = first - 1
    end
    local start, last
    for row, item in pairs(rows) do
      if item.key == old.key then
        start = math.min(start or row, row)
        last = math.max(last or row, row)
      end
    end
    return start and math.min(start + line - first, last) or line
  end
  if focus then
    api.nvim_win_set_cursor(s.win, { math.min(#lines, dest), tonumber(focus) and 0 or old_col })
  else
    view.lnum = math.min(#lines, dest or anchored(old_line))
    view.topline = math.min(#lines, anchored(view.topline))
    api.nvim_win_call(s.win, function()
      vim.fn.winrestview(view)
    end)
  end
end
return M
