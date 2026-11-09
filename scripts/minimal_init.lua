-- Add current directory to 'runtimepath' to be able to use 'lua' files
vim.cmd([[let &rtp.=','.getcwd()]])

-- Tests run with `--noplugin`, so `plugin/spacetime.lua` never installs the
-- runtime `lib/` reaches Neovim through. Do it here instead.
require("spacetime.runtime").install()

-- Set up 'mini.test' only when calling headless Neovim (like with `make test`)
if #vim.api.nvim_list_uis() == 0 then
	-- Add 'mini.nvim' to 'runtimepath' to be able to use 'mini.test'
	-- Assumed that 'mini.nvim' is stored in 'deps/mini.nvim'
	vim.cmd("set rtp+=deps/mini.nvim")

	-- Set up 'mini.test' with proper output configuration
	require("mini.test").setup()
end
