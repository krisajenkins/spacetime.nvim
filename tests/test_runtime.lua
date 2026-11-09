-- Tests for the injected host runtime `lib/` reaches Neovim through.
--
-- No child Neovim. `scripts/minimal_init.lua` installs the Neovim runtime for
-- the whole suite, so every case that swaps in a fake restores it afterwards.
local runtime = require("spacetime.lib.runtime")
local expect = MiniTest.expect

local T = MiniTest.new_set({
	hooks = {
		post_case = function()
			require("spacetime.runtime").install()
		end,
	},
})

---A minimal valid runtime, with `overrides` merged over it.
---@param overrides? table
---@return table
local function fake(overrides)
	local rt = {
		spawn = function() end,
		schedule_wrap = function(fn)
			return fn
		end,
		json_decode = function()
			return {}
		end,
		json_encode = function()
			return "[]"
		end,
		null = "NULL",
	}
	for k, v in pairs(overrides or {}) do
		rt[k] = v
	end
	return rt
end

T["the test suite runs with Neovim's runtime installed"] = function()
	expect.equality(runtime.is_installed(), true)
	expect.equality(runtime.get().null, vim.NIL)
	expect.equality(runtime.get().spawn, vim.system)
end

T["install() rejects a runtime missing a service"] = function()
	for _, field in ipairs({ "spawn", "schedule_wrap", "json_decode", "json_encode" }) do
		expect.error(function()
			runtime.install(fake({ [field] = false }))
		end, "runtime%." .. field .. " must be a function")
	end
	-- `fake({ null = nil })` would be a no-op override, so clear it by hand.
	local no_null = fake()
	no_null.null = nil
	expect.error(function()
		runtime.install(no_null)
	end, "runtime%.null must not be nil")
	expect.error(function()
		runtime.install("not a table")
	end)
end

T["json.is_null() follows whatever sentinel is installed"] = function()
	local json = require("spacetime.lib.json")
	expect.equality(json.is_null(vim.NIL), true)
	expect.equality(json.is_null(nil), true)
	expect.equality(json.is_null(false), false)

	runtime.install(fake())
	expect.equality(json.is_null("NULL"), true)
	expect.equality(json.is_null(vim.NIL), false)
end

T["json.decode() and json.encode() go through the installed runtime"] = function()
	local json = require("spacetime.lib.json")
	runtime.install(fake({
		json_decode = function(text)
			return { seen = text }
		end,
		json_encode = function()
			return "ENCODED"
		end,
	}))
	-- The big-integer pre-pass still runs before the runtime's decoder.
	expect.equality(json.decode("[12345678901234567]"), { seen = '["12345678901234567"]' })
	expect.equality(json.encode({ 1 }), "ENCODED")
end

return T
