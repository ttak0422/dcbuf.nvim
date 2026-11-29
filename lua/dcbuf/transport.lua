local M = {}
local sequence, pending = 0, {}

local function complete(id, result, err, retry_after, status)
  local call = pending[id]
  if not call then
    return
  end
  pending[id] = nil
  call.timer:stop()
  call.timer:close()
  vim.schedule(function()
    call.callback(result, err, retry_after, status)
  end)
end

function M.event(id, payload)
  local ok, envelope = pcall(vim.json.decode, payload)
  if not ok or type(envelope) ~= "table" then
    complete(id, nil, "Invalid dcbuf response")
  else
    complete(id, envelope.result, envelope.error, envelope.retry_after, envelope.status)
  end
end

function M.request(binary, request, callback, user_token)
  sequence = sequence + 1
  local id = sequence
  local timer = assert(vim.uv.new_timer())
  pending[id] = { timer = timer, callback = callback }
  timer:start(27000, 0, function()
    complete(id, nil, "dcbuf host did not respond")
  end)
  local ok, sent = pcall(
    vim.fn["dcbuf#notify"],
    binary or vim.fn["dcbuf#binary"](),
    id,
    request,
    user_token or vim.env.DCBUF_USER_TOKEN or ""
  )
  if not ok or sent ~= 1 then
    complete(id, nil, "Could not reach dcbuf; check the binary and goda.vim installation")
  end
end

function M.watch(binary, version, token, channels)
  return vim.fn["dcbuf#watch"](binary or vim.fn["dcbuf#binary"](), version, token, channels)
end

return M
