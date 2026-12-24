local core = require("user.revai.core")

-- `anchor = false` in `over` gives a thread without an anchor.
local function summary(over)
  local t = vim.tbl_extend("force", {
    id = "t1", origin = "dev", status = "open", messages = 1, queued = 0,
    first_line = "hello", last_author = "dev",
    anchor = { path = "a.lua", side = "new", start = 3, ["end"] = 4 },
  }, over or {})
  if t.anchor == false then t.anchor = nil end
  return t
end

describe("where", function()
  it("formats ranges, single lines, old side and general threads", function()
    assert.equals("a.lua:3-4", core.where(summary()))
    assert.equals("a.lua:7", core.where(summary({ anchor = { path = "a.lua", side = "new", start = 7, ["end"] = 7 } })))
    assert.equals("a.lua:1 (old)", core.where(summary({ anchor = { path = "a.lua", side = "old", start = 1, ["end"] = 1 } })))
    assert.equals("(general)", core.where({ anchor = nil }))
  end)
end)

describe("fmt_time", function()
  it("shifts UTC timestamps by the offset", function()
    assert.equals("2026-11-09 10:12", core.fmt_time("2026-11-09T10:12:30Z", 0))
    assert.equals("2026-11-09 02:12", core.fmt_time("2026-11-09T10:12:30Z", -8 * 3600))
    assert.equals("2026-11-10 00:30", core.fmt_time("2026-11-09T23:30:00+00:00", 3600))
  end)

  it("passes through what it cannot parse", function()
    assert.equals("soon", core.fmt_time("soon", 0))
    assert.equals("", core.fmt_time(nil, 0))
  end)
end)

describe("state", function()
  it("tells stages apart by what there is to do", function()
    local state = function(over) return core.state(summary(over)) end
    assert.equals("failed", state({ stage = "dev", failed = 1, unread = true }))
    assert.equals("unread", state({ stage = "dev", unread = true, queued = 1 }))
    assert.equals("waiting", state({ stage = "dev" }))
    assert.equals("pending", state({ stage = "agent", pending = true }))
    assert.equals("agent", state({ stage = "agent" }))
    assert.equals("queued", state({ stage = "ready", queued = 1 }))
    assert.equals("done", state({ stage = "done" }))
  end)
end)

describe("progress", function()
  local text = function(list) return vim.tbl_map(function(s) return s[1] .. ":" .. s[2]:gsub("^%S+ ", "") end, core.progress(list)) end

  it("counts stages, leaving out empty ones but the developer's", function()
    assert.same({}, core.progress({}))
    assert.same({ "waiting:1 you", "agent:2 agent", "done:1/4" }, text({
      summary({ stage = "dev" }), summary({ stage = "agent" }), summary({ stage = "agent" }), summary({ stage = "done" }) }))
    assert.same({ "done:0 you", "queued:1 ready", "done:1/1" }, text({ summary({ stage = "ready" }) }))
  end)
end)

describe("title", function()
  it("names the most urgent state", function()
    local title, state = core.title({ summary({ stage = "agent" }) })
    assert.same({ " \u{f06a9} with agent · a.lua:3-4 ", "agent" }, { title, state })
    title, state = core.title({ summary({ stage = "done" }), summary({ stage = "dev" }) })
    assert.same({ " \u{f059} your turn · 2 threads ", "waiting" }, { title, state })
  end)

  it("adds an audit's verdict", function()
    assert.equals(" \u{f444} your turn, new, \u{f058} addressed · a.lua:3-4 ",
      (core.title({ summary({ stage = "dev", unread = true, verdict = "addressed" }) })))
  end)
end)

describe("follow", function()
  it("stays on the thread, or moves to the next one left", function()
    assert.same({ 2, false }, { core.follow({ "a", "b" }, 2, { "a", "b", "c" }) })
    assert.same({ 2, true }, { core.follow({ "a", "b", "c", "d" }, 2, { "a", "d" }) })
    assert.same({ 1, false }, { core.follow({ "a", "b" }, 2, { "a" }) })
    assert.same({ 1, false }, { core.follow({ "a" }, 1, {}) })
  end)
end)

describe("visible and at_line", function()
  local list = {
    summary({ id = "a" }),
    summary({ id = "b", status = "resolved" }),
    summary({ id = "c", status = "orphaned" }),
    summary({ id = "d", anchor = { path = "a.lua", side = "old", start = 3, ["end"] = 3 } }),
    summary({ id = "e", anchor = { path = "b.lua", side = "new", start = 3, ["end"] = 3 } }),
    summary({ id = "f", anchor = false }),
    summary({ id = "g", anchor = { path = "a.lua", side = "new", start = 10, ["end"] = 12 } }),
    summary({ id = "h", origin = "remote", remote = { outdated = true } }),
    summary({ id = "i", origin = "agent", remote = { outdated = true },
      anchor = { path = "a.lua", side = "new", start = 20, ["end"] = 20 } }),
  }
  local ids = function(l) return vim.tbl_map(function(t) return t.id end, l) end

  it("keeps open new-side threads in the file, and outdated ones only if local", function()
    assert.same({ "a", "g", "i" }, ids(core.visible(list, "a.lua")))
  end)

  it("matches lines within the range", function()
    assert.same({ "a" }, ids(core.at_line(list, "a.lua", 4)))
    assert.same({ "g" }, ids(core.at_line(list, "a.lua", 12)))
    assert.same({}, ids(core.at_line(list, "a.lua", 5)))
  end)
end)

