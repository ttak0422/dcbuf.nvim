local M = {}

-- Keep the secret on stdin, never in the process argument list.
function M.run(action, token, done)
  local cmd, input
  if vim.fn.has("mac") == 1 then
    local security = "/usr/bin/security"
    if action == "save" then
      cmd = { security, "-i" }
      input = "add-generic-password -U -s dcbuf.nvim -a discord -w " .. vim.base64.encode(token) .. "\n"
    else
      cmd = {
        security,
        action == "load" and "find-generic-password" or "delete-generic-password",
        "-s",
        "dcbuf.nvim",
        "-a",
        "discord",
      }
      if action == "load" then
        table.insert(cmd, "-w")
      end
    end
  elseif vim.fn.executable("secret-tool") == 1 then
    local commands = { load = "lookup", save = "store", delete = "clear" }
    cmd = { "secret-tool", commands[action] }
    if action == "save" then
      table.insert(cmd, "--label=dcbuf.nvim Discord login")
      input = token
    end
    vim.list_extend(cmd, { "service", "dcbuf.nvim", "account", "discord" })
  else
    done(false)
    return
  end
  local started = pcall(vim.system, cmd, { stdin = input, text = true, timeout = 30000 }, function(result)
    vim.schedule(function()
      if action == "delete" and vim.fn.has("mac") == 1 and result.code == 44 then
        done(true) -- Item already absent.
        return
      end
      if result.code ~= 0 then
        done(false)
        return
      end
      if action ~= "load" then
        done(true)
        return
      end
      local value = vim.trim(result.stdout or "")
      if vim.fn.has("mac") == 1 then
        local ok, decoded = pcall(vim.base64.decode, value)
        value = ok and decoded or ""
      end
      done(value ~= "", value)
    end)
  end)
  if not started then
    done(false)
  end
end

return M
