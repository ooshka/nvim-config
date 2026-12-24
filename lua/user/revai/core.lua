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

-- How a thread is shown everywhere: its stage (`stage` in the summary), told
-- apart further where that says what to do. Either a send failed to post, the
-- agent is working on it, the developer has something new to read, or it is
-- simply waiting on the developer, on the agent, for posting, or done.
function M.state(t)
  if t.pending then return "pending" end
  if t.stage == "dev" then
    if (t.failed or 0) > 0 then return "failed" end
    return t.unread and "unread" or "waiting"
  end
  return ({ agent = "agent", ready = "queued" })[t.stage] or "done"
end

M.ICON = {
  failed = "\u{f071}", unread = "\u{f444}", waiting = "\u{f059}", pending = "\u{f252}",
  agent = "\u{f06a9}", queued = "\u{f1d8}", done = "\u{f00c}",
}

local LABEL = {
  failed = "failed to post", unread = "your turn, new", waiting = "your turn", pending = "agent working",
  agent = "with agent", queued = "ready to post", done = "done",
}

-- Most urgent first.
local RANK = { failed = 1, unread = 2, waiting = 3, pending = 4, agent = 5, queued = 6, done = 7 }

-- The most urgent state among `summaries`, which must not be empty.
function M.top_state(summaries)
  local top
  for _, t in ipairs(summaries) do
    local s = M.state(t)
    if not top or RANK[s] < RANK[top] then top = s end
  end
  return top
end

-- Window title for `summaries` shown together, and the state it names.
function M.title(summaries)
  local state = M.top_state(summaries)
  local t = summaries[1]
  local where = #summaries > 1 and (#summaries .. " threads") or vim.fs.basename(M.where(t))
  local label = LABEL[state]
  if #summaries == 1 and t.verdict and t.stage == "dev" then label = label .. ", " .. M.VERDICT[t.verdict] end
  return string.format(" %s %s · %s ", M.ICON[state], label, where), state
end

