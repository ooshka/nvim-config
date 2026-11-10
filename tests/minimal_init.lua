-- Loads only this config's lua/ and plenary, for running specs headless.
local config = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local plenary = vim.env.PLENARY_DIR or (vim.fn.stdpath("data") .. "/lazy/plenary.nvim")
vim.opt.rtp:prepend(config)
vim.opt.rtp:prepend(plenary)
vim.opt.swapfile = false
vim.cmd("runtime plugin/plenary.vim")
-- Specs never start a real agent; those that need one point this at a fake.
vim.env.REVAI_CLAUDE = "false"
-- Specs never reach a real Bitbucket server: without a URL, sync skips the
-- remote, and a global revai.bitbucketUrl is hidden by an empty global config.
vim.env.BITBUCKET_URL = nil
vim.env.BITBUCKET_READ_TOKEN = nil
vim.env.GIT_CONFIG_GLOBAL = "/dev/null"
