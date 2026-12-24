-- Drives agent requests against the real `revai` binary, with a fake
-- `claude` (via $REVAI_CLAUDE) whose JSON answer replies to every thread that
-- was waiting when it started. Skipped when `revai` is not on PATH.

local revai = require("user.revai")
local agent = require("user.revai.agent")

local it_cli = vim.fn.executable("revai") == 1 and it or pending

describe("review agent", function()
  local tmp, repo, log, notes, file_win

  local function sh(cmd, opts)
    local out = vim.system(cmd, vim.tbl_extend("force", { cwd = repo, text = true }, opts or {})):wait()
    assert(out.code == 0, table.concat(cmd, " ") .. ": " .. (out.stderr or ""))
    return out.stdout
  end

  local function cli(args, stdin)
    local cmd = vim.list_extend({ "revai" }, args)
    table.insert(cmd, "--json")
    return vim.json.decode(sh(cmd, { stdin = stdin }), { luanil = { object = true, array = true } })
  end

  local sign_ns = vim.api.nvim_create_namespace("revai_signs")
  local function sign(line)
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(file_win and vim.api.nvim_win_get_buf(file_win) or 0,
      sign_ns, { line - 1, 0 }, { line - 1, -1 }, { details = true })) do
      if m[4].sign_hl_group ~= "RevaiRange" then return m[4].sign_hl_group end
    end
  end

  local function runs()
    local ok, lines = pcall(vim.fn.readfile, log)
    return ok and #lines or 0
  end

  -- Writes `text` as a developer comment on `line` through the thread window.
  local function comment(line, text)
    vim.api.nvim_set_current_win(file_win)
    vim.api.nvim_win_set_cursor(0, { line, 0 })
    if not revai.open_thread() then revai.new_thread() end
    vim.cmd("stopinsert")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { text })
    vim.cmd("write")
    vim.cmd("normal q")
  end

  -- Waits for a notification matching `pattern`.
  local function note(pattern)
    local found
    vim.wait(10000, function()
      for _, n in ipairs(notes) do
        if n.msg:find(pattern, 1, true) then found = n.msg return true end
      end
    end, 20)
    return found
  end

  local function idle()
    return vim.wait(10000, function() return agent.running(repo) == nil end, 50)
  end

  before_each(function()
    revai.reset()
    revai.setup()
    tmp = vim.fn.tempname()
    repo = tmp .. "/repo"
    log = tmp .. "/runs.log"
    vim.fn.mkdir(repo, "p")
    vim.env.XDG_DATA_HOME = tmp .. "/data"
    revai.drafts_file = tmp .. "/drafts.json"
    vim.env.FAKE_LOG = log
    vim.env.FAKE_SLEEP = nil
    vim.env.FAKE_SPLIT = nil

    local fake = tmp .. "/claude"
    vim.fn.writefile({
      "#!/bin/sh",
      "ids=$(revai list --waiting-on agent | cut -d' ' -f1)",
      'if [ -n "$FAKE_SLEEP" ]; then sleep "$FAKE_SLEEP"; fi',
      'echo run >> "$FAKE_LOG"',
      'replies=""',
      'splits=""',
      "for id in $ids; do",
      'if [ -n "$FAKE_SPLIT" ]; then',
      [[  splits="$splits${splits:+,}{\"from\":\"$id\",\"path\":\"a.txt\",\"lines\":\"$FAKE_SPLIT\",\"body\":\"piece\"}"]],
      "fi",
      [[  replies="$replies${replies:+,}{\"thread\":\"$id\",\"body\":\"agent answer\"}"]],
      "done",
      [[printf '{"session_id":"s1","total_cost_usd":0.1,"is_error":false,"result":"","structured_output":{"summary":"answered","new_threads":[%s],"replies":[%s],"discussion":null}}' "$splits" "$replies"]],
    }, fake)
    vim.fn.setfperm(fake, "rwxr-xr-x")
    vim.env.REVAI_CLAUDE = fake

    sh({ "git", "init", "-q", "-b", "feat" })
    sh({ "git", "remote", "add", "origin", "ssh://git@bb.example.com:7999/p/r.git" })
    local lines = {}
    for i = 1, 20 do lines[i] = "line " .. i end
    vim.fn.writefile(lines, repo .. "/a.txt")
    sh({ "git", "add", "." })
    sh({ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init" })
    repo = vim.fs.normalize(vim.uv.fs_realpath(repo))
    vim.cmd("cd " .. vim.fn.fnameescape(repo))
    vim.cmd("silent! %bwipeout!")
    vim.cmd("edit a.txt")
    file_win = vim.api.nvim_get_current_win()

    notes = {}
    vim.notify = function(msg, level) table.insert(notes, { msg = msg, level = level }) end
    vim.ui.select = function(items, _, cb) cb(items[1]) end
  end)

  after_each(function()
    revai.reset()
    idle()
    vim.cmd("silent! only")
    vim.env.REVAI_CLAUDE = "false"
    vim.fn.delete(tmp, "rf")
  end)

  it_cli("answers waiting threads as one batch, showing them pending meanwhile", function()
    vim.env.FAKE_SLEEP = "1"
    comment(3, "Why?")
    comment(6, "And this?")
    agent.request(repo, "reply")
    assert.is_true(vim.wait(3000, function() return sign(3) == "RevaiPendingSign" end, 20))
    assert.equals("RevaiPendingSign", sign(6))
    assert.matches("Review agent (reply, $0.10 · review $0.10): answered", note("Review agent (reply"), 1, true)
    assert.equals(1, runs())
    for _, row in ipairs(cli({ "list" })) do
      local full = cli({ "show", row.id })
      assert.same({ "dev", "agent" }, { full.messages[1].author, full.messages[2].author })
    end
    assert.is_true(vim.wait(3000, function() return sign(3) == "RevaiUnreadSign" end, 20))
  end)

  it_cli("shows threads split out of another one", function()
    vim.env.FAKE_SPLIT = "9"
    comment(3, "Split this")
    agent.request(repo, "reply")
    assert.matches("opened 1 thread", note("Review agent (reply"), 1, true)
    assert.is_true(vim.wait(3000, function() return sign(9) == "RevaiUnreadSign" end, 20))
  end)

  it_cli("does not run on its own when the developer comments", function()
    comment(3, "Why?")
    vim.wait(300)
    assert.is_nil(agent.running(repo))
    assert.equals(0, runs())
  end)

  it_cli("refuses a request while a run is active", function()
    vim.env.FAKE_SLEEP = "1"
    comment(3, "first")
    agent.request(repo, "reply")
    assert.is_true(vim.wait(3000, function() return agent.running(repo) ~= nil end, 20))
    comment(6, "second")
    agent.request(repo, "reply")
    assert.is_not_nil(note("already running"))
    assert.is_true(idle())
    assert.equals(1, runs())
    assert.equals(1, #cli({ "list", "--waiting-on", "agent" }))
  end)

  it_cli("cancels a run", function()
    vim.env.FAKE_SLEEP = "5"
    comment(3, "first")
    agent.request(repo, "reply")
    assert.is_true(vim.wait(3000, function() return agent.running(repo) ~= nil end, 20))
    vim.cmd("ReviewCancel")
    assert.is_not_nil(note("Review agent: cancelled"))
    assert.is_true(idle())
    assert.equals(0, runs())
    assert.is_true(vim.wait(3000, function() return sign(3) ~= "RevaiPendingSign" end, 20))
  end)

  it_cli("reports when no thread is waiting", function()
    agent.request(repo, "reply")
    assert.is_not_nil(note("no threads are waiting"))
  end)

  it_cli("reports an audit without a synced pull request", function()
    agent.request(repo, "audit")
    assert.is_not_nil(note("run `revai sync` first"))
  end)

  it_cli("reports a review request with nothing to review", function()
    agent.request(repo, "review")
    assert.is_not_nil(note("nothing to review"))
  end)
  describe("clearing the review", function()
    local confirm, prompt

    before_each(function()
      confirm = vim.fn.confirm
      vim.fn.confirm = function(msg) prompt = msg return 1 end
    end)

    after_each(function()
      vim.fn.confirm = confirm
      prompt = nil
    end)

    it_cli("deletes the threads and their signs", function()
      comment(3, "Why?")
      assert.is_true(vim.wait(3000, function() return sign(3) ~= nil end, 20))
      vim.cmd("ReviewClear")
      assert.matches("1 threads", prompt, 1, true)
      assert.is_not_nil(note("cleared"))
      assert.same({}, cli({ "list", "--all" }))
      assert.is_false(cli({ "status" }).exists)
      assert.is_nil(sign(3))
    end)

    it_cli("keeps the review when not confirmed", function()
      vim.fn.confirm = function() return 2 end
      comment(3, "Why?")
      vim.cmd("ReviewClear")
      assert.equals(1, #cli({ "list", "--all" }))
    end)

    it_cli("cancels a running agent before clearing", function()
      vim.env.FAKE_SLEEP = "5"
      comment(3, "Why?")
      agent.request(repo, "reply")
      assert.is_true(vim.wait(3000, function() return agent.running(repo) ~= nil end, 20))
      vim.cmd("ReviewClear")
      assert.matches("agent will be cancelled", prompt, 1, true)
      assert.is_not_nil(note("cleared"))
      assert.is_nil(agent.running(repo))
      assert.same({}, cli({ "list", "--all" }))
      assert.equals(0, runs())
    end)
  end)
end)