-- Number of threads at each stage, and in all.
function M.counts(summaries)
  local c = { dev = 0, agent = 0, ready = 0, done = 0, total = #summaries }
  for _, t in ipairs(summaries) do c[t.stage] = c[t.stage] + 1 end
  return c
end

-- Statusline segments ({ state, text }): threads per stage, then progress.
-- The developer's count shows even at zero, which is when to run the agent or
-- post.
function M.progress(summaries)
  if #summaries == 0 then return {} end
  local c = M.counts(summaries)
  local out = { { c.dev > 0 and "waiting" or "done", string.format("%s %d you", M.ICON.waiting, c.dev) } }
  if c.agent > 0 then table.insert(out, { "agent", string.format("%s %d agent", M.ICON.agent, c.agent) }) end
  if c.ready > 0 then table.insert(out, { "queued", string.format("%s %d ready", M.ICON.queued, c.ready) }) end
  table.insert(out, { "done", string.format("%s %d/%d", M.ICON.done, c.ready + c.done, c.total) })
  return out
end

-- Threads that get signs in the file `rel`: open and anchored on its new
-- side. A remote thread's anchor is Bitbucket's, so it is stale once outdated;
-- revai keeps a local thread's anchor current, whatever Bitbucket says.
function M.visible(summaries, rel)
  return vim.tbl_filter(function(t)
    local a = t.anchor
    return a ~= nil and a.path == rel and a.side == "new" and t.status == "open"
      and not (t.origin == "remote" and t.remote and t.remote.outdated)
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

-- What an audit concluded about a thread that is the developer's turn.
M.VERDICT = { addressed = "\u{f058} addressed", needs_work = "\u{f0ad} needs work" }

local function status_text(summary, full)
  local parts = { (summary or full).status }
  if summary and summary.waiting_on then
    table.insert(parts, "waiting on " .. summary.waiting_on)
  end
  if summary and summary.verdict then table.insert(parts, M.VERDICT[summary.verdict]) end
  return table.concat(parts, ", ")
end

-- Lines and line highlights ({ 0-based line, group }) for a full thread, and
-- the line of its first unread message, if any. `summary`, when given,
-- supplies the derived state shown in the title.
function M.render(full, summary, offset)
  local lines, marks = {}, {}
  local function add(text, group)
    table.insert(lines, text)
    if group then table.insert(marks, { #lines - 1, group }) end
  end
  add(string.format("%s · %s · %s", M.where(full), full.origin, status_text(summary, full)), "RevaiTitle")
  if full.from then add("split from " .. full.from) end
  local first = 1
  for i, m in ipairs(full.messages) do
    if m.id and m.id == full.read_through then first = i + 1 end
  end
  local unread
  for i, m in ipairs(full.messages) do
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
    if not unread and i >= first and m.author ~= "dev" and not m.mine then unread = #lines + 1 end
    add(string.format("── %s · %s · %s ──", m.author, M.fmt_time(m.created_at, offset), kind), group)
    for _, l in ipairs(vim.split(m.body, "\n", { plain = true })) do add(l) end
  end
  return lines, marks, unread
end

-- The review lists for quickfix.
M.LISTS = {
  all = {
    title = "Review: open threads",
    filter = function(t) return t.status ~= "resolved" or t.stage ~= "done" end,
  },
  dev = { title = "Review: waiting on you", filter = function(t) return t.stage == "dev" end },
  addressed = {
    title = "Review: addressed, to resolve",
    filter = function(t) return t.verdict == "addressed" end,
  },
  unposted = {
    title = "Review: to post",
    filter = function(t) return (t.queued or 0) + (t.failed or 0) > 0 end,
  },
}

-- Quickfix items for the summaries passing `filter`, most urgent first, then
-- by location. Threads in `order`, a list of ids, come first and in that
-- order, so a list on screen keeps its place as threads change.
function M.qf_items(root, summaries, filter, order)
  local list = vim.tbl_filter(filter or M.LISTS.all.filter, summaries)
  local place = {}
  for i, id in ipairs(order or {}) do place[id] = i end
  table.sort(list, function(a, b)
    local oa, ob = place[a.id] or math.huge, place[b.id] or math.huge
    if oa ~= ob then return oa < ob end
    local ra, rb = RANK[M.state(a)], RANK[M.state(b)]
    if ra ~= rb then return ra < rb end
    local pa, pb = a.anchor and a.anchor.path or "", b.anchor and b.anchor.path or ""
    if pa ~= pb then return pa < pb end
    return (a.anchor and a.anchor.start or 0) < (b.anchor and b.anchor.start or 0)
  end)
  local items = {}
  for _, t in ipairs(list) do
    local tag = t.origin
    if t.status == "orphaned" then tag = tag .. " orphaned" end
    if t.anchor and t.anchor.side == "old" then tag = tag .. " old" end
    if t.remote and t.remote.outdated then tag = tag .. " outdated" end
    if t.verdict then tag = tag .. " " .. M.VERDICT[t.verdict] end
    table.insert(items, {
      filename = t.anchor and (root .. "/" .. t.anchor.path) or nil,
      lnum = t.anchor and t.anchor.start or 0,
      end_lnum = t.anchor and t.anchor["end"] or 0,
      text = string.format("%s [%s] %s", M.ICON[M.state(t)], tag, t.first_line),
      -- Keeps :cnext from skipping threads that have no file.
      valid = 1,
      user_data = { revai_root = root, revai_id = t.id },
    })
  end
  return items
end

-- Where a list is once the ids `old` became `new`, having been at index `idx`:
-- the new index, and whether the thread there is the one after a thread that
-- left the list.
function M.follow(old, idx, new)
  local at = {}
  for i, id in ipairs(new) do at[id] = i end
  if at[old[idx]] then return at[old[idx]], false end
  for i = idx + 1, #old do
    if at[old[i]] then return at[old[i]], true end
  end
  return math.max(#new, 1), false
end

return M
