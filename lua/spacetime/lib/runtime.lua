-- The host services `lib/` needs but cannot provide in plain Lua.
--
-- Everything else under `lib/` is ordinary LuaJIT. Five things are not: running
-- a process asynchronously, getting a callback back onto the host's main loop,
-- decoding and encoding JSON, and the sentinel that decoder uses for JSON
-- `null`. Neovim supplies all five (`vim.system`, `vim.schedule_wrap`,
-- `vim.json`, `vim.NIL`); another host — plain LuaJIT over `luv`, OpenResty —
-- would supply its own.
--
-- So `lib/` never names `vim`. It asks this module, and whoever embeds the
-- library installs an implementation first. For the plugin that is
-- `spacetime.runtime`, installed by `plugin/spacetime.lua` (and by
-- `scripts/minimal_init.lua` for the test suite, which runs with `--noplugin`).
--
-- Reads go through `get()` at call time, never at module load, so a `lib/`
-- module can be required before the runtime is installed — only *using* it
-- needs one. A missing runtime is a programming error, not a user-facing
-- condition, so it raises with a message that says how to fix it.

local M = {}

---What `spawn` hands back: a process that can be signalled.
---@class spacetime.RuntimeProcess
---@field kill fun(self: spacetime.RuntimeProcess, signal: string)

---How a spawned process finished.
---@class spacetime.RuntimeCompleted
---@field code integer Process exit status, or the signal number when killed.
---@field signal? integer
---@field stdout? string Captured output, when no `stdout` callback was given.
---@field stderr? string

---The services a host provides.
---
---`spawn` has `vim.system`'s contract: `opts.stdin` is a string written then
---closed; `opts.stdout`, when given, is called as `(err, chunk)` per chunk and
---with `chunk == nil` at EOF, in whatever context the host delivers I/O in;
---`on_exit` likewise. `schedule_wrap` returns a function that runs its argument
---later, on the host's main loop, which is the context every `lib/` callback
---promises its caller.
---@class spacetime.Runtime
---@field spawn fun(cmd: string[], opts: table, on_exit: fun(out: spacetime.RuntimeCompleted)): spacetime.RuntimeProcess
---@field schedule_wrap fun(fn: function): function
---@field json_decode fun(text: string): any Raises on malformed input.
---@field json_encode fun(value: any): string
---@field null any What `json_decode` yields for JSON `null`; never `nil`.

local FIELDS = { "spawn", "schedule_wrap", "json_decode", "json_encode" }

---@type spacetime.Runtime|nil
local installed = nil

---Install the host's implementation. Idempotent: a second install replaces the
---first, which is what a test wanting a fake runtime does.
---@param runtime spacetime.Runtime
function M.install(runtime)
	if type(runtime) ~= "table" then
		error("spacetime.lib.runtime: install needs a table", 2)
	end
	for _, field in ipairs(FIELDS) do
		if type(runtime[field]) ~= "function" then
			error(("spacetime.lib.runtime: runtime.%s must be a function"):format(field), 2)
		end
	end
	if runtime.null == nil then
		-- `nil` cannot be the null sentinel: a positional row array would lose
		-- its length, which is the whole reason the sentinel exists.
		error("spacetime.lib.runtime: runtime.null must not be nil", 2)
	end
	installed = runtime
end

---The installed runtime.
---@return spacetime.Runtime
function M.get()
	if not installed then
		error("spacetime.lib.runtime: no runtime installed; in Neovim, require('spacetime.runtime').install() first", 2)
	end
	return installed
end

---Whether a runtime has been installed.
---@return boolean
function M.is_installed()
	return installed ~= nil
end

return M
