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
-- (`M.post`). `M.queue` sends `!` for the thread on show, and `M.unqueue` takes
-- its latest unposted send back. `M.request_draft` asks the agent to turn its
-- last message into a comment that `M.queue` can send.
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
hl("RevaiRange", "NonText")
hl("RevaiFailedSign", "DiagnosticError")
hl("RevaiUnreadSign", "DiagnosticWarn")
hl("RevaiWaitingSign", "DiagnosticWarn")
hl("RevaiPendingSign", "DiagnosticInfo")
hl("RevaiAgentSign", "DiagnosticInfo")
hl("RevaiQueuedSign", "DiagnosticOk")
hl("RevaiDoneSign", "Comment")
hl("RevaiPrivateHeader", "Comment")
hl("RevaiPublicHeader", "DiagnosticOk")
hl("RevaiSendHeader", "DiagnosticWarn")
hl("RevaiTitle", "Title")

local STATE_HL = {
  failed = "RevaiFailedSign", unread = "RevaiUnreadSign", waiting = "RevaiWaitingSign",
  pending = "RevaiPendingSign", agent = "RevaiAgentSign", queued = "RevaiQueuedSign", done = "RevaiDoneSign",
}

-- Among threads on one line, the one to act on shows.
local SIGN_PRIORITY = { dev = 22, agent = 21, ready = 20, done = 19 }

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
    local state = core.state(t)
    for l = t.anchor.start, math.min(t.anchor["end"], count) do
      local first = l == t.anchor.start
      vim.api.nvim_buf_set_extmark(buf, ns, l - 1, 0, {
        sign_text = first and core.ICON[state] or "│",
        sign_hl_group = first and STATE_HL[state] or "RevaiRange",
        priority = SIGN_PRIORITY[t.stage],
      })
    end
  end
end

-- Timeline rendering ---------------------------------------------------------

-- The id of the last message rendered for each thread, by thread id.
local shown = {}

