-- lua/user/revai/core.lua
--
-- The data side of the revai client: functions over the JSON the CLI emits,
-- with no editor state and no CLI calls. Thread summaries come from
-- `revai list --json`, full threads from `revai show --json`.

local M = {}

-- "path:start-end", with " (old)" for threads on the old side of the diff.
function M.where(t)
  local a = t.anchor
  if not a then return "(general)" end
  local lines = a.start == a["end"] and tostring(a.start) or (a.start .. "-" .. a["end"])
  return a.path .. ":" .. lines .. (a.side == "old" and " (old)" or "")
end

-- Formats an ISO 8601 UTC timestamp as "YYYY-MM-DD HH:MM" at `offset`
-- seconds from UTC.
function M.fmt_time(iso, offset)
  local y, mo, d, h, mi, s = (iso or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then return iso or "" end
  -- os.time reads the fields as local time; shift by the local offset to get
  -- the UTC epoch.
  local now = os.time()
  local local_offset = now - os.time(os.date("!*t", now))
  local utc = os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s }) + local_offset
  return os.date("!%Y-%m-%d %H:%M", utc + offset)
end

-- The state that decides a thread's sign, in priority order: a send failed to
-- post, the agent is working on it, it has unread replies, it has queued
-- sends, or it waits on the developer. nil when none apply.
function M.state(t)
  if (t.failed or 0) > 0 then return "failed" end
  if t.pending then return "pending" end
  if t.unread then return "unread" end
  if (t.queued or 0) > 0 then return "queued" end
  if t.waiting_on == "dev" then return "waiting" end
end

-- Threads that get signs in the file `rel`: open, anchored on its new side,
-- and not outdated on Bitbucket.
function M.visible(summaries, rel)
  return vim.tbl_filter(function(t)
    local a = t.anchor
    return a ~= nil and a.path == rel and a.side == "new" and t.status == "open"
      and not (t.remote and t.remote.outdated)
  end, summaries)
end

function M.at_line(summaries, rel, lnum)
  return vim.tbl_filter(function(t)
    return t.anchor.start <= lnum and lnum <= t.anchor["end"]
  end, M.visible(summaries, rel))
end

-- The thread to jump to from `lnum` in `direction` (1 or -1), wrapping.
function M.next_thread(summaries, rel, lnum, direction)
  local list = M.visible(summaries, rel)
  if #list == 0 then return nil end
  table.sort(list, function(a, b) return a.anchor.start < b.anchor.start end)
  if direction > 0 then
    for _, t in ipairs(list) do
      if t.anchor.start > lnum then return t end
    end
    return list[1]
  end
  for i = #list, 1, -1 do
    if list[i].anchor.start < lnum then return list[i] end
  end
  return list[#list]
end

local function status_text(summary, full)
  local parts = { (summary or full).status }
  if summary and summary.waiting_on then
    table.insert(parts, "waiting on " .. summary.waiting_on)
  end
  return table.concat(parts, ", ")
end

-- Lines and line highlights ({ 0-based line, group }) for a full thread.
-- `summary`, when given, supplies the derived state shown in the title.
function M.render(full, summary, offset)
  local lines, marks = {}, {}
  local function add(text, group)
    table.insert(lines, text)
    if group then table.insert(marks, { #lines - 1, group }) end
  end
  add(string.format("%s · %s · %s", M.where(full), full.origin, status_text(summary, full)), "RevaiTitle")
  for _, m in ipairs(full.messages) do
    local public = vim.startswith(m.author, "remote:")
    local group = public and "RevaiPublicHeader" or "RevaiPrivateHeader"
    local kind = public and "public" or "private"
    if m.kind == "send" then
      group = "RevaiSendHeader"
      kind = "send · " .. m.send.state
      if m.send.remote_id then kind = kind .. " #" .. m.send.remote_id end
      if m.send.error then kind = kind .. " · " .. m.send.error end
    end
    add("")
    add(string.format("── %s · %s · %s ──", m.author, M.fmt_time(m.created_at, offset), kind), group)
    for _, l in ipairs(vim.split(m.body, "\n", { plain = true })) do add(l) end
  end
  return lines, marks
end

local STATE_MARK = { failed = "\u{f071} ", pending = "\u{f252} ", unread = "\u{f444} ", queued = "\u{f1d8} ", waiting = "\u{f059} " }

-- Quickfix items for the unresolved summaries matching `filter`, sorted by
-- location.
function M.qf_items(root, summaries, filter)
  local list = vim.tbl_filter(function(t) return t.status ~= "resolved" and filter(t) end, summaries)
  table.sort(list, function(a, b)
    local pa, pb = a.anchor and a.anchor.path or "", b.anchor and b.anchor.path or ""
    if pa ~= pb then return pa < pb end
    return (a.anchor and a.anchor.start or 0) < (b.anchor and b.anchor.start or 0)
  end)
  local items = {}
  for _, t in ipairs(list) do
    local state = M.state(t)
    local tag = t.origin
    if t.status == "orphaned" then tag = tag .. " orphaned" end
    if t.anchor and t.anchor.side == "old" then tag = tag .. " old" end
    if t.remote and t.remote.outdated then tag = tag .. " outdated" end
    table.insert(items, {
      filename = t.anchor and (root .. "/" .. t.anchor.path) or nil,
      lnum = t.anchor and t.anchor.start or 0,
      end_lnum = t.anchor and t.anchor["end"] or 0,
      text = string.format("%s[%s] %s", state and STATE_MARK[state] or "  ", tag, t.first_line),
      user_data = { revai_root = root, revai_id = t.id },
    })
  end
  return items
end

M.FILTERS = {
  all = { title = "Review: open threads", fn = function() return true end },
  agent = { title = "Review: agent threads", fn = function(t) return t.origin == "agent" end },
  remote = { title = "Review: remote threads", fn = function(t) return t.origin == "remote" end },
  waiting = { title = "Review: waiting on you", fn = function(t) return t.waiting_on == "dev" end },
  unposted = { title = "Review: sends not posted", fn = function(t) return (t.failed or 0) + (t.queued or 0) > 0 end },
}

return M
