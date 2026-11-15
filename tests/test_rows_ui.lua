-- Tests for the row grid: `<CR>` on a table in the sidebar, rendered into the
-- content window.
--
-- A child Neovim throughout — buffers, extmarks and keymaps are real editor
-- state — with the transport seam `spacetime.lib.http` stubbed and *nothing*
-- else (tests/CLAUDE.md). Neither `lib.client` nor `lib.sql` is mocked, so the
-- 400-is-a-plain-text-SQL-error mapping, the envelope parser and the big-integer
-- path through `lib/json.lua` are all genuinely exercised.
--
-- The stub answers `/sql` from the `SQL` table, keyed by a fragment of the query
-- body, so a case says which table it is stubbing rather than which URL. With
-- `HOLD_SQL` set it parks the reply in `PENDING` instead of delivering it, which
-- is how two overlapping fetches are staged without a timer — and staging them
-- is the whole point: the sequence guard only matters when the *first* table's
-- response lands after the second's.
local child, new_set = require("tests.helpers.child")()
local expect = MiniTest.expect
local read = require("tests.helpers.fixtures").read

-- Two tables, no columns: the cases that are not about the schema still need a
-- table node to press `<CR>` on. The ones that are about it (primary keys)
-- install the live v10 fixture instead.
local MINI_SCHEMA = '{"typespace":{"types":[]},"tables":[{"name":"alpha"},{"name":"beta"}]}'

---One statement result with a single String column, as the server sends it.
---@param column string
---@param value string
---@return string
local function one_column(column, value)
	return ('[{"schema":{"elements":[{"name":{"some":"%s"},"algebraic_type":{"String":[]}}]},"rows":[["%s"]],"total_duration_micros":1}]'):format(
		column,
		value
	)
end

---A page of `n` single-column rows, each tagged so one page is telling from
---another. Paging tests need a *full* page, because `]p` stops at a page the
---server returned short.
---@param n integer
---@param tag string
---@return string
local function page_of(n, tag)
	local rows = {}
	for i = 1, n do
		rows[i] = ('["%s %d"]'):format(tag, i)
	end
	return ('[{"schema":{"elements":[{"name":{"some":"id"},"algebraic_type":{"String":[]}}]},"rows":[%s],"total_duration_micros":42}]'):format(
		table.concat(rows, ",")
	)
end

