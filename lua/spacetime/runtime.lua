-- The Neovim implementation of `spacetime.lib.runtime`.
--
-- `lib/` is written against an injected runtime so it never names `vim`; this
-- is where the plugin hands it Neovim's own services. It sits directly under
-- `lua/spacetime/`, beside `config.lua` and `state.lua`, because it needs the
-- editor but is not a view.

local M = {}

---Install Neovim's services as the library runtime. Idempotent.
function M.install()
	require("spacetime.lib.runtime").install({
		spawn = vim.system,
		schedule_wrap = vim.schedule_wrap,
		json_decode = vim.json.decode,
		json_encode = vim.json.encode,
		null = vim.NIL,
	})
end

return M
