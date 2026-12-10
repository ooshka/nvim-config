-- lua/user/revai/init.lua
--
-- Neovim client for revai, the local PR review store. Every read and write
-- goes through the `revai` CLI and its `--json` output; this module never
-- touches review data directly. Data shaping lives in `user.revai.core`.
--
-- A thread opens as a read-only timeline with a compose buffer below it.
-- Writing the compose buffer (`:w`) adds its text as a developer message;
-- empty text adds nothing. Closing the window sends nothing: unsent text is
-- kept as a draft, restored when the thread reopens, and stored on disk so it
-- survives a restart. A message of `!` or `! <text>`
-- is a send, queued until `revai post` publishes the review's sends together
-- (`M.post`).
--
-- The thread list is cached per repository and reloaded when the review's
-- threads directory changes, so replies written by the agent appear without
-- any action here. The review agent (`user.revai.agent`) runs only when
-- asked.

local core = require("user.revai.core")
local agent = require("user.revai.agent")

local M = {}

local ns = vim.api.nvim_create_namespace("revai_signs")
local tl_ns = vim.api.nvim_create_namespace("revai_timeline")

local function hl(name, link)
  vim.api.nvim_set_hl(0, name, { link = link, default = true })
end
hl("RevaiDevSign", "DiagnosticInfo")
hl("RevaiAgentSign", "DiagnosticHint")
hl("RevaiRemoteSign", "DiagnosticOk")
hl("RevaiRange", "NonText")
hl("RevaiPendingSign", "DiagnosticWarn")
hl("RevaiUnreadSign", "DiagnosticWarn")
hl("RevaiWaitingSign", "DiagnosticError")
hl("RevaiQueuedSign", "DiagnosticWarn")
hl("RevaiFailedSign", "DiagnosticError")
hl("RevaiPrivateHeader", "Comment")
hl("RevaiPublicHeader", "DiagnosticOk")
hl("RevaiSendHeader", "DiagnosticWarn")
hl("RevaiTitle", "Title")

local ORIGIN = {
  dev = { icon = "\u{f075}", hl = "RevaiDevSign", priority = 20 },
  agent = { icon = "\u{f06a9}", hl = "RevaiAgentSign", priority = 19 },
  remote = { icon = "\u{f0c0}", hl = "RevaiRemoteSign", priority = 18 },
}
local STATE = {
  pending = { icon = "\u{f252}", hl = "RevaiPendingSign" },
  failed = { icon = "\u{f071}", hl = "RevaiFailedSign" },
  unread = { icon = "\u{f444}", hl = "RevaiUnreadSign" },
  queued = { icon = "\u{f1d8}", hl = "RevaiQueuedSign" },
  waiting = { icon = "\u{f059}", hl = "RevaiWaitingSign" },
}

local utc_offset = os.time() - os.time(os.date("!*t"))

local cli = require("user.revai.cli").run
local report = require("user.revai.cli").report

-- Locations ------------------------------------------------------------------

local function git_root(path)
  local root = vim.fs.root(path ~= "" and path or vim.fn.getcwd(), ".git")
  return root and vim.fs.normalize(root)
end