describe("next_thread", function()
  local list = {
    summary({ id = "late", anchor = { path = "a.lua", side = "new", start = 20, ["end"] = 20 } }),
    summary({ id = "early", anchor = { path = "a.lua", side = "new", start = 5, ["end"] = 5 } }),
  }

  it("moves forward and back, wrapping", function()
    assert.equals("late", core.next_thread(list, "a.lua", 5, 1).id)
    assert.equals("early", core.next_thread(list, "a.lua", 20, 1).id)
    assert.equals("early", core.next_thread(list, "a.lua", 20, -1).id)
    assert.equals("late", core.next_thread(list, "a.lua", 5, -1).id)
  end)

  it("returns nil without threads", function()
    assert.is_nil(core.next_thread(list, "b.lua", 1, 1))
  end)
end)

describe("render", function()
  local full = {
    id = "t1", origin = "dev", status = "open",
    anchor = { path = "a.lua", side = "new", start = 3, ["end"] = 3 },
    messages = {
      { author = "dev", kind = "comment", body = "Why?\nReally?", created_at = "2026-11-09T10:00:00Z" },
      { author = "remote:sam", kind = "comment", body = "Because", created_at = "2026-11-09T10:05:00Z" },
      { author = "dev", kind = "send", body = "Thanks", created_at = "2026-11-09T10:06:00Z",
        send = { state = "failed", remote_id = nil, error = "403" } },
      { author = "dev", kind = "send", body = "Done", created_at = "2026-11-09T10:07:00Z",
        send = { state = "posted", remote_id = 42 } },
    },
  }

  it("renders a title, message headers and bodies", function()
    local lines, marks = core.render(full, summary({ waiting_on = "dev" }), 0)
    assert.same({
      "a.lua:3 · dev · open, waiting on dev",
      "",
      "── dev · 2026-11-09 10:00 · private ──",
      "Why?",
      "Really?",
      "",
      "── remote:sam · 2026-11-09 10:05 · public ──",
      "Because",
      "",
      "── dev · 2026-11-09 10:06 · send · failed · 403 ──",
      "Thanks",
      "",
      "── dev · 2026-11-09 10:07 · send · posted #42 ──",
      "Done",
    }, lines)
    assert.same({
      { 0, "RevaiTitle" },
      { 2, "RevaiPrivateHeader" },
      { 6, "RevaiPublicHeader" },
      { 9, "RevaiSendHeader" },
      { 12, "RevaiSendHeader" },
    }, marks)
  end)

  it("omits waiting state without a summary", function()
    local lines = core.render(full, nil, 0)
    assert.equals("a.lua:3 · dev · open", lines[1])
  end)

  it("names the thread it was split from", function()
    local lines = core.render(vim.tbl_extend("force", full, { from = "t0" }), nil, 0)
    assert.equals("split from t0", lines[2])
  end)
end)

describe("qf_items", function()
  local list = {
    summary({ id = "z", stage = "agent", anchor = { path = "z.lua", side = "new", start = 1, ["end"] = 1 }, first_line = "zed" }),
    summary({ id = "b", stage = "dev", anchor = { path = "a.lua", side = "new", start = 9, ["end"] = 9 }, origin = "agent", unread = true }),
    summary({ id = "a", stage = "agent", status = "orphaned", first_line = "lost" }),
    summary({ id = "o", stage = "agent", origin = "remote", remote = { outdated = true }, first_line = "stale",
      anchor = { path = "y.lua", side = "new", start = 1, ["end"] = 1 } }),
    summary({ id = "r", stage = "done", status = "resolved" }),
    summary({ id = "q", stage = "ready", status = "resolved", queued = 1 }),
    summary({ id = "g", stage = "agent", anchor = false, first_line = "general" }),
  }
  local ids = function(items) return vim.tbl_map(function(i) return i.user_data.revai_id end, items) end

  it("sorts open threads by state, then location, and tags them", function()
    local items = core.qf_items("/repo", list)
    assert.same({ "b", "g", "a", "o", "z", "q" }, ids(items))
    assert.equals("/repo/a.lua", items[1].filename)
    assert.equals(9, items[1].lnum)
    assert.equals("\u{f444} [agent] hello", items[1].text)
    assert.equals("\u{f06a9} [dev] general", items[2].text)
    assert.is_nil(items[2].filename)
    assert.equals("\u{f06a9} [dev orphaned] lost", items[3].text)
    assert.equals("\u{f06a9} [remote outdated] stale", items[4].text)
  end)

  it("marks and lists an audit's verdicts", function()
    local audited = {
      summary({ id = "f", stage = "dev", verdict = "addressed" }),
      summary({ id = "w", stage = "dev", verdict = "needs_work" }),
      summary({ id = "n", stage = "dev" }),
    }
    local items = core.qf_items("/repo", audited, core.LISTS.addressed.filter)
    assert.same({ "f" }, ids(items))
    assert.equals("\u{f059} [dev \u{f058} addressed] hello", items[1].text)
  end)

  it("filters by list and keeps a given order", function()
    assert.same({ "b" }, ids(core.qf_items("/repo", list, core.LISTS.dev.filter)))
    assert.same({ "q" }, ids(core.qf_items("/repo", list, core.LISTS.unposted.filter)))
    assert.same({ "z", "a", "b", "g", "o", "q" }, ids(core.qf_items("/repo", list, nil, { "z", "a" })))
  end)
end)
