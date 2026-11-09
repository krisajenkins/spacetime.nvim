-- Prove lua/spacetime/lib/ runs outside Neovim.
--
--     luajit scripts/check-lib.lua lua/spacetime/lib/*.lua
--
-- `make check-lib` runs this. The test suite cannot make the point, because it
-- runs inside Neovim, where every `vim.*` exists whether lib/ should use it or
-- not. luacheck catches a `vim` written in lib/ source; this catches what
-- luacheck cannot: a dependency on Neovim at load time, and any read of an
-- undefined global on the paths exercised below — `_G` is made strict before
-- anything is required.
--
-- No runtime is installed, so what is exercised is the pure part of lib/:
-- everything that answers without a process, a scheduler or a JSON codec.
-- Assertions are plain `assert`s — no test framework is available here, and
-- the point is that none is needed.

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

-- Strict globals: reading one that does not exist is an error, not `nil`.
setmetatable(_G, {
	__index = function(_, name)
		error(("undefined global %q"):format(tostring(name)), 2)
	end,
	__newindex = function(_, name)
		error(("assignment to undefined global %q"):format(tostring(name)), 2)
	end,
})

local failures = 0

---@param label string
---@param fn function
local function check(label, fn)
	local ok, err = pcall(fn)
	if ok then
		io.write("ok    ", label, "\n")
	else
		failures = failures + 1
		io.write("FAIL  ", label, ": ", tostring(err), "\n")
	end
end

-- Every module named on the command line must load.
for _, path in ipairs(arg) do
	local name = path:match("^lua/(.+)%.lua$")
	assert(name, "expected a path under lua/: " .. path)
	name = name:gsub("/", ".")
	check("require " .. name, function()
		require(name)
	end)
end
if #arg == 0 then
	io.write("FAIL  no modules given\n")
	os.exit(1)
end

-- And the pure paths must run.
check("blake3 hashes", function()
	local blake3 = require("spacetime.lib.blake3")
	assert(blake3.hex("") == "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262")
end)

check("identity derives the TUI's golden vector", function()
	local identity = require("spacetime.lib.identity")
	assert(
		identity.from_claims("https://auth.spacetimedb.com", "test-subject-0001")
			== "c2005855e0ffa65fe854d934cff22cd1c9c60c2070d562b65f07f2c5f20dd8c1"
	)
	assert(identity.base64url_decode("-_8") == string.char(0xfb, 0xff))
	assert(identity.base64url_decode("QR==") == nil)
end)

check("bsatn decodes a u64 beyond 2^53 exactly", function()
	local bsatn = require("spacetime.lib.bsatn")
	assert(bsatn.decode("ffffffffffffffff", { U64 = {} }, {}) == "18446744073709551615")
end)

check("sql builds a SELECT", function()
	local sql = require("spacetime.lib.sql")
	assert(sql.select_all("user", 10, 20) == 'SELECT * FROM "user" LIMIT 10 OFFSET 20')
end)

check("clitoml parses a server list", function()
	local clitoml = require("spacetime.lib.clitoml")
	local cfg = clitoml.parse('default_server = "local"\n')
	assert(cfg and cfg.default_server == "local")
end)

check("json quotes big integers", function()
	local json = require("spacetime.lib.json")
	assert(json.quote_big_integers("[12345678901234567]") == '["12345678901234567"]')
end)

check("http builds argv with the token off it", function()
	local http = require("spacetime.lib.http")
	local cmd = http.build({ url = "http://127.0.0.1:3000/v1/ping", token = "SECRET" })
	assert(not table.concat(cmd.argv, " "):find("SECRET", 1, true))
	assert(cmd.stdin:find("SECRET", 1, true))
	local head = http.parse_head("HTTP/1.1 200 OK\r\nX-A: b\r\n\r\nbody")
	assert(head and head.status == 200 and head.rest == "body")
end)

check("logs orders levels", function()
	local logs = require("spacetime.lib.logs")
	assert(logs.at_least("Error", "Info"))
end)

check("using the runtime before install raises a helpful error", function()
	local ok, err = pcall(require("spacetime.lib.json").decode, "[]")
	assert(not ok and tostring(err):find("no runtime installed", 1, true), tostring(err))
end)

if failures > 0 then
	io.write(("\n%d check(s) failed\n"):format(failures))
	os.exit(1)
end
io.write("\nlib/ runs under plain LuaJIT\n")
