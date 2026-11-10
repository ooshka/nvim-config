-- lua/user/revai/cli.lua
--
-- Runs the `revai` CLI with `--json` and decodes its output.
-- `vim.g.revai_cmd` overrides the command (a list).

local M = {}

local function parse(stdout)
  return pcall(vim.json.decode, stdout or "", { luanil = { object = true, array = true } })
end

-- Returns data, or nil, the error and any output the failed command still
-- wrote (a send saved but not posted prints its message before failing).
local function decode(out)
  if out.code ~= 0 then
    local ok, err = pcall(vim.json.decode, out.stderr or "")
    local msg = ok and type(err) == "table" and err.error or vim.trim(out.stderr or "")
    local has_partial, partial = parse(out.stdout)
    return nil, msg ~= "" and msg or ("revai exited with " .. out.code), has_partial and partial or nil
  end
  local ok, data = parse(out.stdout)
  if not ok then return nil, "invalid JSON output" end
  return data
end

-- Runs `revai <args> --json` in `root`. Synchronous without `cb`, returning
-- data or nil, an error and any partial output. With `cb`, calls
-- `cb(data, err, partial)` on the main loop
-- and returns the process handle (nil when it could not start).
function M.run(root, args, opts, cb)
  opts = opts or {}
  local cmd = vim.list_extend(vim.deepcopy(vim.g.revai_cmd or { "revai" }), args)
  table.insert(cmd, "--json")
  local sys_opts = { cwd = root, text = true, stdin = opts.stdin }
  if cb then
    local ok, handle = pcall(vim.system, cmd, sys_opts, function(out)
      vim.schedule(function() cb(decode(out)) end)
    end)
    if not ok then
      vim.schedule(function() cb(nil, "could not run revai: " .. tostring(handle)) end)
      return nil
    end
    return handle
  end
  local ok, proc = pcall(vim.system, cmd, sys_opts)
  if not ok then return nil, "could not run revai: " .. tostring(proc) end
  return decode(proc:wait())
end

function M.report(err)
  vim.notify("revai: " .. err, vim.log.levels.ERROR)
end

return M
