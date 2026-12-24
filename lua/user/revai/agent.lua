-- lua/user/revai/agent.lua
--
-- Starts review agent requests and reports their results. revai owns the
-- runs: it answers every waiting thread as one batch, refuses a request while
-- a run is active, marks the threads a run will answer as pending, and
-- cancels runs.

local cli = require("user.revai.cli")

local M = {}

-- Requests started from this Neovim whose results have not come back yet.
local in_flight = 0

local function set_in_flight(delta)
  in_flight = in_flight + delta
  local ok, lualine = pcall(require, "lualine")
  if ok then lualine.refresh() end
end

function M.is_busy()
  return in_flight > 0
end

-- Asks the agent to "reply" to every waiting thread, to "review" the change
-- or to "audit" the threads on the PR against its latest commit, in the
-- background.
function M.request(root, kind)
  set_in_flight(1)
  cli.run(root, { "agent", kind }, nil, function(out, err)
    set_in_flight(-1)
    if not out then return cli.report(err) end
    if out.cancelled then return vim.notify("Review agent: cancelled") end
    local held = out.held and #out.held > 0
      and "\nleft to you, with the agent or unposted: " .. table.concat(out.held, " ") or ""
    if #out.runs == 0 then
      return vim.notify(kind == "audit" and "Review agent: no threads to audit" .. held
        or "Review agent: no threads are waiting on it")
    end
    for _, run in ipairs(out.runs) do
      local summary = vim.trim(run.result or "")
      local text = string.format("Review agent (%s, $%.2f · review $%.2f): %s", run.request,
        run.cost, run.total_cost, summary ~= "" and summary or "done")
      if run.opened and #run.opened > 0 then
        text = text .. string.format("\nopened %d thread%s", #run.opened, #run.opened == 1 and "" or "s")
      end
      if run.request == "audit" then
        text = text .. string.format("\n%d addressed · %d need work · %d untouched",
          #(run.addressed or {}), #(run.needs_work or {}), #(run.untouched or {})) .. held
      end
      local level
      if run.unanswered and #run.unanswered > 0 then
        text = text .. "\nunanswered: " .. table.concat(run.unanswered, " ")
        level = vim.log.levels.WARN
      end
      vim.notify(text, level)
    end
  end)
end

-- The active run of the review at `root`, or nil.
function M.running(root)
  local s = cli.run(root, { "status" })
  return s and s.agent
end

local function current_root()
  local root = require("user.revai").git_root(vim.api.nvim_buf_get_name(0))
  if not root then vim.notify("Review agent: not inside a git repository", vim.log.levels.WARN) end
  return root
end

local function with_root(fn)
  return function()
    local root = current_root()
    if root then fn(root) end
  end
end

local function simple(args, done)
  return function(root)
    local _, err = cli.run(root, args)
    if err then return cli.report(err) end
    vim.notify(done)
  end
end

-- Prompts for the developer's focus for the agent, prefilled with the current
-- one. An empty answer clears it; cancelling leaves it unchanged.
function M.set_focus(root)
  local cur, err = cli.run(root, { "focus" })
  if not cur then return cli.report(err) end
  local default = vim.trim((cur.focus or ""):gsub("%s*\n%s*", " "))
  vim.ui.input({ prompt = "Review agent focus: ", default = default }, function(text)
    if text == nil then return end
    text = vim.trim(text)
    local args = text == "" and { "focus", "--clear" } or { "focus", "--set" }
    local _, set_err = cli.run(root, args, { stdin = text ~= "" and text .. "\n" or nil })
    if set_err then return cli.report(set_err) end
    vim.notify(text == "" and "Review agent: focus cleared" or ("Review agent focus: " .. text))
  end)
end

function M.setup()
  local map = vim.keymap.set
  map("n", "<leader>mr", with_root(function(root) M.request(root, "review") end),
    { desc = "Review agent: review the change" })
  map("n", "<leader>ma", with_root(function(root) M.request(root, "reply") end),
    { desc = "Review agent: answer all waiting threads" })
  map("n", "<leader>mv", with_root(function(root) M.request(root, "audit") end),
    { desc = "Review agent: verify PR threads against the latest push (audit)" })
  map("n", "<leader>mf", with_root(M.set_focus), { desc = "Review agent: set focus" })
  vim.api.nvim_create_user_command("ReviewCancel",
    with_root(simple({ "agent", "cancel" }, "Review agent: cancelled")),
    { desc = "Stop the review agent run" })
  vim.api.nvim_create_user_command("ReviewAgentReset",
    with_root(simple({ "agent", "reset" }, "Review agent: brief and discussion forgotten")),
    { desc = "Forget the review agent's brief and discussion record" })
end

return M
