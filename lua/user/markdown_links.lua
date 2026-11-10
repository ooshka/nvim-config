-- lua/user/markdown_links.lua
--
-- <CR> in markdown follows a link under the cursor (`[x](path#L10-L20)` or a
-- URL) or a bare `path:10-20`, resolving paths relative to the file and then
-- to the repository root.

local M = {}

local flash_ns = vim.api.nvim_create_namespace("user_markdown_links_flash")

local function git_root(path)
  return vim.fs.root(path ~= "" and path or vim.fn.getcwd(), ".git")
end

local function open_location(path, first, last)
  vim.cmd.edit(vim.fn.fnameescape(path))
  if not first then return end
  local count = vim.api.nvim_buf_line_count(0)
  first = math.min(first, count)
  last = math.min(last or first, count)
  vim.api.nvim_win_set_cursor(0, { first, 0 })
  vim.cmd("normal! zz")
  vim.hl.range(0, flash_ns, "Visual", { first - 1, 0 }, { last - 1, -1 }, { timeout = 800 })
end

local function resolve(target)
  local base = vim.fs.dirname(vim.api.nvim_buf_get_name(0))
  for _, dir in ipairs({ base, git_root(base) or base }) do
    local p = vim.fs.normalize(dir .. "/" .. target)
    if vim.uv.fs_stat(p) then return p end
  end
end

-- Returns false when there is nothing to follow.
function M.follow()
  local line = vim.api.nvim_get_current_line()
  local col = vim.fn.col(".")

  local init = 1
  while true do
    local s, e, target = line:find("%[[^%]]*%]%(([^)%s]+)[^)]*%)", init)
    if not s then break end
    if col >= s and col <= e then
      if target:match("^%a[%w+.-]*://") then
        vim.ui.open(target)
        return true
      end
      local file, anchor = target:match("^([^#]*)#?(.*)$")
      local a, b = anchor:match("^L(%d+)%-?L?(%d*)$")
      local p = file == "" and vim.api.nvim_buf_get_name(0) or resolve(file)
      if p then
        open_location(p, tonumber(a), tonumber(b ~= "" and b or a))
        return true
      end
      vim.notify("Link target not found: " .. file, vim.log.levels.WARN)
      return true
    end
    init = e + 1
  end

  local word = vim.fn.expand("<cWORD>"):gsub("^[`(%[<]+", ""):gsub("[`)%]>,.;:]+$", "")
  local wp, wa, wb = word:match("^(.-):(%d+)%-?(%d*)$")
  local p = resolve(wp or word)
  if p and vim.fn.isdirectory(p) == 0 then
    open_location(p, tonumber(wa), tonumber(wb ~= "" and wb or wa))
    return true
  end
  return false
end

function M.setup()
  vim.api.nvim_create_autocmd("FileType", {
    group = vim.api.nvim_create_augroup("user_markdown_links", { clear = true }),
    pattern = "markdown",
    callback = function(args)
      local name = vim.api.nvim_buf_get_name(args.buf)
      if name == "" or name:match("^%a+://") then return end
      -- Lets the built-in gf/gF resolve repo-relative paths from any cwd.
      local root = git_root(name)
      if root then
        vim.bo[args.buf].path = vim.go.path .. "," .. root
      end
      vim.keymap.set("n", "<CR>", function()
        if not M.follow() then
          vim.api.nvim_feedkeys(vim.keycode("<CR>"), "n", false)
        end
      end, { buffer = args.buf, desc = "Follow link" })
    end,
  })
end

return M
