-- init.lua

vim.g.mapleader = " " -- <Space> is leader

require("user.options")
require("user.theme")
require("user.plugins") -- sets up plugin manager + plugins
require("user.autosave").setup()
require("user.treesitter")
require("user.textobjects")
require("user.lsp")
require("user.lualine")
require("user.telescope")
require("user.terminal")
require("user.keymaps")
require("user.markdown_links").setup()
require("user.revai").setup()