-- Root and repo-relative path of a file buffer, or nil.
local function buf_location(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or vim.bo[buf].buftype ~= "" then return nil end
  name = vim.fs.normalize(vim.fn.fnamemodify(name, ":p"))
  local root = git_root(name)
  if not root or not vim.startswith(name, root .. "/") then return nil end
  return root, name:sub(#root + 2)
end

local function current_location()
  local root, rel = buf_location(0)
  if not root then
    vim.notify("Review threads need a file inside a git repository", vim.log.levels.WARN)
  end
  return root, rel
end

-- Thread cache ---------------------------------------------------------------

-- root -> { threads, by_id, review_path, watchers, loaded }
local repos = {}
local refresh_views

local function repo(root)
  repos[root] = repos[root] or { threads = {}, by_id = {} }
  return repos[root]
end

local function apply(root, summaries)
  local r = repo(root)
  r.threads, r.by_id, r.loaded = summaries, {}, true
  for _, t in ipairs(summaries) do r.by_id[t.id] = t end
end

local watch

-- Reloads the thread list. Synchronous without `cb`. A failed first load is
-- reported once and leaves the list empty.
local function reload(root, cb)
  local function done(data, err)
    local r = repo(root)
    if not data then
      if cb or not r.loaded then report(err) end
      r.loaded = true
      return false
    end
    apply(root, data)
    watch(root)
    return true
  end
  if not cb then return done(cli(root, { "list", "--all" })) end
  cli(root, { "list", "--all" }, nil, function(data, err)
    if done(data, err) then cb() end
  end)
end

-- Watches the review: its directory (agent runs) and its threads directory,
-- once that exists, reloading on any change with a short debounce. Returns
-- true when the watch has just started, since the cached list may predate it.
watch = function(root)
  local r = repo(root)
  if r.watchers then return false end
  if not r.review_path then
    local status = cli(root, { "status" })
    if not status then return false end
    r.review_path = status.path
  end
  local dirs = { r.review_path, r.review_path .. "/threads" }
  if not vim.uv.fs_stat(dirs[2]) then return false end
  local timer = vim.uv.new_timer()
  local function changed()
    timer:stop()
    timer:start(150, 0, vim.schedule_wrap(function()
      reload(root, function() refresh_views(root) end)
    end))
  end
  r.watchers = {}
  for _, dir in ipairs(dirs) do
    local handle = vim.uv.new_fs_event()
    handle:start(dir, {}, changed)
    table.insert(r.watchers, handle)
  end
  return true
end

local function threads(root)
  local r = repo(root)
  if not r.loaded then reload(root) end
  return r.threads
end

local function mark_read(root, id)
  local t = repo(root).by_id[id]
  if not (t and t.unread) then return end
  local _, err = cli(root, { "read", id })
  if err then return report(err) end
  reload(root)
  refresh_views(root)
end

-- Threads at `lnum`, from a fresh list since they are about to be acted on.
local function at_line(root, rel, lnum)
  reload(root)
  return core.at_line(threads(root), rel, lnum)
end

-- Signs ----------------------------------------------------------------------

function M.refresh(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_loaded(buf) then return end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local root, rel = buf_location(buf)
  if not root then return end
  local count = vim.api.nvim_buf_line_count(buf)
  local list = threads(root)
  if watch(root) then
    reload(root)
    list = threads(root)
  end
  list = core.visible(list, rel)
  for _, t in ipairs(list) do
    local origin = ORIGIN[t.origin] or ORIGIN.dev
    local state = core.state(t)
    local head = state and STATE[state] or origin
    for l = t.anchor.start, math.min(t.anchor["end"], count) do
      local first = l == t.anchor.start
      vim.api.nvim_buf_set_extmark(buf, ns, l - 1, 0, {
        sign_text = first and head.icon or "│",
        sign_hl_group = first and head.hl or "RevaiRange",
        priority = origin.priority + (state and 2 or 0),
      })
    end
  end
end

-- Timeline rendering ---------------------------------------------------------

local function render_thread(root, id)
  local full, err = cli(root, { "show", id })
  if not full then return nil, err end
  return core.render(full, repo(root).by_id[id], utc_offset)
end

local function set_lines(buf, lines, marks)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, tl_ns, 0, -1)
  for _, mk in ipairs(marks or {}) do
    vim.api.nvim_buf_set_extmark(buf, tl_ns, mk[1], 0, { line_hl_group = mk[2] })
  end
end

-- Preview --------------------------------------------------------------------

local preview = { win = nil, src_win = nil }

local function close_preview()
  if preview.win and vim.api.nvim_win_is_valid(preview.win) then
    vim.api.nvim_win_close(preview.win, true)
  end
  preview.win = nil
end

local function show_preview(lines, marks)
  -- The preview closes on a real cursor move away from where it opened. The
  -- built-in CursorMoved close event is not used because a jump that precedes
  -- the preview fires CursorMoved after the float is already open.
  close_preview()
  local src = vim.api.nvim_get_current_buf()
  local pos = vim.api.nvim_win_get_cursor(0)
  preview.src_win = vim.api.nvim_get_current_win()
  local pbuf, pwin = vim.lsp.util.open_floating_preview(lines, "markdown", {
    border = "rounded",
    max_width = 90,
    focus_id = "revai",
    close_events = { "InsertEnter", "BufHidden" },
  })
  for _, mk in ipairs(marks or {}) do
    vim.api.nvim_buf_set_extmark(pbuf, tl_ns, mk[1], 0, { line_hl_group = mk[2] })
  end
  preview.win = pwin
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = src,
    callback = function()
      if not vim.api.nvim_win_is_valid(pwin) then return true end
      if vim.api.nvim_get_current_win() == pwin then return end
      local cur = vim.api.nvim_win_get_cursor(0)
      if cur[1] ~= pos[1] or cur[2] ~= pos[2] then
        vim.api.nvim_win_close(pwin, true)
        return true
      end
    end,
  })
