vim.opt.rtp:prepend(vim.fn.getcwd())
vim.cmd.runtime("plugin/dcbuf.lua")
local requests = {}
vim.env.DCBUF_USER_TOKEN = nil
local saved = "expired-token"
local loads = 0
require("dcbuf.keyring").run = function(action, token, done)
  if action == "load" then
    loads = loads + 1
    done(saved ~= nil, saved)
  else
    saved = token
    done(true)
  end
end
vim.fn.input = function(prompt)
  assert(prompt == "Discord email: ")
  return "fixture@example.com"
end
local answers = { { "Discord password: ", "test password" }, { "Discord user token: ", "rejected-token" } }
vim.fn.inputsecret = function(prompt)
  local answer = assert(table.remove(answers, 1))
  assert(prompt == answer[1])
  return answer[2]
end
local transport = require("dcbuf.transport")
local subscriptions, generation
transport.watch = function(_, version, _, channels)
  subscriptions, generation = channels, version
  return 1
end
transport.request = function(_, query, cb, token)
  requests[#requests + 1] = { query = query, reply = cb, token = token }
end
local function reply(op, data, err, status)
  local request = assert(table.remove(requests, 1))
  assert(request.query.op == op, vim.inspect(request.query))
  request.reply(data, err, nil, status)
  return request.query
end
local function items()
  return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end
local function find(text)
  for i, line in ipairs(items()) do
    if line:find(text, 1, true) then
      return i
    end
  end
end
local function select(text)
  vim.api.nvim_win_set_cursor(0, { assert(find(text), text), 0 })
  vim.cmd.DcBufOpen()
end
local function draft(text)
  vim.api.nvim_buf_set_lines(0, -2, -1, false, { text })
end
local function command(text)
  vim.api.nvim_feedkeys(":" .. text .. vim.keycode("<CR>"), "nx", false)
end
local function message(id, content, thread)
  return {
    id = id,
    content = content,
    timestamp = "2026-11-29T07:34:00Z",
    author = { username = "tester", global_name = "" },
    thread = thread,
  }
end
require("dcbuf").setup({ confirm_send = false, page_size = 2 })
local original = vim.api.nvim_get_current_buf()
vim.wo.list = true
vim.cmd.DcBuf()
local first = vim.api.nvim_get_current_buf()
assert(vim.bo.filetype == "dcbuf")
local select_ui, getreg = vim.ui.select, vim.fn.getreg
local steps = {
  { "Sign in to Discord:", "Email and password" },
  { "Discord requires MFA. Use an existing user token:", "Enter existing user token" },
  { "Sign in to Discord:", "Use user token from clipboard" },
}
vim.ui.select = function(options, opts, choose)
  local step = assert(table.remove(steps, 1))
  assert(opts.prompt == step[1] and vim.tbl_contains(options, step[2]))
  choose(step[2])
end
vim.fn.getreg = function(reg)
  assert(reg == "+")
  return "new-token\n"
end
reply("guilds", nil, "expired", 401)
reply("login", { mfa = true })
assert(requests[1].token == "rejected-token")
reply("validate_token", nil, "Discord rejected the token (401)", 401)
assert(saved == "expired-token" and #requests == 0)
vim.cmd.DcBuf()
assert(vim.api.nvim_get_current_buf() == first)
assert(saved == "expired-token" and requests[1].token == "new-token")
reply("validate_token", true)
vim.ui.select, vim.fn.getreg = select_ui, getreg
assert(#answers == 0 and #steps == 0 and requests[1].token == "new-token")
assert(saved == "new-token" and loads == 1)
reply("guilds", { { id = "100", name = "Test server" } })
select("Test server")
local channels = { { id = "101", name = "general", type = 0 }, { id = "104", name = "forum", type = 15 } }
reply("channels", channels)
vim.api.nvim_win_set_cursor(0, { assert(find("#general")), 0 })
vim.cmd.DcBufThreads()
assert(reply("threads", nil, "list active threads: Discord denied access (HTTP 403)", 403).id == "101")
assert(find("#general") and find("#forum") and #requests == 0)
select("#forum")
assert(reply("threads", { { id = "105", name = "forum post", parent_id = "104", type = 11 } }).id == "104")
select("forum post")
assert(reply("history", {}).id == "105" and subscriptions[1].guild == "100")
vim.cmd.DcBufBack()
assert(reply("threads", {}).id == "104")
vim.cmd.DcBufBack()
assert(reply("channels", channels).id == "100")
select("#general")
local thread = { id = "2000000000000000001", name = "fixture thread" }
local first_message = message(thread.id, "日本語", thread)
reply("history", { first_message, message("2000000000000000002", "second") })
assert(find("日本語") < find("second"))
vim.cmd.DcBufOlder()
local older = reply("history", { message("999999999999999999", "past") })
assert(older.before == "2000000000000000001" and find("past") < find("日本語"))
vim.api.nvim_win_set_cursor(0, { assert(find("past")), 2 })
vim.cmd.DcBufRefresh()
reply("history", { message("2000000000000000004", "newest"), message("2000000000000000003", "new") })
assert(not find("newest"))
local bridge = reply("history", { message("2000000000000000002", "edited second"), first_message })
assert(bridge.before == "2000000000000000003")
assert(find("past") < find("edited second") and find("edited second") < find("newest"))
assert(vim.api.nvim_win_get_cursor(0)[1] == find("past"))
vim.cmd.DcBufOlder()
assert(#requests == 0, "refresh should preserve the exhausted older-page cursor")
select("fixture thread")
assert(reply("history", {}).id == "2000000000000000001")
assert(find("Reply in thread"))
assert(subscriptions[1].channel == thread.id and subscriptions[1].guild == "100" and subscriptions[1].thread)
draft("do not lose")
require("dcbuf").gateway(generation, thread.id, "3000000000000000000", "MESSAGE_CREATE")
assert(vim.wait(2500, function()
  return #requests > 0
end))
assert(reply("history", { message("3000000000000000000", "live reply") }).id == thread.id)
assert(find("live reply") and items()[#items()] == "do not lose")
local title = items()[1]
vim.api.nvim_buf_set_lines(0, 0, 1, false, { "accidental history edit" })
assert(vim.wait(500, function()
  return items()[1] == title
end))
assert(items()[#items()] == "do not lose" and vim.bo.modified)
vim.cmd.DcBufBack()
assert(#requests == 0)
vim.cmd.DcBufRefresh()
reply("history", { message("3000000000000000000", "reply") })
assert(items()[#items()] == "do not lose")
local ok = pcall(vim.cmd, "write other.txt")
assert(not ok and #requests == 0)
command("wall")
vim.cmd.write()
assert(#requests == 0 and vim.bo.modified and items()[#items()] == "do not lose")
command("w")
assert(not vim.bo.modifiable)
reply("send", nil, "test rejection", 403)
assert(vim.bo.modifiable and vim.bo.modified and items()[#items()] == "do not lose")
command("write")
local sent = reply("send", message("3000000000000000001", "do not lose"))
assert(sent.content == "do not lose" and #sent.nonce == 24)
assert(find("do not lose") < find("Reply in thread") and not vim.bo.modified)
draft("maybe")
command("w")
reply("send", nil, "timeout")
command("w")
assert(#requests == 0 and vim.bo.modified)
draft("")
vim.bo.modified = false
vim.cmd.vnew()
local second_original = vim.api.nvim_get_current_buf()
vim.cmd.DcBuf()
local second = vim.api.nvim_get_current_buf()
assert(first ~= second)
reply("guilds", {})
vim.cmd.DcBuf()
assert(vim.api.nvim_get_current_buf() == second_original and vim.api.nvim_buf_is_valid(first))
vim.cmd.wincmd("p")
vim.cmd.DcBuf()
assert(vim.api.nvim_get_current_buf() == original and vim.wo.list)
vim.cmd.vnew()
vim.cmd.DcBuf()
local closed = vim.api.nvim_get_current_buf()
reply("guilds", {})
vim.cmd.close()
assert(vim.wait(500, function()
  return not vim.api.nvim_buf_is_valid(closed)
end))
vim.cmd.vnew()
vim.cmd.DcBuf()
local orphan = vim.api.nvim_get_current_buf()
reply("guilds", { { id = "100", name = "Test server" } })
select("Test server")
reply("channels", { { id = "101", name = "general", type = 0 } })
select("#general")
reply("history", {})
draft("recover me")
vim.cmd.close()
vim.cmd.DcBuf()
assert(vim.api.nvim_get_current_buf() == orphan and items()[#items()] == "recover me")
draft("")
vim.bo.modified = false
vim.cmd.DcBufClose()
vim.cmd.DcBufLogout()
assert(saved == nil and vim.fn.exists(":DcBufLogin") == 0)
print("PASS: DcBuf commands, pagination, threads, guarded sending and independent windows")
