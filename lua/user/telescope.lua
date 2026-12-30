require("telescope").setup({})
local builtin = require("telescope.builtin")
local map = vim.keymap.set

-- Literal search across the current file's git repository, or the working
-- directory when the file is not in one.
local function grep_project(text)
  local args = { "--hidden", "--glob=!.git" }
  -- ripgrep rejects patterns containing a newline unless multiline is enabled.
  if text:find("\n", 1, true) then
    table.insert(args, "--multiline")
  end
  builtin.grep_string({
    search = text,
    cwd = vim.fs.root(0, ".git") or vim.fn.getcwd(),
    additional_args = args,
  })
end

map("n", "<leader>ff", function()
  builtin.find_files({ hidden = true })
end, { desc = "Find files" })
map("n", "<leader>fg", function()
  builtin.live_grep({ additional_args = { "--hidden" } })
end, { desc = "Live grep" })
-- Escape hatch: also include gitignored files (node_modules, build output, …)
map("n", "<leader>fh", function()
  builtin.find_files({ hidden = true, no_ignore = true })
end, { desc = "Find files (all, no ignore)" })
map("n", "<leader>fH", function()
  builtin.live_grep({ additional_args = { "--hidden", "--no-ignore" } })
end, { desc = "Live grep (all, no ignore)" })
map("n", "<leader>fb", builtin.buffers,     { desc = "Buffers" })
map("n", "<leader>ft", builtin.help_tags,   { desc = "Help tags" })
map("n", "<leader>fk", builtin.keymaps,     { desc = "Keymaps" })
map("n", "<leader>fr", builtin.resume,      { desc = "Resume last picker" })
map("n", "<leader>fd", builtin.diagnostics, { desc = "Workspace diagnostics" })
map("n", "<leader>fs", builtin.lsp_workspace_symbols, { desc = "Workspace symbols" })
map("n", "<leader>fo", builtin.oldfiles,    { desc = "Recent files" })
map("n", "<leader>fw", function()
  grep_project(vim.fn.expand("<cword>"))
end, { desc = "Grep word under cursor (project)" })
map("n", "<leader>f/", builtin.current_buffer_fuzzy_find, { desc = "Search current buffer" })
map("n", "<leader>fc", builtin.git_status,  { desc = "Git changed files" })

map("x", "<leader>fw", function()
  local lines = vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), {
    type = vim.fn.mode(),
  })
  local selection = table.concat(lines, "\n")
  if selection ~= "" then
    grep_project(selection)
  end
end, { desc = "Grep selection (project)" })
