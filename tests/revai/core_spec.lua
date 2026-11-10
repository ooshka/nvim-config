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
  it("ranks failed, pending, unread, queued, then waiting", function()
    local t = summary({ queued = 1, waiting_on = "dev" })
    assert.equals("failed", core.state(summary({ failed = 1, pending = true, unread = true })))
    assert.equals("pending", core.state(summary({ pending = true, unread = true, queued = 1 })))
    assert.equals("unread", core.state(summary({ unread = true, queued = 1 })))
    assert.equals("queued", core.state(t))
    assert.equals("waiting", core.state(summary({ waiting_on = "dev" })))
    assert.is_nil(core.state(summary({ waiting_on = "agent" })))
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
  }
  local ids = function(l) return vim.tbl_map(function(t) return t.id end, l) end

  it("keeps open new-side threads in the file", function()
    assert.same({ "a", "g" }, ids(core.visible(list, "a.lua")))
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
end)

describe("qf_items", function()
  local list = {
    summary({ id = "z", anchor = { path = "z.lua", side = "new", start = 1, ["end"] = 1 }, first_line = "zed" }),
    summary({ id = "b", anchor = { path = "a.lua", side = "new", start = 9, ["end"] = 9 }, origin = "agent", unread = true }),
    summary({ id = "a", status = "orphaned", first_line = "lost" }),
    summary({ id = "o", origin = "remote", remote = { outdated = true }, first_line = "stale",
      anchor = { path = "y.lua", side = "new", start = 1, ["end"] = 1 } }),
    summary({ id = "r", status = "resolved" }),
    summary({ id = "g", anchor = false, first_line = "general" }),
  }

  it("sorts unresolved threads by location and tags them", function()
    local items = core.qf_items("/repo", list, core.FILTERS.all.fn)
    assert.same({ "g", "a", "b", "o", "z" }, vim.tbl_map(function(i) return i.user_data.revai_id end, items))
    assert.equals("  [remote outdated] stale", items[4].text)
    assert.equals("  [dev] general", items[1].text)
    assert.is_nil(items[1].filename)
    assert.equals("  [dev orphaned] lost", items[2].text)
    assert.equals("/repo/a.lua", items[3].filename)
    assert.equals(9, items[3].lnum)
    assert.equals("\u{f444} [agent] hello", items[3].text)
  end)

  it("applies the named filters", function()
    local items = core.qf_items("/repo", list, core.FILTERS.agent.fn)
    assert.same({ "b" }, vim.tbl_map(function(i) return i.user_data.revai_id end, items))
    local unposted = core.qf_items("/repo",
      { summary({ queued = 2 }), summary({ id = "f", failed = 1 }), summary({ id = "x" }) },
      core.FILTERS.unposted.fn)
    assert.equals(2, #unposted)
  end)
end)