local function render_thread(root, id)
  local full, err = cli(root, { "show", id })
  if not full then return nil, err end
  shown[id] = full.messages[#full.messages].id
  return core.render(full, repo(root).by_id[id], utc_offset)
end

-- Colours the window's border by the state of `summaries`, the threads it
-- shows, and names that state in its title.
local function set_frame(win, summaries)
  if not (win and vim.api.nvim_win_is_valid(win)) or #summaries == 0 then return end
  local title, state = core.title(summaries)
  vim.wo[win].winhighlight = "FloatBorder:" .. STATE_HL[state]
  vim.api.nvim_win_set_config(win, { title = { { title, STATE_HL[state] } }, title_pos = "center" })
end

-- Shows line `unread` at the top of the window, or else its last line at the
-- bottom.
local function show_from(win, unread)
  vim.api.nvim_win_call(win, function()
    vim.api.nvim_win_set_cursor(win, { unread or vim.api.nvim_buf_line_count(0), 0 })
    vim.cmd("normal! " .. (unread and "zt" or "zb"))
  end)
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

-- The open preview: { win, buf, src_win, root, ids }.
local preview = {}

local function close_preview()
  if preview.win and vim.api.nvim_win_is_valid(preview.win) then
    vim.api.nvim_win_close(preview.win, true)
  end
  preview.win = nil
end

local function open_preview(lines)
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
  preview.buf, preview.win = pbuf, pwin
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

-- The threads `ids` one after another: lines, line highlights and the line of
-- the first unread message; or nil and an error.
local function render_threads(root, ids)
  local lines, marks, unread = {}, {}, nil
  for i, id in ipairs(ids) do
    local l, m, u = render_thread(root, id)
    if not l then return nil, m end
    if i > 1 then vim.list_extend(lines, { "", "---", "" }) end
    for _, mk in ipairs(m) do table.insert(marks, { mk[1] + #lines, mk[2] }) end
    if u and not unread then unread = u + #lines end
    vim.list_extend(lines, l)
  end
  return lines, marks, unread
end

local function summaries_of(root, ids)
  local out = {}
  for _, id in ipairs(ids) do table.insert(out, repo(root).by_id[id]) end
  return out
end

-- Updates a window showing threads, moving to the first unread message or the
-- end when their messages changed. The first line carries only the state.
local function update_text(win, buf, lines, marks, unread)
  local shown = vim.api.nvim_buf_get_lines(buf, 1, -1, false)
  if vim.deep_equal(shown, vim.list_slice(lines, 2)) then
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_text(buf, 0, 0, 0, -1, { lines[1] })
    vim.bo[buf].modifiable = false
    return
  end
  set_lines(buf, lines, marks)
  if vim.api.nvim_win_is_valid(win) then show_from(win, unread) end
end

local function refresh_preview()
  if not (preview.win and vim.api.nvim_win_is_valid(preview.win)) then return end
  local lines, marks, unread = render_threads(preview.root, preview.ids)
  if not lines then return end
  update_text(preview.win, preview.buf, lines, marks, unread)
  set_frame(preview.win, summaries_of(preview.root, preview.ids))
end

local function preview_threads(root, ids)
  local lines, marks, unread = render_threads(root, ids)
  if not lines then return report(marks) end
  open_preview(lines)
  preview.root, preview.ids = root, ids
  -- The float reflows the markdown it is given; line numbers hold only for
  -- the text as rendered.
  set_lines(preview.buf, lines, marks)
  show_from(preview.win, unread)
  set_frame(preview.win, summaries_of(root, ids))
  for _, id in ipairs(ids) do mark_read(root, id) end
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
  preview_threads(root, vim.tbl_map(function(t) return t.id end, hits))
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
  local lines, marks, unread
  if view.id then
    lines, marks, unread = render_thread(view.root, view.id)
    if not lines then return report(marks) end
  else
    local tg = view.target
    local span = tg.start == tg.end_ and tostring(tg.start) or (tg.start .. "-" .. tg.end_)
    lines, marks = { string.format("%s:%s · new thread", tg.path, span) }, { { 0, "RevaiTitle" } }
  end
  update_text(view.tl_win, view.tl_buf, lines, marks, unread)
  if not view.id then return end
  local summary = repo(view.root).by_id[view.id]
  if summary then
    set_frame(view.tl_win, { summary })
    if vim.api.nvim_win_is_valid(view.c_win) then
      vim.wo[view.c_win].winhighlight = vim.wo[view.tl_win].winhighlight
    end
  end
  mark_read(view.root, view.id)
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
    footer = " :w send · q close, keeping the draft · ! or <leader>my queues for the PR ", footer_pos = "center",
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

-- The review list in quickfix, rebuilt in place when thread states change:
-- { root, list, ids, passed }. `passed` means the current item is already the
-- next one to visit: nothing in the list was visited yet, or the thread
-- visited last has left it.
local qf

local function qf_ids(items)
  return vim.tbl_map(function(i) return i.user_data.revai_id end, items)
end

-- Whether quickfix holds the review list, rather than one loaded since.
local function qf_current()
  return qf ~= nil and vim.fn.getqflist({ title = 0 }).title == qf.list.title
end

function M.refresh_qf()
  if not qf_current() then return end
  local items = core.qf_items(qf.root, threads(qf.root), qf.list.filter, qf.ids)
  local ids = qf_ids(items)
  local at = vim.fn.getqflist({ idx = 0 }).idx
  local idx, passed = core.follow(qf.ids, at, ids)
  qf.passed = passed or (qf.passed and ids[idx] == qf.ids[at])
  qf.ids = ids
  vim.fn.setqflist({}, "r", { title = qf.list.title, items = items, idx = idx })
end

local function describe_counts(c)
  return string.format("%d your turn · %d with agent · %d ready to post · %d done", c.dev, c.agent, c.ready, c.done)
end

-- Loads one of `core.LISTS` into quickfix, every open thread by default.
function M.quickfix(name)
  local root = git_root(vim.api.nvim_buf_get_name(0))
  if not root then return vim.notify("Not inside a git repository", vim.log.levels.WARN) end
  reload(root)
  local list = core.LISTS[name or "all"]
  local items = core.qf_items(root, threads(root), list.filter)
  if #items == 0 then
    return vim.notify(list.title .. ": none\n" .. describe_counts(core.counts(threads(root))))
  end
  vim.fn.setqflist({}, " ", { title = list.title, items = items })
  qf = { root = root, list = list, ids = qf_ids(items), passed = true }
  vim.cmd("copen")
  vim.cmd("wincmd p")
end

-- The review thread of quickfix item `idx`: root and id, or nil.
local function qf_thread(idx)
  local item = vim.fn.getqflist({ items = 0 }).items[idx]
  local data = item and item.user_data
  if type(data) == "table" and data.revai_id then return data.revai_root, data.revai_id end
end

-- Runs an Ex command that moves through quickfix, then previews the thread it
-- lands on when that item came from a review list.
local function qf_move(cmd)
  close_preview()
  local ok, err = pcall(vim.cmd, cmd)
  if not ok then
    vim.notify((tostring(err):gsub("^.-:E", "E")), vim.log.levels.WARN)
    return
  end
  if qf then qf.passed = false end
  local root, id = qf_thread(vim.fn.getqflist({ idx = 0 }).idx)
  if root then preview_threads(root, { id }) end
end

-- Runs :cnext or :cprevious, repeated by a count.
function M.qf_step(cmd)
  local count = vim.v.count1
  if cmd == "cnext" and qf_current() and qf.passed then
    return qf_move(math.min(vim.fn.getqflist({ idx = 0 }).idx + count - 1, #qf.ids) .. "cc")
  end
  qf_move(count .. cmd)
end

-- Jumps to the quickfix item under the cursor, like <CR>.
function M.qf_enter()
  qf_move(vim.fn.line(".") .. "cc")
end

-- Opens the thread of the quickfix item under the cursor.
function M.qf_open()
  local root, id = qf_thread(vim.fn.line("."))
  if not root then return end
  vim.cmd("wincmd p")
  open_thread(root, id)
end

-- Resolves the thread of the quickfix item under the cursor, the way to
-- resolve one that is not on a line of code.
function M.qf_resolve()
  local root, id = qf_thread(vim.fn.line("."))
  if not root then return end
  set_status(root, id, "resolve")
  vim.notify("Review thread resolved")
end

-- Statusline segments ({ highlight, text }) for the review of the current
-- buffer's repository, once it is loaded.
local roots = {}
function M.statusline()
  local buf = vim.api.nvim_get_current_buf()
  local root
  if view and (buf == view.c_buf or buf == view.tl_buf) then
    root = view.root
  else
    local path = vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) or ""
    if path == "" then path = vim.fn.getcwd() end
    if roots[path] == nil then roots[path] = git_root(path) or false end
    root = roots[path]
  end
  local r = root and repos[root]
  if not r then return {} end
  return vim.tbl_map(function(s) return { STATE_HL[s[1]], s[2] } end, core.progress(r.threads))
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
    describe_counts(s.stages),
    string.format("audited: %d addressed · %d need work", s.verdicts.addressed, s.verdicts.needs_work),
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
  local a = out.audit
  local behind = a and a.head ~= a.pr_head
  if behind then
    table.insert(lines, string.format("The checkout (%s) is not the PR's latest commit (%s): pull or push, then sync again",
      a.head:sub(1, 10), a.pr_head:sub(1, 10)))
  elseif a and #a.threads > 0 then
    table.insert(lines, string.format("%d PR threads not checked against %s: <leader>mv audits them",
      #a.threads, a.head:sub(1, 10)))
  end
  vim.notify(table.concat(lines, "\n"), (behind or #l.orphaned > 0) and vim.log.levels.WARN or nil)
  reload(root)
  refresh_views(root)
end

-- Replies `text` as the developer to thread `id`, unless `refuse(last)` gives a
-- reason not to or its last message has not been shown yet, so nothing is
-- answered unread. `failed` and `done` word the outcome. Returns whether it
-- replied.
local function reply_to_last(root, id, text, refuse, failed, done)
  local full, err = cli(root, { "show", id })
  if not full then
    report(err)
    return false
  end
  local last = full.messages[#full.messages]
  local refusal = refuse(last)
  if not refusal and last.id ~= shown[id] then
    refusal = "a new message has arrived; read it first"
  end
  if refusal then
    vim.notify(failed .. ": " .. refusal, vim.log.levels.WARN)
    return false
  end
  local message, rerr = cli(root, { "reply", id, "--as", "dev" }, { stdin = text })
  if not message then
    report(rerr)
    return false
  end
  reload(root)
  refresh_views(root)
  vim.notify(done)
  return true
end

-- Runs `reply(root, id)` for the thread on show. The thread window closes once
-- it replied, keeping any draft; the preview stays, showing the new state.
local function reply_to_shown(reply, failed, hint, prompt)
  if view then
    if not view.id then return vim.notify(failed .. ": the thread has no messages yet", vim.log.levels.WARN) end
    if reply(view.root, view.id) then close_view() end
    return
  end
  if not (preview.win and vim.api.nvim_win_is_valid(preview.win)) then return vim.notify(hint) end
  local root = preview.root
  pick(root, summaries_of(root, preview.ids), prompt, function(t) reply(root, t.id) end)
end

-- Queues the last message of the thread on show for the PR, as a reply of `!`
-- does.
function M.queue()
  reply_to_shown(function(root, id)
    return reply_to_last(root, id, "!", function(last)
      if last.kind == "send" then return "the last message is already " .. last.send.state end
      if vim.startswith(last.author, "remote:") then return "the last message is already on the PR" end
    end, "Not queued", "Queued for the PR")
  end, "Not queued", "Open or preview a review thread to queue its last message", "Queue the last message of")
end

local DRAFT_REQUEST = "That sounds good. Please draft a comment to that effect."

-- Agrees with the agent's last message in the thread on show and asks for it as
-- a comment for the PR. The thread then waits on the agent, which runs only
-- when asked.
function M.request_draft()
  reply_to_shown(function(root, id)
    return reply_to_last(root, id, DRAFT_REQUEST, function(last)
      if last.kind == "send" or last.author ~= "agent" then return "the last message is not the agent's" end
    end, "No draft requested", "Draft requested; waiting on the agent")
  end, "No draft requested", "Open or preview a review thread to request a draft comment",
    "Request a draft comment in")
end

-- Takes back the latest unposted send of the thread on show, leaving its window
-- open. Text the send does not share with the message before it stays in the
-- thread as a private comment.
function M.unqueue()
  local root, ids
  if view then
    root, ids = view.root, { view.id }
  elseif preview.win and vim.api.nvim_win_is_valid(preview.win) then
    root, ids = preview.root, preview.ids
  else
    return vim.notify("Open or preview a review thread to un-queue its last send")
  end
  local list = vim.tbl_filter(function(t) return t.queued + t.failed > 0 end, summaries_of(root, ids))
  if #list == 0 then return vim.notify("Nothing to un-queue in this thread", vim.log.levels.WARN) end
  pick(root, list, "Un-queue the last send of", function(t)
    local out, err = cli(root, { "unqueue", t.id })
    if not out then return report(err) end
    reload(root)
    refresh_views(root)
    vim.notify(out.kept and "Un-queued; its text stays as a private comment" or "Un-queued")
  end)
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
  refresh_preview()
  local ok, lualine = pcall(require, "lualine")
  if ok then lualine.refresh() end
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
  repos, qf, drafts, roots = {}, nil, nil, {}
end

-- Setup ----------------------------------------------------------------------

function M.setup()
  local map = vim.keymap.set
  map("n", "<leader>mc", M.new_thread, { desc = "Review: start thread" })
  map("n", "<leader>mo", M.open_thread, { desc = "Review: open thread" })
  map("n", "<leader>mk", M.preview, { desc = "Review: preview thread" })
  map("n", "<leader>my", M.queue, { desc = "Review: queue the shown thread's last message for the PR" })
  map("n", "<leader>mt", M.request_draft, { desc = "Review: ask the agent to turn its last message into a comment" })
  map("n", "<leader>mY", M.unqueue, { desc = "Review: un-queue the shown thread's last unposted send" })
  map("x", "<leader>mc", M.thread_range, { desc = "Review: start thread on selection" })
  map("n", "<leader>md", M.resolve, { desc = "Review: resolve thread" })
  map("n", "<leader>mu", M.reopen, { desc = "Review: reopen resolved thread" })
  map("n", "<leader>ml", function() M.quickfix("all") end, { desc = "Review: list open threads" })
  map("n", "<leader>mw", function() M.quickfix("dev") end, { desc = "Review: list threads waiting on you" })
  map("n", "<leader>mV", function() M.quickfix("addressed") end, { desc = "Review: list addressed threads to resolve" })
  map("n", "<leader>mq", function() M.quickfix("unposted") end, { desc = "Review: list sends to post" })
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
      map("n", "<leader>md", M.qf_resolve, { buffer = args.buf, desc = "Review: resolve thread" })
      if vim.fn.getwininfo(vim.fn.win_getid())[1].loclist == 0 then
        map("n", "<CR>", M.qf_enter, { buffer = args.buf, desc = "Go to item and preview its review thread" })
      end
    end,
  })
end

return M
