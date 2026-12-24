-- lua/user/plugins.lua

-- Bootstrap lazy.nvim if it's not installed yet
local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not vim.loop.fs_stat(lazypath) then
  vim.fn.system({
    "git",
    "clone",
    "--filter=blob:none",
    "https://github.com/folke/lazy.nvim.git",
    "--branch=stable",
    lazypath,
  })
end
vim.opt.rtp:prepend(lazypath)

-- Tell lazy.nvim which plugins to install
require("lazy").setup({
  -- 1. LSP support (language servers, autocompletion, snippets)
  {
    "neovim/nvim-lspconfig",
  },
  {
    "williamboman/mason.nvim",          -- LSP/DAP/tool installer UI
    build = ":MasonUpdate",
  },
  {
    "williamboman/mason-lspconfig.nvim" -- Mason <-> lspconfig bridge
  },
  {
    "mfussenegger/nvim-jdtls", -- Java: richer jdtls setup (see ftplugin/java.lua)
    ft = "java",
  },

  -- Autocompletion stack
  {
    "hrsh7th/nvim-cmp",
    dependencies = {
      "hrsh7th/cmp-nvim-lsp",
      "L3MON4D3/LuaSnip",
      "saadparwaiz1/cmp_luasnip",
    },
  },

  -- 2. Treesitter (better syntax highlighting & text objects)
  {
    "nvim-treesitter/nvim-treesitter",
    branch = "main",
    lazy = false,
    build = ":TSUpdate",
    dependencies = {
      {
        "nvim-treesitter/nvim-treesitter-textobjects",
        branch = "main",
      },
    },
  },
  {
    "MeanderingProgrammer/render-markdown.nvim",
    ft = "markdown",
    cmd = "RenderMarkdown",
    dependencies = { "nvim-treesitter/nvim-treesitter", "nvim-tree/nvim-web-devicons" },
    opts = {},
  },

  -- 3. UI niceties
  -- which-key: popup of available keybinds as you type a prefix. Surfaces our
  -- <leader> namespaces and makes prefix collisions visible instead of silent.
  -- Group labels below name the namespaces; the actual binds live in their
  -- usual files (keymaps.lua, telescope.lua, the LspAttach block in lsp.lua).
  {
    "folke/which-key.nvim",
    event = "VeryLazy",
    opts = {},
    config = function(_, opts)
      local wk = require("which-key")
      wk.setup(opts)
      wk.add({
        { "<leader>b", group = "buffers" },
        { "<leader>c", group = "code (lsp)" },
        { "<leader>d", group = "diff (CodeDiff)" },
        { "<leader>h", group = "git hunks (Gitsigns)" },
        { "<leader>f", group = "find (telescope)" },
        { "<leader>l", group = "diagnostics" },
        { "<leader>m", group = "review comments" },
      })
    end,
  },
  { "nvim-lualine/lualine.nvim" },     -- statusline
  { "nvim-tree/nvim-web-devicons" },   -- icons (auto used by many plugins)
  { "nvim-telescope/telescope.nvim",   -- fuzzy finder
    dependencies = { "nvim-lua/plenary.nvim" },
  },

  -- 4. UI behavior
  -- Smooth window scroll
  {
    "karb94/neoscroll.nvim",
    opts = {
      mappings = { "<C-u>", "<C-d>", "<C-b>", "<C-f>", "zz", "zt", "zb" },
      easing = "circular",
      duration_multiplier = 1.0,
    },
  },

  -- Cursor animation effect
  {
    "sphamba/smear-cursor.nvim",
    opts = {
      smear_between_neighbor_lines = true,
      smear_insert_mode = true,
      stiffness = 0.8,
      damping = 0.95,
      -- Mask the target cursor by drawing over it instead of blanking
      -- 'guicursor'; a smear that ends early then cannot leave the real cursor
      -- invisible.
      hide_target_hack = true,
    },
  },
  -- Terminal access
  {
    "akinsho/toggleterm.nvim",
    version = "*",
    config = function()
      require("toggleterm").setup({
	      shade_terminals = false,
        start_in_insert = true,
      })
    end
  },
  -- Buffer tabs
  {
    "akinsho/bufferline.nvim",
    version = "*",
    dependencies = "nvim-tree/nvim-web-devicons",
    config = function()
      require("bufferline").setup {}
    end
  },
  -- Mini files (lazy: loaded on first require, which the <leader>e map in
  -- lua/user/keymaps.lua triggers)
  {
    "echasnovski/mini.files",
    version = false,
    lazy = true,
    config = function()
      require("mini.files").setup()
    end
  },
  -- Add, delete, and replace surrounding quotes, brackets, and tags.
  {
    "nvim-mini/mini.surround",
    version = false,
    event = "VeryLazy",
    opts = {},
  },
  -- Git gutter markers and change previews while editing.
  {
    "lewis6991/gitsigns.nvim",
    event = { "BufReadPre", "BufNewFile" },
    opts = {
      signs = {
        add = { text = "┃" },
        change = { text = "┃" },
      },
      preview_config = { border = "rounded" },
      on_attach = function(bufnr)
        local gs = require("gitsigns")
        local function map(lhs, rhs, desc)
          vim.keymap.set("n", lhs, rhs, { buffer = bufnr, desc = desc })
        end
        map("]h", function() gs.nav_hunk("next") end, "Next Git hunk")
        map("[h", function() gs.nav_hunk("prev") end, "Previous Git hunk")
        map("<leader>hp", gs.preview_hunk, "Preview Git hunk")
        map("<leader>hb", function() gs.blame_line({ full = true }) end, "Blame current line")
        -- Diffing against the merge-base with the default branch makes hunks show
        -- everything the branch changes, matching what a PR shows.
        map("<leader>hB", function()
          if vim.g.gitsigns_review_base then
            vim.g.gitsigns_review_base = nil
            gs.change_base(nil, true)
            vim.notify("Gitsigns: hunks vs index")
            return
          end
          local dir = vim.fs.dirname(vim.api.nvim_buf_get_name(bufnr))
          local git = "git -C " .. vim.fn.shellescape(dir) .. " "
          local ref = vim.fn.systemlist(git .. "rev-parse --abbrev-ref origin/HEAD 2>/dev/null")[1]
          if vim.v.shell_error ~= 0 or not ref or ref == "" then
            ref = "main"
          end
          local base = vim.fn.systemlist(git .. "merge-base HEAD " .. vim.fn.shellescape(ref))[1]
          if vim.v.shell_error ~= 0 or not base then
            vim.notify("Gitsigns: no merge-base with " .. ref, vim.log.levels.WARN)
            return
          end
          vim.g.gitsigns_review_base = base
          gs.change_base(base, true)
          vim.notify("Gitsigns: hunks vs merge-base with " .. ref)
        end, "Toggle hunks vs PR base")
      end,
    },
  },
  -- CodeDiff: side-by-side code review (changelist sidebar + diff in main panel).
  -- Keymaps live in lua/user/keymaps.lua (<leader>d*). Lazy-loaded on its commands.
  {
    "esmuellert/codediff.nvim",
    cmd = "CodeDiff",
    opts = {
      diff = {
        layout = "side-by-side",
      },
      -- Changed text sits only slightly above its line color so comments stay legible on it.
      highlights = {
        char_brightness = 1.15,
      },
      keymaps = {
        view = {
          quit = { "q", "<leader>dc" },
          toggle_explorer = "<leader>dt",
          focus_explorer = "<leader>de",
        },
      },
    },
  },
})