local T = new_set({
	pre_case = function(c)
		c.lua(
			[[
			local dir = vim.fn.tempname()
			vim.fn.mkdir(dir, 'p')
			vim.env.XDG_CONFIG_HOME = dir
			for _, name in ipairs({ 'HOST', 'PORT', 'SERVER', 'DATABASE', 'TOKEN' }) do
				vim.env['SPACETIMEDB_' .. name] = nil
			end

			require('spacetime').setup({ identity = 'c200aaaa' })

			B = require('spacetime.ui.buffer')
			S = require('spacetime.ui.sidebar')
			STATE = require('spacetime.state')

			NOTIFIED = {}
			vim.notify = function(msg) NOTIFIED[#NOTIFIED + 1] = msg end

			SCHEMA = ...
			SQL = {}
			PENDING = {}
			HOLD_SQL = false
			REQUESTS, QUERIES, KILLED = {}, {}, 0

			RESPONDER = function(url, body)
				if url:find('/v1/identity/', 1, true) then
					return { status = 200, body = '{"identities":[{"__identity__":"aa11"}]}' }
				end
				if url:find('/names', 1, true) then
					return { status = 200, body = '{"names":["spacegym"]}' }
				end
				if url:find('/schema?', 1, true) then
					return { status = 200, body = SCHEMA }
				end
				if url:find('/sql', 1, true) then
					for fragment, response in pairs(SQL) do
						if body:find(fragment, 1, true) then return response end
					end
					return { status = 404, body = 'no stub for ' .. tostring(body) }
				end
				return { status = 404, body = 'no such endpoint' }
			end

			package.loaded['spacetime.lib.http'] = {
				request = function(opts, on_done)
					REQUESTS[#REQUESTS + 1] = opts.url
					local is_sql = opts.url:find('/sql', 1, true) ~= nil
					if is_sql then QUERIES[#QUERIES + 1] = opts.body end

					local function reply()
						local response = RESPONDER(opts.url, opts.body)
						if response then
							on_done(nil, { status = response.status, headers = {}, body = response.body })
						end
					end

					if is_sql and HOLD_SQL then
						PENDING[#PENDING + 1] = reply
					else
						reply()
					end
					return { kill = function() KILLED = KILLED + 1 end }
				end,
				stream = function() error('the rows view must not stream') end,
			}
		]],
			{ MINI_SCHEMA }
		)
	end,
})

---Stub the SQL endpoint for every query containing `fragment`.
---@param fragment string e.g. `'"alpha"'`
---@param status integer
---@param body string
local function serve_sql(fragment, status, body)
	child.lua(
		[[
			local fragment, status, body = ...
			SQL[fragment] = { status = status, body = body }
		]],
		{ fragment, status, body }
	)
end

---@return string[]
local function content_lines()
	return child.lua_get([[vim.api.nvim_buf_get_lines(B.find('spacetime://content'), 0, -1, false)]])
end

---Every extmark in the content buffer as `{ line, col, hl_group }`.
---@return table[]
local function content_marks()
	return child.lua_get([[
		vim.tbl_map(function(mark)
			return { mark[2], mark[3], mark[4].hl_group }
		end, vim.api.nvim_buf_get_extmarks(B.find('spacetime://content'), B.namespace(), 0, -1, { details = true }))
	]])
end

---Open the browser, expand the one database, and put the cursor on `row`.
---@param row integer 1-based sidebar line: 2 is the first table.
local function expand_to(row)
	child.lua([[ vim.cmd('Spacetime') ]])
	child.type_keys("<CR>")
	child.lua([[ vim.api.nvim_win_set_cursor(0, { ..., 0 }) ]], { row })
end

--------------------------------------------------------------------------------
-- Rendering
--------------------------------------------------------------------------------

T["<CR> on a table renders its rows, aligned by display width"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)

	child.type_keys("<CR>")

	local lines = content_lines()
	-- The badge, a header, and the fixture's two rows.
	expect.equality(#lines, 4)
	expect.equality(lines[1], "2 rows · 167µs")
	expect.equality(lines[2]:find("security_id", 1, true), 1)
	-- The Option column renders through `lib/value`, quoted because it is nested.
	expect.equality(lines[3]:find('some("£")', 1, true) ~= nil, true)
	expect.equality(lines[4]:find('some("🎟")', 1, true) ~= nil, true)

	-- The real property: the `code` column starts at the same *display* column on
	-- every line of the grid. `£` is 1 column in 2 bytes and `🎟` is 2 columns in
	-- 4, so a byte-based layout would put these three starts two columns apart.
	local starts = child.lua_get([[
		(function()
			local out = {}
			local all = vim.api.nvim_buf_get_lines(B.find('spacetime://content'), 0, -1, false)
			for i = 2, #all do
				local line = all[i]
				local at = assert(line:find('code', 1, true) or line:find('some(', 1, true))
				out[i - 1] = vim.fn.strdisplaywidth(line:sub(1, at - 1))
			end
			return out
		end)()
	]])
	expect.equality(starts[1], starts[2])
	expect.equality(starts[2], starts[3])

	-- One statement, built by `lib/sql.select_all` and nothing else.
	expect.equality(child.lua_get([[QUERIES]]), {
		('SELECT * FROM "alpha" LIMIT %d'):format(child.lua_get([[require('spacetime.ui.rows').PAGE_SIZE]])),
	})
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

T["a table with no rows says so rather than showing a bare header"] = function()
	serve_sql('"alpha"', 200, '[{"schema":{"elements":[{"name":{"some":"id"},"algebraic_type":{"U8":[]}}]},"rows":[]}]')
	expand_to(2)

	child.type_keys("<CR>")

	expect.equality(content_lines(), { "0 rows · 0s", "id", "(no rows)" })
end

T["a big integer keeps the exact spelling lib/json gave it"] = function()
	serve_sql('"alpha"', 200, read("sql_bigint.json"))
	expand_to(2)

	child.type_keys("<CR>")

	local lines = content_lines()
	expect.equality(#lines, 3)
	-- The U256 arrives as hex and stays hex — the column's 40-column budget cuts
	-- it, so what is on screen is a prefix and an ellipsis, not a rounded value.
	expect.equality(lines[3]:find("0xc2005efe02e92547ddd4bd", 1, true), 1)
	expect.equality(lines[3]:find("…", 1, true) ~= nil, true)
	-- The U128 arrives as a bare number and `lib/json.lua` hands it back as 39
	-- exact digits, which fit. `vim.json.decode` would have made that
	-- `1.1858454210193e+38`, and the yank register would have been a lie.
	expect.equality(lines[3]:find("118584542101933595460429904643539362103", 1, true) ~= nil, true)
	expect.equality(lines[3]:find("e+", 1, true), nil)
end

--------------------------------------------------------------------------------
-- Writes and marks
--------------------------------------------------------------------------------

T["the whole grid is written in one nvim_buf_set_lines call"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	child.lua([[ HOLD_SQL = true ]])
	expand_to(2)
	child.type_keys("<CR>")
	expect.equality(content_lines(), { "loading…" })

	-- Count only the render of the response: the loading line was a write of its
	-- own, and is not what the budget is about.
	child.lua([[
		WRITES = 0
		local original = vim.api.nvim_buf_set_lines
		vim.api.nvim_buf_set_lines = function(...)
			WRITES = WRITES + 1
			return original(...)
		end
	]])
	child.lua([[ PENDING[1]() ]])

	expect.equality(child.lua_get([[WRITES]]), 1)
	expect.equality(#content_lines(), 4)
end

T["extmarks count features, not cells"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)

	child.type_keys("<CR>")

	-- Four columns over two rows is eight cells. What gets a mark is the badge and
	-- four headers, plus the one ellipsis where the long description was truncated
	-- — and nothing else, because an unclassified, untruncated cell needs no mark.
	local counted = {}
	for _, mark in ipairs(content_marks()) do
		counted[mark[3]] = (counted[mark[3]] or 0) + 1
	end
	expect.equality(counted, { SpacetimeHeader = 5, SpacetimeTruncated = 1 })
end

T["a NULL cell is marked, and so is a primary-key header"] = function()
	child.lua([[ SCHEMA = ... ]], { read("schema_v10.json") })
	serve_sql('"security"', 200, read("sql_rows.json"))
	-- The live fixture's tables sort with `security` eleventh, so it is line 12.
	expand_to(12)

	child.type_keys("<CR>")

	expect.equality(child.lua_get([[QUERIES[1] ]]):find('FROM "security"', 1, true) ~= nil, true)
	-- `security_id` is the table's primary key, and the header says so. The badge
	-- takes line 0, so the header is line 1.
	local marks = content_marks()
	expect.equality({ marks[2][1], marks[2][2], marks[2][3] }, { 1, 0, "SpacetimePrimaryKey" })

	-- And a `none` in the Option column is a NULL, marked as one.
	serve_sql(
		'"security"',
		200,
		table.concat({
			'[{"schema":{"elements":[',
			'{"name":{"some":"code"},"algebraic_type":{"Sum":{"variants":[',
			'{"name":{"some":"some"},"algebraic_type":{"String":[]}},',
			'{"name":{"some":"none"},"algebraic_type":{"Product":{"elements":[]}}}]}}}',
			']},"rows":[[[1,[]]]]}]',
		})
	)
	child.lua([[ STATE.cache_invalidate(STATE.key('rows', 'spacegym', 'security')) ]])
	child.type_keys("<CR>")

	expect.equality(content_lines(), { "1 row · 0s", "code", "none" })
	expect.equality(content_marks(), {
		{ 0, 0, "SpacetimeHeader" },
		{ 1, 0, "SpacetimeHeader" },
		{ 2, 0, "SpacetimeNull" },
	})
end

--------------------------------------------------------------------------------
-- Sorting
--------------------------------------------------------------------------------

-- Two columns whose value order and text order disagree: `9` renders as `"9"`,
-- which sorts *after* `"10"`.
local NUMERIC = table.concat({
	'[{"schema":{"elements":[',
	'{"name":{"some":"n"},"algebraic_type":{"U64":[]}},',
	'{"name":{"some":"label"},"algebraic_type":{"String":[]}}',
	']},"rows":[[9,"nine"],[10,"ten"],[1,"one"]]}]',
})

---Focus the content window, which is where the grid's keys are bound.
local function focus_content()
	child.lua([[ vim.api.nvim_set_current_win(B.window_showing(B.find('spacetime://content'))) ]])
end

---The trailing word of every data line: the `label` column, in display order.
---Lines 1 and 2 are the badge and the header.
---@return string[]
local function labels()
	local out = {}
	for i, line in ipairs(content_lines()) do
		if i > 2 then
			out[#out + 1] = line:match("%a+$")
		end
	end
	return out
end

---@return integer[] `{ line, col }`, 1-based line as Neovim reports it.
local function cursor()
	return child.lua_get([[vim.api.nvim_win_get_cursor(0)]])
end

T["s sorts by the raw value of the column under the cursor, and the cursor follows its row"] = function()
	serve_sql('"alpha"', 200, NUMERIC)
	expand_to(2)
	child.type_keys("<CR>")
	-- Data order to begin with.
	expect.equality(labels(), { "nine", "ten", "one" })

	focus_content()
	-- On the `10` row, in the numeric column: badge, header, then the three rows.
	child.lua([[ vim.api.nvim_win_set_cursor(0, { 4, 0 }) ]])
	child.type_keys("s")

	-- 9 before 10: sorting the display strings would have put `10` first.
	expect.equality(labels(), { "one", "nine", "ten" })
	-- And the cursor is on the row it was on — now the last one — not on line 4.
	expect.equality(cursor(), { 5, 0 })
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)

	-- The rows themselves were never touched: only the mapping was rebuilt.
	expect.equality(child.lua_get([[STATE.cache_get(STATE.key('rows', 'spacegym', 'alpha')).rows[1][2] ]]), "nine")
end

T["s again reverses the same column"] = function()
	serve_sql('"alpha"', 200, NUMERIC)
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()

	child.lua([[ vim.api.nvim_win_set_cursor(0, { 4, 0 }) ]]) -- the `10` row
	child.type_keys("s")
	expect.equality(cursor(), { 5, 0 })

	child.type_keys("s")
	expect.equality(labels(), { "ten", "nine", "one" })
	expect.equality(cursor(), { 3, 0 })

	-- A different column starts ascending again rather than inheriting the
	-- direction the last column was left in.
	child.lua([[
		local line = vim.api.nvim_buf_get_lines(0, 2, 3, false)[1]
		vim.api.nvim_win_set_cursor(0, { 3, assert(line:find('ten', 1, true)) - 1 })
	]])
	child.type_keys("s")
	expect.equality(labels(), { "nine", "one", "ten" })
end

T["the cursor keeps its column when its row moves"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()

	-- The `code` column, on the 🎟 row. `£` is 2 bytes and `🎟` is 4, so the
	-- column starts at a *different byte offset* on the two rows — which is the
	-- case a byte-preserving cursor restore would get wrong.
	child.lua([[
		local line = vim.api.nvim_buf_get_lines(0, 3, 4, false)[1]
		vim.api.nvim_win_set_cursor(0, { 4, assert(line:find('some(', 1, true)) - 1 })
	]])
	---The display column a byte offset sits at on `line` — the units the grid
	---aligns in, and the only ones in which "the same column" means anything.
	---@param line integer
	---@param col integer
	---@return integer
	local function display_column(line, col)
		return child.lua_get(
			[[(function(at, col)
				return vim.fn.strdisplaywidth(vim.api.nvim_buf_get_lines(0, at - 1, at, false)[1]:sub(1, col))
			end)(...)]],
			{ line, col }
		)
	end

	local before = cursor()
	local before_column = display_column(before[1], before[2])
	child.type_keys("s") -- ascending: "£" < "🎟" byte-wise, so nothing moves
	expect.equality(cursor(), before)

	child.type_keys("s") -- descending: the 🎟 row goes first
	expect.equality(content_lines()[3]:find("🎟", 1, true) ~= nil, true)
	local after = cursor()
	expect.equality(after[1], 3)
	-- Still on the first byte of that cell, at the offset *this* line puts it at.
	expect.equality(
		after[2],
		child.lua_get([[vim.api.nvim_buf_get_lines(0, 2, 3, false)[1]:find('some(', 1, true) - 1]])
	)
	-- And the same grid column, said in the units the grid aligns in.
	expect.equality(display_column(after[1], after[2]), before_column)
end

T["s on the header sorts without moving the cursor, and does nothing at all without a grid"] = function()
	serve_sql('"alpha"', 200, NUMERIC)
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()

	child.lua([[ vim.api.nvim_win_set_cursor(0, { 2, 0 }) ]])
	child.type_keys("s")
	expect.equality(labels(), { "one", "nine", "ten" })
	expect.equality(cursor(), { 2, 0 })

	-- An error is buffer text, not a grid: `s` must be a no-op on it rather than
	-- a raise under the cursor.
	child.lua([[ STATE.cache_invalidate(STATE.key('rows', 'spacegym', 'alpha')) ]])
	serve_sql('"alpha"', 400, "SqlError: Unknown table: alpha")
	child.lua([[ S.select() ]])
	expect.equality(content_lines(), { "error: SqlError: Unknown table: alpha" })

	focus_content()
	child.lua([[ expect.no_error(function() vim.cmd('normal s') end) ]])
	expect.equality(content_lines(), { "error: SqlError: Unknown table: alpha" })
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

--------------------------------------------------------------------------------
-- The badge
--------------------------------------------------------------------------------

T["the badge counts the rows and reports what the server said the query cost"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)

	child.type_keys("<CR>")

	-- Two rows, and the fixture's own `total_duration_micros` of 167, rendered by
	-- the same code a TimeDuration cell goes through.
	expect.equality(content_lines()[1], "2 rows · 167µs")
end

--------------------------------------------------------------------------------
-- Paging
--------------------------------------------------------------------------------

-- The stub matches a query by any fragment in `SQL`, so a paging case clears the
-- table between pages: `"alpha"` appears in every page's SQL and would otherwise
-- race the `OFFSET` fragments for the match.

T["]p asks for the next page over OFFSET, and [p comes back"] = function()
	serve_sql('"alpha"', 200, page_of(100, "one"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()

	child.lua([[ SQL = {} ]])
	serve_sql("OFFSET 100", 200, page_of(100, "two"))
	child.type_keys("]p")

	expect.equality(child.lua_get([[QUERIES[2] ]]), 'SELECT * FROM "alpha" LIMIT 100 OFFSET 100')
	expect.equality(content_lines()[1], "100 rows · offset 100 · 42µs")
	expect.equality(content_lines()[3], "two 1")

	child.lua([[ SQL = {} ]])
	serve_sql('"alpha"', 200, page_of(100, "one"))
	child.type_keys("[p")

	-- Back to page one, and `lib/sql` leaves `OFFSET 0` out rather than writing it.
	expect.equality(child.lua_get([[QUERIES[3] ]]), 'SELECT * FROM "alpha" LIMIT 100')
	expect.equality(content_lines()[1], "100 rows · 42µs")
	expect.equality(content_lines()[3], "one 1")
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

T["[p on the first page issues nothing, rather than a negative offset"] = function()
	serve_sql('"alpha"', 200, page_of(100, "one"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()

	child.type_keys("[p")

	expect.equality(#child.lua_get([[QUERIES]]), 1)
	expect.equality(content_lines()[1], "100 rows · 42µs")
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

T["]p stops at a page the server returned short"] = function()
	serve_sql('"alpha"', 200, page_of(3, "only"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()

	child.type_keys("]p")

	-- Three rows for a page of 100 is the end of the table: there is nothing to
	-- ask for, so nothing is asked.
	expect.equality(#child.lua_get([[QUERIES]]), 1)
	expect.equality(content_lines()[1], "3 rows · 42µs")
end

-- The sequence guard, driven through paging rather than through two tables: one
-- key, so `state.start` is what supersedes — which is exactly why the key has no
-- offset in it.
T["a held-down ]p leaves only the last page on screen"] = function()
	serve_sql('"alpha"', 200, page_of(100, "one"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()

	child.lua([[ SQL = {}; HOLD_SQL = true ]])
	serve_sql("OFFSET 100", 200, page_of(100, "two"))
	serve_sql("OFFSET 200", 200, page_of(100, "three"))

	child.type_keys("]p")
	child.type_keys("]p")

	expect.equality(child.lua_get([[#PENDING]]), 2)
	-- The second `]p` registered under the same key, so it killed the first.
	expect.equality(child.lua_get([[KILLED]]), 1)

	-- Page three answers first; page two's late response must be dropped.
	child.lua([[ PENDING[2]() ]])
	child.lua([[ PENDING[1]() ]])

	expect.equality(content_lines()[1], "100 rows · offset 200 · 42µs")
	expect.equality(content_lines()[3], "three 1")

	-- And the cache still holds page *one*: the cache key is the request key, so
	-- caching a later page under it would hand those rows to the next `<CR>`.
	expect.equality(child.lua_get([[STATE.cache_get(STATE.key('rows', 'spacegym', 'alpha')).rows[1][1] ]]), "one 1")
end

--------------------------------------------------------------------------------
-- Yanking and the row detail
--------------------------------------------------------------------------------

---Put the cursor on the fixture's second data row, at the `description` column.
---That description is 47 display columns, so the grid cut it to 40 with a `…`.
local function on_long_description()
	child.lua([[
		local line = vim.api.nvim_buf_get_lines(0, 3, 4, false)[1]
		vim.api.nvim_win_set_cursor(0, { 4, assert(line:find('Gym class', 1, true)) - 1 })
	]])
end

T["y yanks the cell's whole value, not the grid's truncation of it"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()
	on_long_description()

	child.type_keys("y")

	local yanked = child.lua_get([[vim.fn.getreg('"')]])
	expect.equality(yanked, "Gym class pass — 1 unit redeems 1 class booking")
	-- The whole point: what is on screen is *not* what went in the register.
	local shown = child.lua_get([[vim.api.nvim_buf_get_lines(0, 3, 4, false)[1] ]])
	expect.equality(shown:find(yanked, 1, true), nil)
	expect.equality(shown:find("…", 1, true) ~= nil, true)
end

T["y on the header or the badge yanks nothing and says so"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()

	child.lua([[ vim.fn.setreg('"', 'untouched') ]])
	child.lua([[ vim.api.nvim_win_set_cursor(0, { 1, 0 }) ]])
	child.type_keys("y")
	child.lua([[ vim.api.nvim_win_set_cursor(0, { 2, 0 }) ]])
	child.type_keys("y")

	expect.equality(child.lua_get([[vim.fn.getreg('"')]]), "untouched")
	expect.equality(#child.lua_get([[NOTIFIED]]), 2)
end

T["Y yanks the row as JSON, built from the values rather than the display text"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()

	child.lua([[ vim.api.nvim_win_set_cursor(0, { 3, 0 }) ]])
	child.type_keys("Y")

	-- Parsed back rather than string-compared: the assertion is that it is JSON,
	-- not that the encoder picked a particular key order.
	expect.equality(child.lua_get([[vim.json.decode(vim.fn.getreg('"'))]]), {
		security_id = "GBP",
		description = "British Pound Sterling",
		-- The Option arrives as `[variant, payload]` and is yanked as it arrived,
		-- not as the `some("£")` the grid shows.
		code = { 0, "£" },
		scale = 2,
	})
end

---The lines of the open float, or `{}` when there is none.
---@return string[]
local function float_lines()
	return child.lua_get([[
		(function()
			for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
				if vim.api.nvim_win_get_config(winid).relative ~= '' then
					return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(winid), 0, -1, false)
				end
			end
			return {}
		end)()
	]])
end

---How many floats are open.
---@return integer
local function float_count()
	return child.lua_get([[
		#vim.tbl_filter(function(winid)
			return vim.api.nvim_win_get_config(winid).relative ~= ''
		end, vim.api.nvim_tabpage_list_wins(0))
	]])
end

T["<CR> floats the whole row, every column untruncated, and <CR> again closes it"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()
	on_long_description()

	child.type_keys("<CR>")

	local shown = float_lines()
	-- One line per column of the row, `name: value`, the names right-aligned so
	-- the colons line up.
	expect.equality(#shown, 4)
	expect.equality(shown[1]:match("^%s*security_id: PASS$") ~= nil, true)
	expect.equality(
		shown[2]:find("description: Gym class pass — 1 unit redeems 1 class booking", 1, true) ~= nil,
		true
	)
	expect.equality(shown[2]:find("…", 1, true), nil)
	local colons = {}
	for i, line in ipairs(shown) do
		colons[i] = line:find(":", 1, true)
	end
	expect.equality(colons, { colons[1], colons[1], colons[1], colons[1] })

	child.type_keys("<CR>")
	expect.equality(float_count(), 0)
end

T["a long value wraps under its own value column, whatever the user's showbreak"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()
	on_long_description()
	-- Narrow enough that the description line cannot fit the float, and a
	-- showbreak that would otherwise sit at the start of every continuation.
	child.o.columns = 44
	child.o.showbreak = ">>"

	child.type_keys("<CR>")

	-- The float's screen rows, read as the user sees them.
	local rows = child.lua_get([[
		(function()
			vim.cmd('redraw')
			local pos = vim.api.nvim_win_get_position(0)
			local width = vim.api.nvim_win_get_width(0)
			local out = {}
			for r = 1, vim.api.nvim_win_get_height(0) do
				local chars = {}
				for c = 1, width do
					-- `+ 1` past the border: the position is the frame's, not the text's.
					chars[c] = vim.fn.screenstring(pos[1] + r + 1, pos[2] + c + 1)
				end
				out[r] = table.concat(chars)
			end
			return out
		end)()
	]])

	-- Row 1 is security_id; row 2 starts the description, rows after it continue it.
	local value_col = rows[2]:find("Gym", 1, true)
	expect.equality(rows[2]:find("description: Gym", 1, true) ~= nil, true)
	expect.equality(rows[3]:find("%S"), value_col)
	expect.equality(rows[3]:find(">>", 1, true), nil)
	-- And the float grew to fit the wrapped rows: the last column is on screen.
	expect.equality(rows[#rows]:find("scale: 0", 1, true) ~= nil, true)
end

T["y in the float yanks the row as indented JSON, to the clipboard unless a register is named"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()
	on_long_description()
	-- Recorded rather than written: a real `+` would be the clipboard of whoever
	-- runs the suite.
	child.lua([[
		YANKED = {}
		vim.fn.setreg = function(register, text) YANKED[#YANKED + 1] = { register, text } end
	]])

	child.type_keys("<CR>", "y")
	child.type_keys('"ay')

	local yanked = child.lua_get([[YANKED]])
	expect.equality(#yanked, 2)
	expect.equality(yanked[1][1], "+")
	expect.equality(yanked[2][1], "a")
	expect.equality(yanked[1][2], yanked[2][2])
	-- Columns in grid order, one per line, raw values rather than display text.
	expect.equality(
		yanked[1][2],
		table.concat({
			"{",
			'  "security_id": "PASS",',
			'  "description": "Gym class pass — 1 unit redeems 1 class booking",',
			'  "code": [',
			"    0,",
			'    "🎟"',
			"  ],",
			'  "scale": 0',
			"}",
		}, "\n")
	)
	-- Yanking leaves the float open.
	expect.equality(float_count(), 1)
end

T["K is the same toggle, and q or <Esc> close the float rather than the layout"] = function()
	serve_sql('"alpha"', 200, read("sql_rows.json"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()
	child.lua([[ vim.api.nvim_win_set_cursor(0, { 3, 0 }) ]])

	for _, close in ipairs({ "q", "<Esc>", "K" }) do
		child.type_keys("K")
		expect.equality(float_count(), 1)
		-- A float is a window too: close it rather than quitting, which would take
		-- the child with it.
		child.type_keys(close)
		expect.equality(float_count(), 0)
		expect.equality(
			child.lua_get([[vim.api.nvim_buf_get_name(0)]]):find("spacetime://content", 1, true) ~= nil,
			true
		)
	end
end

T["j and k in the float step through the rows in display order, and the grid cursor follows"] = function()
	serve_sql('"alpha"', 200, NUMERIC)
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()
	-- Sorted, so display order differs from data order: 1, 9, 10.
	child.lua([[ vim.api.nvim_win_set_cursor(0, { 3, 0 }) ]])
	child.type_keys("s")
	expect.equality(labels(), { "one", "nine", "ten" })
	child.lua([[ vim.api.nvim_win_set_cursor(0, { 3, 0 }) ]])

	child.type_keys("<CR>")
	expect.equality(float_lines(), { "    n: 1", "label: one" })

	child.type_keys("j")
	expect.equality(float_lines(), { "    n: 9", "label: nine" })
	child.type_keys("j")
	expect.equality(float_lines(), { "    n: 10", "label: ten" })
	-- The last row stops rather than wrapping.
	child.type_keys("j")
	expect.equality(float_lines(), { "    n: 10", "label: ten" })
	child.type_keys("k")
	expect.equality(float_lines(), { "    n: 9", "label: nine" })

	-- The float's title says where it is.
	local title = child.lua_get([[vim.api.nvim_win_get_config(0).title]])
	expect.equality(vim.inspect(title):find("row 2 of 3", 1, true) ~= nil, true)

	-- Closing it leaves the grid cursor on the row last shown.
	child.type_keys("<CR>")
	expect.equality(float_count(), 0)
	expect.equality(cursor()[1], 4)
end

T["j in a float whose grid has been refreshed closes it rather than reading stale rows"] = function()
	serve_sql('"alpha"', 200, NUMERIC)
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()
	child.lua([[ vim.api.nvim_win_set_cursor(0, { 3, 0 }) ]])
	child.type_keys("<CR>")
	expect.equality(float_count(), 1)

	-- From outside the float, as a refresh in another window would: same view,
	-- new rows.
	child.lua([[ require('spacetime.ui.rows').refresh() ]])
	child.type_keys("j")
	expect.equality(float_count(), 0)
end

--------------------------------------------------------------------------------
-- :SpacetimeRows
--------------------------------------------------------------------------------

T[":SpacetimeRows opens the browser on the table it names"] = function()
	serve_sql('"alpha"', 200, one_column("alpha_id", "from alpha"))

	child.lua([[ vim.cmd('SpacetimeRows spacegym.alpha') ]])

	expect.equality(content_lines(), { "1 row · 1µs", "alpha_id", "from alpha" })
	expect.equality(child.lua_get([[QUERIES]]), { 'SELECT * FROM "alpha" LIMIT 100' })
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

T[":SpacetimeRows on a bare name with no project database says which to write"] = function()
	child.lua([[ vim.cmd('SpacetimeRows alpha') ]])

	expect.equality(#child.lua_get([[QUERIES]]), 0)
	local notified = child.lua_get([[NOTIFIED]])
	expect.equality(#notified, 1)
	expect.equality(notified[1]:find("db.alpha", 1, true) ~= nil, true)
end

T[":SpacetimeRows reads a bare namespace.table as the configured database's submodule table"] = function()
	serve_sql('"issues.label"', 200, one_column("id", "from issues.label"))
	child.lua([[
		vim.env.SPACETIMEDB_DATABASE = 'crew'
		local fixture = require('tests.helpers.fixtures').read('schema_v10_submodules.json')
		local parsed = require('spacetime.lib.schema').parse(require('spacetime.lib.json').decode(fixture))
		STATE.cache_set(STATE.key('schema', 'crew'), parsed)
		vim.cmd('SpacetimeRows issues.label')
	]])

	expect.equality(child.lua_get([[QUERIES]]), { 'SELECT * FROM "issues.label" LIMIT 100' })
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)

	-- Qualified with the database, there is nothing to guess: the same table, so
	-- the same cached rows, and no second query.
	child.lua([[ STATE.cache_invalidate(STATE.key('schema', 'crew')); vim.cmd('SpacetimeRows crew.issues.label') ]])
	expect.equality(content_lines(), { "1 row · 1µs", "id", "from issues.label" })
	expect.equality(#child.lua_get([[QUERIES]]), 1)
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

--------------------------------------------------------------------------------
-- Errors
--------------------------------------------------------------------------------

T["a SQL error renders its plain text in the buffer, and nothing raises"] = function()
	-- A SQL failure is an HTTP 400 whose body is plain text, not JSON.
	serve_sql('"alpha"', 400, "SqlError: Unknown table: alpha\n  at line 1")
	expand_to(2)

	child.lua([[ expect.no_error(function() S.select() end) ]])

	expect.equality(content_lines(), { "error: SqlError: Unknown table: alpha", "  at line 1" })
	expect.equality(content_marks()[1][3], "SpacetimeError")
	-- No notification, no `E`-code, no traceback: the message is the whole report.
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
	expect.equality(child.lua_get([[STATE.cache_get(STATE.key('rows', 'spacegym', 'alpha')) == nil]]), true)
end

T["a malformed row renders as text rather than a stack trace"] = function()
	-- Two columns, one cell: `ui/grid.lua` treats a ragged row as fatal, and this
	-- module is what stops that reaching the user.
	serve_sql(
		'"alpha"',
		200,
		'[{"schema":{"elements":[{"name":{"some":"a"}},{"name":{"some":"b"}}]},"rows":[["only one"]]}]'
	)
	expand_to(2)

	child.lua([[ expect.no_error(function() S.select() end) ]])

	local lines = content_lines()
	expect.equality(#lines, 1)
	expect.equality(lines[1]:find("error: ", 1, true), 1)
	expect.equality(lines[1]:find("stack traceback"), nil)
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

--------------------------------------------------------------------------------
-- Cancellation
--------------------------------------------------------------------------------

-- The issue's "done when", and the reason the sequence guard exists at all: two
-- tables are two keys, so nothing about `state.start` protects the second table
-- from the first table's response. `ui/rows.lua` cancels the table it switches
-- away from, which burns that key's token.
T["switching tables quickly leaves the second table's rows on screen"] = function()
	serve_sql('"alpha"', 200, one_column("alpha_id", "from alpha"))
	serve_sql('"beta"', 200, one_column("beta_id", "from beta"))
	child.lua([[ HOLD_SQL = true ]])

	expand_to(2)
	child.type_keys("<CR>") -- alpha, held
	child.type_keys("j", "<CR>") -- beta, held

	expect.equality(child.lua_get([[#PENDING]]), 2)
	-- Switching killed alpha's handle. `kill` is asynchronous, though, so the
	-- response may still arrive — which is what the rest of this case stages.
	expect.equality(child.lua_get([[KILLED]]), 1)

	-- Beta answers first, alpha's late response lands afterwards.
	child.lua([[ PENDING[2]() ]])
	child.lua([[ PENDING[1]() ]])

	expect.equality(content_lines(), { "1 row · 1µs", "beta_id", "from beta" })
	-- Dropped entirely: not painted, and not cached either.
	expect.equality(child.lua_get([[STATE.cache_get(STATE.key('rows', 'spacegym', 'alpha')) == nil]]), true)
	expect.equality(child.lua_get([[STATE.cache_get(STATE.key('rows', 'spacegym', 'beta')) ~= nil]]), true)
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

T["reopening a table serves it from the session cache"] = function()
	serve_sql('"alpha"', 200, one_column("alpha_id", "from alpha"))
	expand_to(2)

	child.type_keys("<CR>")
	child.type_keys("j", "<CR>") -- beta: no stub, so it 404s
	child.type_keys("k", "<CR>") -- back to alpha

	expect.equality(content_lines(), { "1 row · 1µs", "alpha_id", "from alpha" })
	-- Two statements for three openings: alpha's second render came from the cache.
	expect.equality(#child.lua_get([[QUERIES]]), 2)
end

T["closing the browser cancels a fetch that is still in flight"] = function()
	serve_sql('"alpha"', 200, one_column("alpha_id", "from alpha"))
	child.lua([[ HOLD_SQL = true ]])
	expand_to(2)

	child.type_keys("<CR>")
	expect.equality(child.lua_get([[vim.tbl_count(STATE.data.inflight)]]), 1)

	child.type_keys("q")

	expect.equality(child.lua_get([[vim.tbl_count(STATE.data.inflight)]]), 0)
	expect.equality(child.lua_get([[KILLED]]), 1)
	-- The response still arrives; it must not repaint a buffer nobody is looking
	-- at, and it must not raise on the way.
	child.lua([[ expect.no_error(function() PENDING[1]() end) ]])
	expect.equality(content_lines(), { "loading…" })
end

-- The sidebar and the content window are one thing, so `q` in the grid does what
-- `q` in the sidebar does. Mirrors the sidebar case in `tests/test_tree_ui.lua`.
T["q from the content window closes the whole layout too"] = function()
	serve_sql('"alpha"', 200, one_column("alpha_id", "from alpha"))
	child.lua([[ HOLD_SQL = true ]])
	expand_to(2)

	child.type_keys("<CR>")
	focus_content()
	expect.equality(child.lua_get([[vim.tbl_count(STATE.data.inflight)]]), 1)

	child.type_keys("q")

	expect.equality(child.lua_get([[S.is_open()]]), false)
	expect.equality(child.lua_get([[vim.tbl_count(STATE.data.inflight)]]), 0)
	-- Neither of our buffers is on screen any more...
	local shown = child.lua_get([[
		vim.tbl_map(function(winid)
			return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(winid))
		end, vim.api.nvim_tabpage_list_wins(0))
	]])
	for _, name in ipairs(shown) do
		expect.no_equality(name:find("spacetime://", 1, true), 1)
	end
	-- ...and the child is still alive, one window showing what the layout displaced.
	expect.equality(#shown, 1)
end

-- The other shared key, and the reason it is worth a case here rather than only
-- in `tests/test_buffer.lua`: the grid rebinds the shared content buffer on every
-- render, so `<Tab>` has to survive that rebind rather than only the layout.
T["<Tab> from the grid moves back to the sidebar"] = function()
	serve_sql('"alpha"', 200, one_column("alpha_id", "from alpha"))
	expand_to(2)

	child.type_keys("<CR>")
	focus_content()

	child.type_keys("<Tab>")
	expect.equality(child.lua_get([[vim.api.nvim_buf_get_name(0)]]), "spacetime://sidebar")
end

--------------------------------------------------------------------------------
-- Refreshing
--------------------------------------------------------------------------------

-- The session cache has no expiry, so `r` is the only way rows on screen ever
-- become the rows on the server. Both halves of the layout bind it, and both
-- have to refetch the grid — the tree alone is the half the user was not looking
-- at.

T["r in the grid refetches the page and repaints it"] = function()
	serve_sql('"alpha"', 200, one_column("alpha_id", "before"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()
	expect.equality(content_lines()[3], "before")

	-- The server has moved on. Without the invalidation the cache would answer
	-- this refetch with the rows it is meant to replace.
	child.lua([[ SQL = {} ]])
	serve_sql('"alpha"', 200, one_column("alpha_id", "after"))
	child.type_keys("r")

	expect.equality(content_lines()[3], "after")
	expect.equality(child.lua_get([[QUERIES[2] ]]), 'SELECT * FROM "alpha" LIMIT 100')
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

T["r keeps the page the grid was on"] = function()
	serve_sql('"alpha"', 200, page_of(100, "one"))
	expand_to(2)
	child.type_keys("<CR>")
	focus_content()

	child.lua([[ SQL = {} ]])
	serve_sql("OFFSET 100", 200, page_of(100, "two"))
	child.type_keys("]p")
	expect.equality(content_lines()[3], "two 1")

	-- Page two is where the user is, so page two is what is re-asked for: an `r`
	-- that dropped them back to the top would lose their place in the table.
	child.lua([[ SQL = {} ]])
	serve_sql("OFFSET 100", 200, page_of(100, "later"))
	child.type_keys("r")

	expect.equality(child.lua_get([[QUERIES[3] ]]), 'SELECT * FROM "alpha" LIMIT 100 OFFSET 100')
	expect.equality(content_lines()[1], "100 rows · offset 100 · 42µs")
	expect.equality(content_lines()[3], "later 1")
end

T["r in the sidebar refreshes the grid as well as the tree"] = function()
	serve_sql('"alpha"', 200, one_column("alpha_id", "before"))
	expand_to(2)
	child.type_keys("<CR>")
	-- The cursor stays in the sidebar: same key, same two refetches.
	expect.equality(child.lua_get([[vim.api.nvim_buf_get_name(0)]]), "spacetime://sidebar")

	child.lua([[ SQL = {} ]])
	serve_sql('"alpha"', 200, one_column("alpha_id", "after"))
	child.type_keys("r")

	expect.equality(content_lines()[3], "after")
	-- And the tree really was refetched too, rather than only the grid.
	expect.equality(
		child.lua_get([[#vim.tbl_filter(function(url) return url:find('/names', 1, true) ~= nil end, REQUESTS)]]),
		2
	)
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

T["r before anything has been opened refreshes the tree and says nothing"] = function()
	expand_to(2)
	local before = child.lua_get([[#REQUESTS]])

	-- The content window is still on the placeholder, so there is no data view to
	-- refresh and `r` is the tree's alone.
	expect.no_error(function()
		child.type_keys("r")
	end)

	expect.equality(content_lines(), child.lua_get([[require('spacetime.ui.sidebar').PLACEHOLDER]]))
	expect.equality(child.lua_get([[#REQUESTS]]) > before, true)
	expect.equality(#child.lua_get([[NOTIFIED]]), 0)
end

return T
