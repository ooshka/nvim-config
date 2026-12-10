-- Drives the client against the real `revai` binary in a temporary git
-- repository. Skipped when `revai` is not on PATH.

local revai = require("user.revai")

local have_revai = vim.fn.executable("revai") == 1
local it_cli = have_revai and it or pending

local tmp, repo, notes, file_win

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

-- { [line] = sign highlight } for the current buffer's head signs.
local function signs()
  local out = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, sign_ns, 0, -1, { details = true })) do
    if m[4].sign_hl_group ~= "RevaiRange" then out[m[2] + 1] = m[4].sign_hl_group end
  end
  return out
end

-- Opens the thread window on `line` and types `text` into the compose buffer.
local function compose(line, text)
  vim.api.nvim_set_current_win(file_win)
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  if not revai.open_thread() then revai.new_thread() end
  vim.cmd("stopinsert")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
end

local function timeline()
  local v = revai.current_view()
  return table.concat(vim.api.nvim_buf_get_lines(v.tl_buf, 0, -1, false), "\n")
end

describe("revai client", function()
  before_each(function()
    revai.reset()
    revai.setup()
    tmp = vim.fn.tempname()
    repo = tmp .. "/repo"
    vim.fn.mkdir(repo, "p")
    vim.env.XDG_DATA_HOME = tmp .. "/data"
    revai.drafts_file = tmp .. "/drafts.json"
    sh({ "git", "init", "-q", "-b", "feat" })
    sh({ "git", "remote", "add", "origin", "ssh://git@bb.example.com:7999/p/r.git" })
    local lines = {}
    for i = 1, 20 do lines[i] = "line " .. i end
    vim.fn.writefile(lines, repo .. "/a.txt")
    sh({ "git", "add", "." })
    sh({ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init" })
    vim.cmd("cd " .. vim.fn.fnameescape(repo))
    vim.cmd("silent! %bwipeout!")
    vim.cmd("edit a.txt")
    file_win = vim.api.nvim_get_current_win()

    notes = {}
    vim.notify = function(msg, level) table.insert(notes, { msg = msg, level = level }) end
    -- The first choice: the existing thread when one is offered.
    vim.ui.select = function(items, _, cb) cb(items[1]) end
  end)

  after_each(function()
    revai.reset()
    vim.cmd("silent! only")
    vim.fn.delete(tmp, "rf")
  end)

  describe("thread window", function()
    it_cli("creates an anchored thread on :w and shows it in the timeline", function()
      compose(3, "Why line 3?")
      vim.cmd("write")
      local list = cli({ "list" })
      assert.equals(1, #list)
      assert.same({ "a.txt", "new", 3, 3 }, { list[1].anchor.path, list[1].anchor.side, list[1].anchor.start, list[1].anchor["end"] })
      assert.equals("Why line 3?", list[1].first_line)
      assert.matches("a.txt:3 · dev · open, waiting on agent", timeline(), 1, true)
      assert.matches("Why line 3?", timeline(), 1, true)
      assert.same({ "" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it_cli("closes both windows on q, sending nothing", function()
      compose(3, "first")
      vim.cmd("normal q")
      assert.is_nil(revai.current_view())
      assert.equals(1, #vim.api.nvim_list_wins())
      assert.same({}, cli({ "list" }))
    end)

    it_cli("restores the draft of a new thread when it is started again", function()
      compose(3, "half\nwritten")
      vim.cmd("normal q")
      vim.api.nvim_win_set_cursor(0, { 3, 0 })
      revai.new_thread()
      vim.cmd("stopinsert")
      assert.same({ "half", "written" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it_cli("keeps the draft of a reply closed with :q, across a restart", function()
      local id = cli({ "new", "--path", "a.txt", "--lines", "5" }, "q").id
      compose(5, "via quit")
      vim.cmd("quit")
      vim.wait(100)
      assert.is_nil(revai.current_view())
      assert.equals(1, #cli({ "show", id }).messages)
      revai.reset()
      vim.api.nvim_set_current_win(file_win)
      vim.api.nvim_win_set_cursor(0, { 5, 0 })
      revai.open_thread()
      vim.cmd("stopinsert")
      assert.same({ "via quit" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it_cli("forgets the draft once it is sent", function()
      compose(3, "sent")
      vim.cmd("write")
      vim.cmd("normal q")
      vim.api.nvim_win_set_cursor(0, { 3, 0 })
      revai.open_thread()
      vim.cmd("stopinsert")
      assert.same({ "" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it_cli("adds nothing for empty text", function()
      compose(3, "  ")
      vim.cmd("write")
      assert.same({}, cli({ "list" }))
    end)

    it_cli("keeps refused text and the window open", function()
      compose(3, "!")
      vim.cmd("write")
      assert.is_not_nil(revai.current_view())
      assert.same({ "!" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
      assert.matches("bare !", notes[#notes].msg, 1, true)
      assert.same({}, cli({ "list" }))
    end)

    it_cli("queues a send with ! until it is posted", function()
      local id = cli({ "new", "--path", "a.txt", "--lines", "5" }, "q").id
      cli({ "reply", id, "--as", "agent" }, "Polished.")
      compose(5, "!")
      vim.cmd("write")
      vim.cmd("normal q")
      local full = cli({ "show", id })
      assert.equals(3, #full.messages)
      assert.same({ "send", "Polished." }, { full.messages[3].kind, full.messages[3].body })
      assert.equals("queued", full.messages[3].send.state)
      assert.is_nil(revai.current_view())
      assert.same({ [5] = "RevaiQueuedSign" }, signs())
    end)
  end)

  describe("live updates", function()
    it_cli("marks a thread unread when the agent replies, and read once opened", function()
      local id = cli({ "new", "--path", "a.txt", "--lines", "4" }, "q").id
      vim.cmd("edit")
      assert.same({ [4] = "RevaiDevSign" }, signs())
      cli({ "reply", id, "--as", "agent" }, "answer")
      assert.is_true(vim.wait(3000, function() return signs()[4] == "RevaiUnreadSign" end, 20))
      vim.api.nvim_win_set_cursor(0, { 4, 0 })
      revai.open_thread()
      vim.cmd("stopinsert")
      revai.reset()
      vim.cmd("silent! only")
      assert.is_false(cli({ "list" })[1].unread)
      revai.refresh()
      assert.same({ [4] = "RevaiWaitingSign" }, signs())
    end)

    it_cli("keeps a thread window opened right after closing another", function()
      local a = cli({ "new", "--path", "a.txt", "--lines", "4" }, "a").id
      local b = cli({ "new", "--path", "a.txt", "--lines", "8" }, "b").id
      compose(4, "")
      assert.equals(a, revai.current_view().id)
      compose(8, "")
      vim.wait(50)
      assert.equals(b, revai.current_view().id)
    end)

    it_cli("re-renders an open timeline when the thread changes", function()
      local id = cli({ "new", "--path", "a.txt", "--lines", "4" }, "q").id
      compose(4, "")
      cli({ "reply", id, "--as", "agent" }, "fresh reply")
      assert.is_true(vim.wait(3000, function() return timeline():find("fresh reply", 1, true) ~= nil end, 20))
    end)
  end)

  describe("navigation and lists", function()
    it_cli("resolves and reopens threads", function()
      cli({ "new", "--path", "a.txt", "--lines", "6" }, "q")
      vim.cmd("edit")
      vim.api.nvim_win_set_cursor(0, { 6, 0 })
      revai.resolve()
      assert.same({}, signs())
      revai.reopen()
      assert.same({ [6] = "RevaiDevSign" }, signs())
    end)

    it_cli("jumps between threads, wrapping", function()
      cli({ "new", "--path", "a.txt", "--lines", "2" }, "a")
      cli({ "new", "--path", "a.txt", "--lines", "9-10" }, "b")
      vim.cmd("edit")
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      revai.jump(1)
      assert.equals(2, vim.fn.line("."))
      revai.jump(1)
      assert.equals(9, vim.fn.line("."))
      revai.jump(1)
      assert.equals(2, vim.fn.line("."))
      revai.jump(-1)
      assert.equals(9, vim.fn.line("."))
    end)

    it_cli("lists open threads in quickfix, waiting ones first", function()
      local a = cli({ "new", "--path", "a.txt", "--lines", "2" }, "mine").id
      local b = cli({ "new", "--as", "agent", "--path", "a.txt", "--lines", "7" }, "agent finding").id
      vim.cmd("edit")
      revai.quickfix()
      local items = vim.fn.getqflist({ items = 0 }).items
      assert.same({ b, a }, vim.tbl_map(function(i) return i.user_data.revai_id end, items))
      assert.equals(7, items[1].lnum)
    end)

    it_cli("previews the thread when entering a quickfix item", function()
      cli({ "new", "--path", "a.txt", "--lines", "7" }, "look here")
      vim.cmd("edit")
      revai.quickfix()
      vim.cmd("copen")
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      revai.qf_enter()
      assert.equals(repo .. "/a.txt", vim.api.nvim_buf_get_name(0))
      assert.equals(7, vim.fn.line("."))
      local floats = vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative ~= "" end,
        vim.api.nvim_list_wins())
      assert.equals(1, #floats)
      local text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(floats[1]), 0, -1, false), "\n")
      assert.matches("look here", text, 1, true)
    end)

    it_cli("syncs threads to where their code moved", function()
      local id = cli({ "new", "--path", "a.txt", "--lines", "5" }, "q").id
      local gone = cli({ "new", "--path", "a.txt", "--lines", "9" }, "r").id
      local lines = vim.fn.readfile(repo .. "/a.txt")
      table.remove(lines, 9)
      table.insert(lines, 1, "new top")
      vim.fn.writefile(lines, repo .. "/a.txt")
      vim.cmd("edit!")
      revai.sync()
      assert.matches("Bitbucket: skipped", notes[#notes].msg, 1, true)
      assert.matches("Local: 1 moved, 0 restored, 1 orphaned", notes[#notes].msg, 1, true)
      assert.matches("orphaned " .. gone, notes[#notes].msg, 1, true)
      assert.same({ [6] = "RevaiDevSign" }, signs())
      assert.equals("orphaned", cli({ "show", gone }).status)
      assert.equals(6, cli({ "show", id }).anchor.start)
    end)

    it_cli("reports CLI errors instead of failing", function()
      vim.g.revai_cmd = { "revai-does-not-exist" }
      revai.reset()
      revai.refresh()
      vim.g.revai_cmd = nil
      assert.matches("could not run revai", notes[1].msg, 1, true)
    end)
  end)
end)
