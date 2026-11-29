local api = vim.api
local transport = require("dcbuf.transport")
local keyring = require("dcbuf.keyring")
local render = require("dcbuf.render")
local M = {}
local views, serial, throttle = {}, 0, 0
local defaults = { confirm_send = true, page_size = 50, reactions = {}, keymaps = true }
local config = vim.deepcopy(defaults)
local user_token, logging_in, skip_saved
local frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local root = { kind = "guilds", title = "Discord" }

local function live(s)
  return api.nvim_buf_is_valid(s.buf)
    and api.nvim_win_is_valid(s.win)
    and api.nvim_win_get_buf(s.win) == s.buf
end

local function notify(message)
  vim.notify(message, vim.log.levels.WARN, { title = "DcBuf" })
end

local watched, watch_token, version, first_version = {}, "", 0, 0
local function update_gateway()
  local channels, seen = {}, {}
  local token = vim.env.DCBUF_USER_TOKEN or ""
  if token == "" then
    token = user_token or ""
  end
  for _, s in pairs(views) do
    local route = s.route
    if token ~= "" and live(s) and route.kind == "history" and route.guild_id and not seen[route.id] then
      seen[route.id] = true
      channels[#channels + 1] = { guild = route.guild_id, channel = route.id, thread = route.thread == true }
    end
  end
  table.sort(channels, function(a, b)
    return a.channel < b.channel
  end)
  if #channels == 0 then
    token = ""
  end
  if token == watch_token and vim.deep_equal(channels, watched) then
    return
  end
  version = version + 1
  if token ~= watch_token then
    first_version = version
  end
  local ok, sent = pcall(transport.watch, config.binary, version, token, channels)
  if ok and sent == 1 then
    watched, watch_token = channels, token
  else
    notify("Could not update the Discord Gateway subscription. Use R to refresh.")
  end
end

local function secret(prompt)
  local ok, value = pcall(vim.fn.inputsecret, prompt)
  return ok and value ~= "" and value or nil
end

local function login(s, done)
  local enter, clipboard, password =
    "Enter existing user token", "Use user token from clipboard", "Email and password"
  local function save(token)
    keyring.run("save", token, function(saved)
      if not saved then
        notify("Could not save the login in the system keyring; using it for this session only.")
      end
      done(token)
    end)
  end
  local function auth_request(query, token, callback)
    transport.request(s.config.binary, query, function(result, err, retry_after)
      if retry_after and retry_after > 0 then
        throttle = math.max(throttle, vim.uv.now() + retry_after * 1000)
      end
      if not live(s) then
        done(nil, "Login cancelled.")
      elseif not result then
        done(nil, err or "Discord did not confirm the login.")
      else
        callback(result)
      end
    end, token)
  end
  local function choose(choice)
    if not choice or not live(s) then
      done(nil, "Login cancelled.")
      return
    end
    if choice == password then
      local ok, email = pcall(vim.fn.input, "Discord email: ")
      local pass = ok and email ~= "" and secret("Discord password: ")
      if not pass then
        done(nil, "Login cancelled.")
        return
      end
      auth_request({ op = "login", email = email, password = pass }, "", function(result)
        if result.token then
          save(result.token)
        elseif result.mfa then
          vim.ui.select(
            { enter, clipboard },
            { prompt = "Discord requires MFA. Use an existing user token:" },
            choose
          )
        else
          done(nil, "Discord did not return a login token.")
        end
      end)
      return
    end
    local token
    if choice == clipboard then
      local ok, value = pcall(vim.fn.getreg, "+")
      if not ok or vim.trim(value) == "" then
        done(nil, "No token available from the clipboard.")
        return
      end
      token = vim.trim(value)
    else
      token = secret("Discord user token: ")
      if not token then
        done(nil, "Login cancelled.")
        return
      end
      token = vim.trim(token)
    end
    auth_request({ op = "validate_token" }, token, function()
      save(token)
    end)
  end
  vim.ui.select({ enter, clipboard, password }, { prompt = "Sign in to Discord:" }, choose)
end

local function authenticate(s, done)
  if logging_in then
    done(nil, "Authentication in progress; refresh when it finishes.")
    return
  end
  logging_in = true
  local function finish(token, err)
    logging_in = false
    user_token = token
    s.retry_login = not token
    if not token and err then
      err = err .. " Run :DcBuf or press R to try again."
    end
    done(token, err)
  end
  local function prompt()
    if live(s) then
      login(s, finish)
    else
      finish(nil, "Login cancelled.")
    end
  end
  if skip_saved then
    prompt()
  else
    keyring.run("load", nil, function(found, token)
      if found then
        finish(token)
      else
        prompt()
      end
    end)
  end
end

function M.logout()
  if logging_in or next(views) then
    notify("Finish authentication and close DcBuf views before logging out.")
    return
  end
  logging_in = true
  user_token, skip_saved = nil, true
  update_gateway()
  keyring.run("delete", nil, function(ok)
    logging_in = false
    if not ok then
      notify("Session cleared. Could not confirm deletion from the system keyring.")
    else
      vim.notify("Saved DcBuf login cleared.")
    end
  end)
end

local function status(s, value)
  if not live(s) then
    return
  end
  s.status_generation = (s.status_generation or 0) + 1
  local generation = s.status_generation
  if not value then
    render.status(s)
    return
  end
  local function tick(n)
    if not live(s) or s.status_generation ~= generation then
      return
    end
    render.status(s, frames[n] .. " " .. value)
    vim.defer_fn(function()
      tick(n % #frames + 1)
    end, 90)
  end
  tick(1)
end

local function request(s, query, callback)
  local remaining = throttle - vim.uv.now()
  if remaining > 0 then
    callback(nil, ("Discord rate limit; retry in %.1fs"):format(remaining / 1000), 429)
    return
  end
  local function dispatch(token, retry)
    transport.request(s.config.binary, query, function(data, err, retry_after, code)
      if retry_after and retry_after > 0 then
        throttle = math.max(throttle, vim.uv.now() + retry_after * 1000)
      end
      if code == 401 and token and token == user_token and (vim.env.DCBUF_USER_TOKEN or "") == "" then
        user_token, skip_saved = nil, true
        s.retry_login = true
        update_gateway()
        if retry and query.op ~= "send" and live(s) then
          authenticate(s, function(fresh, reason)
            if fresh then
              dispatch(fresh, false)
            else
              callback(nil, reason, 401)
            end
          end)
          return
        end
      end
      if data then
        s.retry_login = false
      end
      callback(data, err, code)
    end, token)
  end
  if (vim.env.DCBUF_USER_TOKEN or "") ~= "" then
    dispatch(nil, false)
  elseif user_token then
    dispatch(user_token, true)
  elseif query.op == "send" then
    callback(nil, "Refresh to sign in before posting", 401)
  else
    authenticate(s, function(token, err)
      if token then
        dispatch(token, true)
      else
        callback(nil, err, 401)
      end
    end)
  end
end

local function id_lt(a, b)
  if #a ~= #b then
    return #a < #b
  end
  return a < b
end

local function merge(left, right)
  local seen, result = {}, {}
  for _, list in ipairs({ right, left }) do
    for _, item in ipairs(list) do
      if not seen[item.id] then
        seen[item.id] = true
        result[#result + 1] = item
      end
    end
  end
  table.sort(result, function(a, b)
    return id_lt(a.id, b.id)
  end)
  return result
end

local function safe_draft(s)
  if s.repairing then
    return nil
  end
  local draft = render.draft(s)
  if not draft then
    notify("History is read-only. Undo edits above the compose divider.")
    return nil
  end
  return draft
end

-- Walk back from the newest page only when new traffic has pushed the
-- previous newest message out of it. Publish the refresh as one snapshot.
local function refresh_history(s, query, done, anchor)
  local newest = anchor or s.items[#s.items].id
  local fetched = {}
  local function page(batch, err)
    if not batch or not live(s) then
      done(nil, err)
      return
    end
    local oldest
    for _, item in ipairs(batch) do
      if query.before and not id_lt(item.id, query.before) then
        done(nil, "Discord returned a repeated history page.")
        return
      end
      if not oldest or id_lt(item.id, oldest) then
        oldest = item.id
      end
      fetched[#fetched + 1] = item
    end
    if #batch < query.limit then
      done(fetched, nil, false)
    elseif id_lt(newest, oldest) then
      query.before = oldest
      request(s, query, page)
    else
      -- The fetched interval is authoritative for edits and deletions.
      for _, item in ipairs(s.items) do
        if not id_lt(item.id, oldest) then
          break
        end
        fetched[#fetched + 1] = item
      end
      done(fetched, nil, s.has_older)
    end
  end
  request(s, query, page)
end

local function load(s, route, mode, success, anchor)
  if s.reading or s.posting then
    return
  end
  local draft = safe_draft(s)
  if not draft then
    return
  end
  if mode == "navigate" and vim.trim(table.concat(draft, "\n")) ~= "" then
    notify("Send or clear the draft before navigating.")
    return
  end
  local older = mode == "older"
  status(s, older and "Loading older messages" or "Loading")
  s.reading = true
  local query = {
    op = route.kind,
    id = route.id,
    limit = s.config.page_size,
    before = older and s.items[1].id or nil,
  }
  local function loaded(data, err, refreshed_has_older)
    s.reading = false
    status(s)
    if not live(s) then
      return
    end
    if not data then
      notify(err)
      return
    end
    local function apply()
      if not s.reading then
        return
      end
      s.reading = false
      if not live(s) then
        return
      end
      local fresh = safe_draft(s)
      if not fresh then
        return
      end
      if mode == "navigate" and vim.trim(table.concat(fresh, "\n")) ~= "" then
        notify("Draft kept. Run the navigation again after sending or clearing it.")
        return
      end
      if route.kind == "history" then
        s.has_older = #data == s.config.page_size
        if refreshed_has_older ~= nil then
          s.has_older = refreshed_has_older
        end
        if older then
          data = merge(s.items, data)
        else
          data = merge({}, data)
        end
      end
      s.items, s.route = data, route
      update_gateway()
      local focus = success and success()
      render.draw(s, mode == "navigate" and nil or fresh, focus)
    end
    s.reading = true
    if vim.api.nvim_get_current_buf() == s.buf and vim.fn.mode():match("^[iR]") then
      api.nvim_create_autocmd({ "InsertLeave", "BufLeave" }, {
        buffer = s.buf,
        once = true,
        callback = function()
          vim.schedule(apply)
        end,
      })
    else
      apply()
    end
  end
  if mode == "refresh" and route.kind == "history" and #s.items > 0 then
    refresh_history(s, query, loaded, anchor)
  else
    request(s, query, function(data, err)
      loaded(data, err)
    end)
  end
end

-- Coalesce bursts and keep background refreshes out of insert mode, in-flight
-- reads/writes and Discord's rate-limit window.
local function queue_refresh(s, anchor)
  local route = s.route
  local pending = s.gateway_pending
  if pending and pending.route == route then
    if id_lt(anchor, pending.anchor) then
      pending.anchor = anchor
    end
    return
  end
  pending = { route = route, anchor = anchor }
  s.gateway_pending = pending
  local function flush()
    if s.gateway_pending ~= pending then
      return
    end
    if live(s) and s.route == route and watch_token ~= "" then
      local wait = throttle - vim.uv.now()
      if
        s.posting
        or s.reading
        or s.repairing
        or wait > 0
        or (api.nvim_get_current_buf() == s.buf and vim.fn.mode():match("^[iR]"))
      then
        vim.defer_fn(flush, math.max(250, wait))
        return
      end
      s.gateway_pending = nil
      load(s, route, "refresh", nil, pending.anchor)
    else
      s.gateway_pending = nil
    end
  end
  vim.defer_fn(flush, 500)
end

function M.gateway(generation, channel, id, event)
  vim.schedule(function()
    if generation < first_version or watch_token == "" then
      return
    end
    if event == "unavailable" then
      notify("Discord rejected the Gateway connection. Use R to refresh.")
      return
    end
    for _, s in pairs(views) do
      if live(s) and s.route.kind == "history" and (channel == "" or channel == s.route.id) then
        local first, last = s.items[1], s.items[#s.items]
        if not first then
          queue_refresh(s, "0")
        elseif id == "" then
          queue_refresh(s, first.id)
        elseif id_lt(last.id, id) then
          queue_refresh(s, last.id)
        elseif not id_lt(id, first.id) then
          queue_refresh(s, id)
        end
      end
    end
  end)
end

local function back(s)
  local prev = s.stack[#s.stack]
  if not prev then
    return
  end
  load(s, prev.route, "navigate", function()
    table.remove(s.stack)
    return prev.line
  end)
end

local function enter(s, threads)
  local pos = api.nvim_win_get_cursor(s.win)
  local row = s.rows and s.rows[pos[1]]
  if not row or not row.target then
    return
  end
  local route = vim.deepcopy(row.target)
  if threads then
    if s.route.kind ~= "channels" or route.thread then
      return
    end
    route.kind = "threads"
    route.title = route.title .. " › Active threads"
  end
  route.guild_id = s.route.kind == "channels" and s.route.id or s.route.guild_id
  local parent = s.route
  load(s, route, "navigate", function()
    s.stack[#s.stack + 1] = { route = parent, line = pos[1] }
    return render.compose(route) and "end" or 4
  end)
end

local function send(s)
  if not live(s) or not render.compose(s.route) or s.reading or s.posting then
    error("Wait for DcBuf to finish loading or posting.")
  end
  local draft = safe_draft(s)
  if not draft then
    error("Undo changes to history before sending.")
  end
  local content = table.concat(draft, "\n")
  if vim.trim(content) == "" then
    return
  end
  if vim.str_utfindex(content, "utf-16") > 2000 then
    error("Discord messages are limited to 2000 characters; draft kept.")
  end
  if s.uncertain then
    error(
      "Previous send is unconfirmed. Inspect Discord history before retrying; use :DcBufResolve once checked."
    )
  end
  if
    s.config.confirm_send and vim.fn.confirm("Send to " .. s.route.title .. "?", "&Send\n&Cancel", 2) ~= 1
  then
    return
  end
  local nonce =
    vim.fn.sha256(tostring(vim.uv.hrtime()) .. ":" .. vim.uv.os_getpid() .. ":" .. s.buf):sub(1, 24)
  s.posting = true
  vim.bo[s.buf].modifiable = false
  status(s, "Sending")
  request(s, { op = "send", id = s.route.id, content = content, nonce = nonce }, function(message, err, code)
    s.posting = false
    status(s)
    if not api.nvim_buf_is_valid(s.buf) then
      if not message then
        notify("Send not confirmed: " .. err)
      end
      return
    end
    vim.bo[s.buf].modifiable = true
    if not message then
      s.uncertain = not code or code >= 500
      notify((s.uncertain and "Send not confirmed. " or "Not sent. ") .. err .. "; draft kept.")
      return
    end
    s.items = merge(s.items, { message })
    if live(s) then
      render.draw(s, { "" }, "end")
    else
      -- The user switched buffers during the send. Do not reopen it.
      vim.bo[s.buf].modified = false
      api.nvim_buf_delete(s.buf, { force = false })
    end
  end)
end

local function close(s)
  if s.posting or vim.bo[s.buf].modified then
    notify("Send or clear the draft before closing.")
    return
  end
  api.nvim_win_set_buf(
    s.win,
    api.nvim_buf_is_valid(s.previous) and s.previous or api.nvim_create_buf(true, false)
  )
  if api.nvim_buf_is_valid(s.buf) and #vim.fn.win_findbuf(s.buf) == 0 then
    api.nvim_buf_delete(s.buf, { force = false })
  end
end

api.nvim_create_autocmd("WinClosed", {
  callback = function(ev)
    local win = tonumber(ev.match)
    vim.schedule(function()
      for buf, s in pairs(views) do
        if s.win == win and api.nvim_buf_is_valid(buf) then
          local other = vim.fn.win_findbuf(buf)[1]
          if other then
            s.win = other
          elseif not s.posting and not vim.bo[buf].modified then
            api.nvim_buf_delete(buf, { force = false })
          end
        end
      end
    end)
  end,
})

-- BufWriteCmd alone cannot distinguish :w from :wall or an autosave.
local direct_write
api.nvim_create_autocmd("CmdlineLeave", {
  pattern = ":",
  callback = function()
    direct_write = nil
    local s = views[api.nvim_get_current_buf()]
    if not s or s.win ~= api.nvim_get_current_win() or vim.v.event.abort then
      return
    end
    local cmd = vim.trim(vim.fn.getcmdline())
    if cmd == "" or not vim.startswith("write", cmd) then
      return
    end
    local ticket = { buf = s.buf }
    direct_write = ticket
    vim.schedule(function()
      if direct_write == ticket then
        direct_write = nil
      end
    end)
  end,
})

function M.setup(opts)
  config = vim.tbl_extend("force", defaults, opts or {})
  assert(
    type(config.page_size) == "number"
      and config.page_size % 1 == 0
      and config.page_size >= 1
      and config.page_size <= 100,
    "dcbuf page_size must be an integer from 1 to 100"
  )
  assert(type(config.reactions) == "table", "dcbuf reactions must be a table")
  for key, value in pairs(config.reactions) do
    assert(
      type(key) == "string" and type(value) == "string",
      "dcbuf reaction names and labels must be strings"
    )
  end
end

function M.toggle()
  local win, previous = api.nvim_get_current_win(), api.nvim_get_current_buf()
  if views[previous] then
    local active = views[previous]
    if not api.nvim_win_is_valid(active.win) then
      active.win = win
    end
    if active.win ~= win then
      notify("Open DcBuf from a different buffer to start an independent view.")
      return
    end
    if active.retry_login then
      load(active, active.route, "refresh")
    else
      close(active)
    end
    return
  end
  for buf, view in pairs(views) do
    if not api.nvim_win_is_valid(view.win) and vim.bo[buf].modified and not view.posting then
      view.win, view.previous = win, previous
      api.nvim_win_set_buf(win, buf)
      return
    end
  end
  serial = serial + 1
  local buf = api.nvim_create_buf(false, true)
  local s = {
    buf = buf,
    win = win,
    previous = previous,
    route = root,
    items = {},
    stack = {},
    config = vim.deepcopy(config),
    status_ns = api.nvim_create_namespace("dcbuf-status"),
  }
  views[buf] = s
  api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, first_line)
      if s.painting or s.repairing or not render.compose(s.route) then
        return
      end
      if first_line >= #s.prefix then
        s.last_draft = api.nvim_buf_get_lines(buf, #s.prefix, -1, false)
        return
      end
      -- Restore the last valid contents outside the on_lines text lock.
      s.repairing = true
      vim.schedule(function()
        if api.nvim_buf_is_valid(buf) then
          if live(s) then
            render.draw(s, s.last_draft)
          else
            local lines = vim.list_slice(s.prefix, 1)
            vim.list_extend(lines, s.last_draft)
            api.nvim_buf_set_lines(buf, 0, -1, false, lines)
            vim.bo[buf].modified = vim.trim(table.concat(s.last_draft, "\n")) ~= ""
          end
          notify("Edit the draft below the divider; message history is read-only.")
        end
        s.repairing = false
      end)
    end,
  })
  api.nvim_buf_set_name(buf, "dcbuf://view/" .. serial)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].undofile = false
  vim.bo[buf].filetype = "dcbuf"
  api.nvim_win_set_buf(win, buf)
  api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      views[buf] = nil
      vim.schedule(update_gateway)
    end,
  })
  api.nvim_create_autocmd({ "BufWinEnter", "BufWinLeave" }, {
    buffer = buf,
    callback = function()
      vim.schedule(update_gateway)
    end,
  })
  api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function(ev)
      if ev.match ~= api.nvim_buf_get_name(buf) then
        error("DcBuf only accepts :w without a filename.")
      end
      if not direct_write or direct_write.buf ~= buf then
        return
      end
      direct_write = nil
      send(s)
    end,
  })
  api.nvim_create_autocmd({ "FileWriteCmd", "FileAppendCmd" }, {
    buffer = buf,
    callback = function()
      error("DcBuf only accepts :w without a filename or range.")
    end,
  })
  local function refresh()
    load(s, s.route, "refresh")
  end
  local function older()
    if render.compose(s.route) and s.has_older and s.items[1] then
      load(s, s.route, "older")
    end
  end
  local commands = {
    DcBufOpen = function()
      enter(s)
    end,
    DcBufThreads = function()
      enter(s, true)
    end,
    DcBufBack = function()
      back(s)
    end,
    DcBufOlder = older,
    DcBufRefresh = refresh,
    DcBufClose = function()
      close(s)
    end,
    DcBufResolve = function()
      if not s.uncertain then
        return
      end
      if
        vim.fn.confirm("Have you checked Discord history for the previous send?", "&Yes\n&Cancel", 2) == 1
      then
        s.uncertain = false
      end
    end,
  }
  for name, fn in pairs(commands) do
    api.nvim_buf_create_user_command(buf, name, fn, {})
  end
  if s.config.keymaps then
    for lhs, name in pairs({
      ["<CR>"] = "DcBufOpen",
      T = "DcBufThreads",
      ["-"] = "DcBufBack",
      K = "DcBufOlder",
      R = "DcBufRefresh",
      q = "DcBufClose",
    }) do
      vim.keymap.set("n", lhs, commands[name], { buffer = buf, desc = name })
    end
  end
  for group, link in pairs({
    DcBufTitle = "Title",
    DcBufHint = "Comment",
    DcBufThread = "Special",
    DcBufAuthor = "Identifier",
  }) do
    api.nvim_set_hl(0, group, { default = true, link = link })
  end
  render.draw(s)
  load(s, root, "refresh", function()
    return 4
  end)
end

return M