end

local function preview_threads(root, list)
  local lines, marks = {}, {}
  for i, t in ipairs(list) do
    local l, m = render_thread(root, t.id)
    if not l then return report(m) end
    if i > 1 then vim.list_extend(lines, { "", "---", "" }) end
    for _, mk in ipairs(m) do table.insert(marks, { mk[1] + #lines, mk[2] }) end
    vim.list_extend(lines, l)
    mark_read(root, t.id)
  end
  show_preview(lines, marks)
end

-- With a preview already open, moves focus into it so it can be scrolled.
function M.preview()
  if preview.win and vim.api.nvim_win_is_valid(preview.win) then
    vim.api.nvim_set_current_win(preview.win)
    return
  end
  local root, rel = current_location()
  if not root then return end
  local hits = at_line(root, rel, vim.fn.line("."))
  if #hits == 0 then return vim.notify("No review thread on this line") end
  preview_threads(root, hits)
end

-- Drafts ---------------------------------------------------------------------

-- Unsent compose text, { [key] = text }, loaded from `drafts_file()` on first use.
local drafts

local function drafts_file()
  return M.drafts_file or (vim.fn.stdpath("state") .. "/revai/drafts.json")
end

local function load_drafts()
  if drafts then return drafts end
  drafts = {}
  local f = io.open(drafts_file(), "r")
  if f then
    local ok, data = pcall(vim.json.decode, f:read("*a"))
    f:close()
    if ok and type(data) == "table" then drafts = data end
  end
  return drafts
end

local function draft_key(root, id, target)
  if id then return root .. "#" .. id end
  return string.format("%s#new:%s:%d-%d", root, target.path, target.start, target.end_)
end

local function get_draft(root, id, target)
  return load_drafts()[draft_key(root, id, target)]
end

-- Stores `text` as the draft, or forgets the draft when `text` is blank.
local function set_draft(key, text)
  local all = load_drafts()
  local value = vim.trim(text) ~= "" and text or nil
  if all[key] == value then return end
  all[key] = value
  local path = drafts_file()
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f, err = io.open(path, "w")
  if not f then return report(err) end
  f:write(vim.json.encode(vim.tbl_isempty(all) and vim.empty_dict() or all))
  f:close()
end

-- Thread window --------------------------------------------------------------

-- The open thread window: { root, id, target, tl_buf, tl_win, c_buf, c_win }.
local view

function M.current_view()
  return view
end

-- Keeps the compose text of the open thread window as its draft.
local function stash_draft()
  if not view or not vim.api.nvim_buf_is_valid(view.c_buf) then return end
  local text = table.concat(vim.api.nvim_buf_get_lines(view.c_buf, 0, -1, false), "\n")
  set_draft(draft_key(view.root, view.id, view.target), text)
  vim.bo[view.c_buf].modified = false
end

local function close_view()
  if not view then return end
  stash_draft()
  local v = view
  view = nil
  for _, win in ipairs({ v.tl_win, v.c_win }) do
    if win and vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
  end
end

local function render_view()
  if not view or not vim.api.nvim_buf_is_valid(view.tl_buf) then return end
  local lines, marks
  if view.id then
    lines, marks = render_thread(view.root, view.id)
    if not lines then return report(marks) end
  else
    local tg = view.target
    local span = tg.start == tg.end_ and tostring(tg.start) or (tg.start .. "-" .. tg.end_)
    lines, marks = { string.format("%s:%s · new thread", tg.path, span) }, { { 0, "RevaiTitle" } }
  end
  set_lines(view.tl_buf, lines, marks)
  if vim.api.nvim_win_is_valid(view.tl_win) then
    vim.api.nvim_win_set_cursor(view.tl_win, { #lines, 0 })
  end
  if view.id then mark_read(view.root, view.id) end
end

-- Adds the compose text to the thread, creating the thread for a new one.
-- Returns false when the CLI refused it, keeping the text in place.
local function commit()
  if not view then return true end
  local buf = view.c_buf
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  if vim.trim(text) == "" then
    vim.bo[buf].modified = false
    return true
  end
  local key = draft_key(view.root, view.id, view.target)
  local message, err, partial
  if view.id then
    message, err, partial = cli(view.root, { "reply", view.id, "--as", "dev" }, { stdin = text })
    message = message or partial
  else
    local tg = view.target
    local thread
    thread, err, partial = cli(view.root, { "new", "--path", tg.path, "--lines", tg.start .. "-" .. tg.end_ }, { stdin = text })
    thread = thread or partial
    if thread then
      view.id = thread.id
      message = thread.messages[1]
    end
  end
  if not message then
    report(err)
    return false
  end
  if partial then
    vim.notify("revai: saved, " .. err, vim.log.levels.WARN)
  end
  set_draft(key, "")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  vim.bo[buf].modified = false
  local root = view.root
  reload(root)
  render_view()
  refresh_views(root)
  return true
end

-- Opens thread `id` in `root`, or a new thread on `target` ({ path, start,
-- end_ }) when `id` is nil.
local function open_thread(root, id, target)
  close_preview()
  close_view()
  local width = math.min(100, vim.o.columns - 6)
  local total = math.min(math.floor(vim.o.lines * 0.8), vim.o.lines - 6)
  local c_height = 6
  local tl_height = math.max(4, total - c_height - 2)
  local row = math.floor((vim.o.lines - total) / 2) - 1
  local col = math.floor((vim.o.columns - width) / 2)

  local tl_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[tl_buf].bufhidden = "wipe"
  vim.bo[tl_buf].filetype = "markdown"
  local tl_win = vim.api.nvim_open_win(tl_buf, false, {
    relative = "editor", width = width, height = tl_height, row = row, col = col,
    style = "minimal", border = "rounded", title = " review thread ", title_pos = "center",
  })
  vim.wo[tl_win].wrap = true
  vim.wo[tl_win].linebreak = true

  local c_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(c_buf, string.format("revai://%s/%s", root, id or "new"))
  vim.bo[c_buf].buftype = "acwrite"
  vim.bo[c_buf].bufhidden = "wipe"
  vim.bo[c_buf].swapfile = false
  vim.bo[c_buf].filetype = "markdown"
  local c_win = vim.api.nvim_open_win(c_buf, true, {
    relative = "editor", width = width, height = c_height, row = row + tl_height + 2, col = col,
    style = "minimal", border = "rounded", title = " reply ", title_pos = "center",
    footer = " :w send · q close, keeping the draft · ! queues for the PR ", footer_pos = "center",
  })
  vim.wo[c_win].wrap = true
  vim.wo[c_win].linebreak = true

  local this = { root = root, id = id, target = target, tl_buf = tl_buf, tl_win = tl_win, c_buf = c_buf, c_win = c_win }
  view = this
  render_view()

  local draft = get_draft(root, id, target)
  if draft then
    vim.api.nvim_buf_set_lines(c_buf, 0, -1, false, vim.split(draft, "\n"))
    vim.api.nvim_win_set_config(c_win, { title = " reply · draft ", title_pos = "center" })
    vim.api.nvim_win_set_cursor(c_win, { vim.api.nvim_buf_line_count(c_buf), 0 })
  end
  vim.bo[c_buf].modified = false

  vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = c_buf, callback = function() commit() end })
  -- The draft is stashed before :quit checks the buffer, so closing never
  -- needs `!` and never loses text.
  vim.api.nvim_create_autocmd("QuitPre", {
    buffer = c_buf,
    callback = function()
      if view == this then stash_draft() end
    end,
  })
  for _, buf in ipairs({ tl_buf, c_buf }) do
    vim.api.nvim_create_autocmd("WinClosed", {
      buffer = buf,
      once = true,
      -- Closing one window closes its partner, but never a thread window
      -- opened since.
      callback = function()
        if view == this then stash_draft() end
        vim.schedule(function()
          if view == this then close_view() end
        end)
      end,
    })
  end
  vim.keymap.set("n", "q", close_view, { buffer = c_buf, desc = "Close review thread, keeping the draft" })
  vim.keymap.set("n", "q", close_view, { buffer = tl_buf, desc = "Close review thread" })
  vim.keymap.set("n", "<Tab>", function() vim.api.nvim_set_current_win(tl_win) end,
    { buffer = c_buf, desc = "Focus timeline" })
  vim.keymap.set("n", "<Tab>", function() vim.api.nvim_set_current_win(c_win) end,
    { buffer = tl_buf, desc = "Focus reply" })
  vim.cmd(draft and "startinsert!" or "startinsert")
end

local function describe_thread(root, t)
  local mark = get_draft(root, t.id) and "[draft] " or ""
  return string.format("%s  %s%s", core.where(t), mark, t.first_line)
end

local function pick(root, list, prompt, cb)
  if #list == 1 then return cb(list[1]) end
  vim.ui.select(list, {
    prompt = prompt,
    format_item = function(t) return describe_thread(root, t) end,
  }, function(choice)
    if choice then cb(choice) end
  end)
end

-- Normal mode: start a new thread on the cursor line.
function M.new_thread()
  local root, rel = current_location()
  if not root then return end
  local lnum = vim.fn.line(".")
  open_thread(root, nil, { path = rel, start = lnum, end_ = lnum })
end

-- Normal mode: open a thread covering the cursor line, choosing when several
-- do. Returns false when no thread covers the line.
function M.open_thread()
  local root, rel = current_location()
  if not root then return false end
  local lnum = vim.fn.line(".")
  local hits = at_line(root, rel, lnum)
  if #hits == 0 then
    vim.notify("No open review thread on this line")
    return false
  end
  pick(root, hits, "Review thread", function(t)
    open_thread(root, t.id, { path = rel, start = lnum, end_ = lnum })
  end)
  return true
end

-- Visual mode: start a new thread on the selected lines.
function M.thread_range()
  local root, rel = current_location()
  local first, last = vim.fn.line("v"), vim.fn.line(".")
  if first > last then first, last = last, first end
  vim.cmd("normal! \27")
  if not root then return end
  open_thread(root, nil, { path = rel, start = first, end_ = last })
end

local function set_status(root, id, cmd)
  local _, err = cli(root, { cmd, id })
  if err then return report(err) end
  reload(root)
  refresh_views(root)
end

function M.resolve()
  local root, rel = current_location()
  if not root then return end
  local hits = at_line(root, rel, vim.fn.line("."))
  if #hits == 0 then return vim.notify("No open review thread on this line") end
  pick(root, hits, "Resolve review thread", function(t)
    set_status(root, t.id, "resolve")
    vim.notify("Review thread resolved")
  end)
end

function M.reopen()
  local root = git_root(vim.api.nvim_buf_get_name(0))
  if not root then return end
  reload(root)
  local resolved = vim.tbl_filter(function(t) return t.status == "resolved" end, threads(root))
  if #resolved == 0 then return vim.notify("No resolved review threads") end
  vim.ui.select(resolved, {
    prompt = "Reopen review thread",
    format_item = function(t) return describe_thread(root, t) end,
  }, function(t)
    if t then set_status(root, t.id, "reopen") end
  end)
end

-- direction: 1 for next, -1 for previous. Wraps around the file and previews
-- the thread landed on.
function M.jump(direction)
  if preview.win and vim.api.nvim_get_current_win() == preview.win
    and preview.src_win and vim.api.nvim_win_is_valid(preview.src_win) then
    vim.api.nvim_set_current_win(preview.src_win)
  end
  close_preview()
  local root, rel = buf_location(0)
  if not root then return end
  local target = core.next_thread(threads(root), rel, vim.fn.line("."), direction)
  if not target then return vim.notify("No review threads in this file") end
  vim.cmd("normal! m'")
  vim.api.nvim_win_set_cursor(0, { target.anchor.start, 0 })
  M.preview()
end

-- Quickfix -------------------------------------------------------------------

local QF_TITLE = "Review: open threads"

-- The root whose threads fill the review list in quickfix, rebuilt in place
-- when thread states change.
local qf_root

local function qf_items(root)
  return core.qf_items(root, threads(root))
end

function M.refresh_qf()
  if not qf_root then return end
  local cur = vim.fn.getqflist({ title = 0, idx = 0 })
  if cur.title ~= QF_TITLE then return end
  vim.fn.setqflist({}, "r", { title = QF_TITLE, items = qf_items(qf_root), idx = cur.idx })
end

function M.quickfix()
  local root = git_root(vim.api.nvim_buf_get_name(0))
  if not root then return vim.notify("Not inside a git repository", vim.log.levels.WARN) end
  reload(root)
  local items = qf_items(root)
  if #items == 0 then return vim.notify("No review threads found", vim.log.levels.WARN) end
  vim.fn.setqflist({}, " ", { title = QF_TITLE, items = items })
  qf_root = root
  vim.cmd("copen")
  vim.cmd("wincmd p")
end

-- Runs a quickfix motion (:cnext etc.) and previews the thread landed on when
-- the item came from a review list.
function M.qf_step(cmd)
  close_preview()
  local ok, err = pcall(vim.cmd, vim.v.count1 .. cmd)
  if not ok then
    vim.notify((tostring(err):gsub("^.-:E", "E")), vim.log.levels.WARN)
    return
  end
  local qf = vim.fn.getqflist({ idx = 0, items = 0 })
  local item = qf.items[qf.idx]
  local data = item and item.user_data
  if type(data) == "table" and data.revai_id then
    preview_threads(data.revai_root, { { id = data.revai_id } })
  end
end

-- Jumps to the quickfix item under the cursor, like <CR>, and previews its
-- thread when it came from a review list.
function M.qf_enter()
  close_preview()
  local idx = vim.fn.line(".")
  local ok, err = pcall(vim.cmd, idx .. "cc")
  if not ok then
    vim.notify((tostring(err):gsub("^.-:E", "E")), vim.log.levels.WARN)
    return
  end
  local item = vim.fn.getqflist({ items = 0 }).items[idx]
  local data = item and item.user_data
  if type(data) == "table" and data.revai_id then
    preview_threads(data.revai_root, { { id = data.revai_id } })
  end
end

-- Opens the thread of the quickfix item under the cursor.
function M.qf_open()
  local qf = vim.fn.getqflist({ items = 0 })
  local item = qf.items[vim.fn.line(".")]
  local data = item and item.user_data
  if type(data) == "table" and data.revai_id then
    vim.cmd("wincmd p")
    open_thread(data.revai_root, data.revai_id)
  end
end

function M.status()
  local root = git_root(vim.api.nvim_buf_get_name(0))
  if not root then return end
  local s, err = cli(root, { "status" })
  if not s then return report(err) end
  local c = s.counts
  local run, spend = s.agent, s.session
  local f = cli(root, { "focus" })
  local focus = f and f.focus and vim.trim(f.focus):gsub("%s*\n%s*", " ")
  vim.notify(table.concat({
    "Review " .. s.review,
    string.format("%d open · %d resolved · %d orphaned", c.open, c.resolved, c.orphaned),
    string.format("waiting: %d on agent · %d on you", c.waiting_on_agent, c.waiting_on_dev),
    string.format("sends not posted: %d failed · %d queued", c.failed or 0, c.queued),
    "agent: " .. (run and string.format("running %s since %s", run.request, run.started_at) or "idle"),
    "spend: " .. (spend and string.format("$%.2f over %d runs", spend.cost, spend.runs) or "none yet"),
    "focus: " .. (focus or "none"),
  }, "\n"))
end

-- Deletes the whole review after one confirmation, cancelling an active agent
-- run first since revai refuses to clear while one holds the review.
function M.clear()
  local root = git_root(vim.api.nvim_buf_get_name(0))
  if not root then return end
  local s, err = cli(root, { "status" })
  if not s then return report(err) end
  if not s.exists then return vim.notify("Review " .. s.review .. ": nothing to clear") end
  local c = s.counts
  local lines = {
    string.format("Delete review %s: %d threads, the agent's brief and discussion?", s.review, c.threads),
  }
  if s.agent then table.insert(lines, "The running agent will be cancelled.") end
  local unposted = c.queued + (c.failed or 0)
  if unposted > 0 then
    table.insert(lines, string.format("%d unposted sends will be lost.", unposted))
  end
  table.insert(lines, "Comments on the PR return on the next sync.")
  if vim.fn.confirm(table.concat(lines, "\n"), "&Delete\n&Cancel", 2) ~= 1 then return end

  local agent = require("user.revai.agent")
  if s.agent then
    local _, cerr = cli(root, { "agent", "cancel" })
    if cerr and agent.running(root) then return report(cerr) end
    if not vim.wait(10000, function() return agent.running(root) == nil end, 100) then
      return report("the agent run did not stop; review not cleared")
    end
  end
  local _, clear_err = cli(root, { "clear", "--yes" })
  if clear_err then return report(clear_err) end
  M.reset()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do M.refresh(buf) end
  vim.notify("Review " .. s.review .. ": cleared")
end

-- Pulls the PR's comments and re-places local threads where their code is
-- now (`revai sync`).
function M.sync()
  local root = git_root(vim.api.nvim_buf_get_name(0))
  if not root then return vim.notify("Not inside a git repository", vim.log.levels.WARN) end
  local out, err = cli(root, { "sync" })
  if not out then return report(err) end
  local l, r = out["local"], out.remote
  local lines = {}
  if r and r.skipped then
    table.insert(lines, "Bitbucket: skipped, " .. r.skipped)
  elseif r and r.pr then
    table.insert(lines, string.format("PR %d: %d added, %d updated, %d removed",
      r.pr.id, #r.added, #r.updated, #r.removed))
  elseif r then
    table.insert(lines, "Bitbucket: no pull request from this branch")
  end
  table.insert(lines, string.format("Local: %d moved, %d restored, %d orphaned",
    #l.moved, #l.restored, #l.orphaned))
  for _, o in ipairs(l.orphaned) do
    table.insert(lines, string.format("orphaned %s (was %s)", o.id, o.at))
  end
  vim.notify(table.concat(lines, "\n"), #l.orphaned > 0 and vim.log.levels.WARN or nil)
  reload(root)
  refresh_views(root)
end

-- Publishes the review's queued and failed sends to the PR (`revai post`)
-- after confirming what will be posted.
function M.post()
  local root = git_root(vim.api.nvim_buf_get_name(0))
  if not root then return vim.notify("Not inside a git repository", vim.log.levels.WARN) end
  local plan, err = cli(root, { "post", "--dry-run" })
  if not plan then return report(err) end
  local sends = plan.sends or {}
  if #sends == 0 then return vim.notify("revai: nothing to post") end
  local threads = {}
  for _, s in ipairs(sends) do threads[s.thread] = true end
  local prompt = string.format("Post %d send%s in %d thread%s to PR %d?", #sends, #sends == 1 and "" or "s",
    vim.tbl_count(threads), vim.tbl_count(threads) == 1 and "" or "s", plan.pr)
  if vim.fn.confirm(prompt, "&Post\n&Cancel", 2) ~= 1 then return end
  vim.notify("revai: posting…")
  cli(root, { "post" }, nil, function(out, perr, partial)
    local res = out or partial
    local posted = 0
    for _, s in ipairs(res and res.sends or {}) do
      if s.state == "posted" then posted = posted + 1 end
    end
    if perr then
      report(string.format("posted %d; %s", posted, perr))
    else
      vim.notify(string.format("revai: posted %d send%s", posted, posted == 1 and "" or "s"))
    end
    reload(root)
    refresh_views(root)
  end)
end

refresh_views = function(root)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    M.refresh(buf)
  end
  M.refresh_qf()
  if view and view.root == root and view.id then render_view() end
end

M.git_root = git_root

-- Forgets every cached review, stopping their watchers.
function M.reset()
  close_view()
  close_preview()
  for _, r in pairs(repos) do
    for _, w in ipairs(r.watchers or {}) do w:close() end
  end
  repos, qf_root, drafts = {}, nil, nil
end

-- Setup ----------------------------------------------------------------------

function M.setup()
  local map = vim.keymap.set
  map("n", "<leader>mc", M.new_thread, { desc = "Review: start thread" })
  map("n", "<leader>mo", M.open_thread, { desc = "Review: open thread" })
  map("n", "<leader>mk", M.preview, { desc = "Review: preview thread" })
  map("x", "<leader>mc", M.thread_range, { desc = "Review: start thread on selection" })
  map("n", "<leader>md", M.resolve, { desc = "Review: resolve thread" })
  map("n", "<leader>mu", M.reopen, { desc = "Review: reopen resolved thread" })
  map("n", "<leader>ml", M.quickfix, { desc = "Review: open threads to quickfix" })
  map("n", "<leader>mi", M.status, { desc = "Review: status" })
  map("n", "<leader>ms", M.sync, { desc = "Review: re-place threads (sync)" })
  map("n", "<leader>mp", M.post, { desc = "Review: post queued sends to the PR" })
  map("n", "<leader>mX", M.clear, { desc = "Review: delete the whole review" })
  vim.api.nvim_create_user_command("ReviewClear", M.clear,
    { desc = "Delete the review: threads, unposted sends, the agent's brief and discussion" })
  agent.setup()
  map("n", "]q", function() M.qf_step("cnext") end, { desc = "Next quickfix item" })
  map("n", "[q", function() M.qf_step("cprevious") end, { desc = "Previous quickfix item" })
  map("n", "]r", function() M.jump(1) end, { desc = "Next review thread" })
  map("n", "[r", function() M.jump(-1) end, { desc = "Previous review thread" })


  local group = vim.api.nvim_create_augroup("revai", { clear = true })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufEnter" }, {
    group = group,
    callback = function(args) M.refresh(args.buf) end,
  })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "qf",
    callback = function(args)
      map("n", "<leader>mo", M.qf_open, { buffer = args.buf, desc = "Review: open thread" })
      if vim.fn.getwininfo(vim.fn.win_getid())[1].loclist == 0 then
        map("n", "<CR>", M.qf_enter, { buffer = args.buf, desc = "Go to item and preview its review thread" })
      end
    end,
  })
end

return M
