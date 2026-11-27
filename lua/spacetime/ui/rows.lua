-- The row grid: what `<CR>` on a table (or a view) in the sidebar produces.
--
-- One pipeline, and every stage of it already exists: `lib/sql.select_all`
-- builds the statement, `lib/client:sql` puts it on the wire, `lib/sql.parse`
-- flattens the envelope into columns and positional rows, `lib/value.format`
-- turns each cell into display text plus a highlight class, `ui/grid.layout`
-- lays those out into lines and byte-offset spans, and this module is the part
-- that owns the buffer. It lives under `ui/` and may therefore touch `vim.api`;
-- everything it calls under `lib/` may not.
--
-- Five things this file exists to get right:
--
-- 1. **One `nvim_buf_set_lines` for the whole grid.** The lines are assembled in
--    full — grid, `(no rows)` marker, error text, all of it — and written once.
--    Extmarks are then set only for the features `ui/grid.lua` reported a span
--    for: headers, primary keys, NULLs, the special newtypes and truncation
--    ellipses. That is a few hundred marks on a real table rather than one per
--    cell, which is the difference between a grid that renders and one that
--    stalls the editor.
-- 2. **Switching tables cancels the table you switched away from.** The sequence
--    guard is per key, and two tables are two keys, so `state.start` on the
--    second one would *not* touch the first: table A's in-flight fetch is
--    cancelled explicitly in `open`, which kills its handle and burns its token,
--    and A's response — already on the wire, possibly already queued inside
--    `vim.schedule` — is then dropped by `state.finish` instead of being painted
--    over B's rows (ROADMAP.md, risk 3).
-- 3. **Errors are buffer text.** A SQL error is an HTTP 400 whose body is
--    *plain text* (ROADMAP.md, verified fact 6); `lib/client.classify` passes it
--    through verbatim as `kind = "query"`, and it is rendered as-is. Nothing here
--    raises at the user: even a malformed response — a ragged row, which
--    `ui/grid.lua` deliberately treats as fatal — is caught and rendered as a
--    line of text rather than a stack trace under the cursor.
-- 4. **The result is cached under the same key the request registers with.**
--    `state.key("rows", db, table)` is both the in-flight key and the cache key,
--    so re-opening a table is a table lookup, and `r` drops it — through
--    `M.refresh` here, and through `state.cache_invalidate_db` when it was
--    pressed on the database in the tree.
-- 5. **The whole view is one table, rebuilt on open and repainted from.** Sort
--    and paging change `view` and call `M.render()`; neither needs to know
--    anything about buffers. `view.limit` and `view.offset` are already what
--    `lib/sql.select_all` is given, so paging is an offset change and a refetch
--    rather than a new code path. Sorting is smaller still: `view.order` says
--    which data row is painted on which line, so a sort rebuilds *that* — the
--    rows themselves are never touched, and `view.rank`, its inverse, is what
--    puts the cursor back on the row it was on rather than the line it was on.
--
-- Three things paging, yanking and the detail float then add to that:
--
-- 6. **A page is a `LIMIT`/`OFFSET` window, fetched under the *same* key.**
--    `]p`/`[p` move `view.offset` and refetch, and because the key is
--    `rows:<db>.<table>` — no offset in it — `state.start` supersedes the page
--    the user has already paged past. Holding `]p` down therefore leaves exactly
--    one live request, and every response it overtook is dropped by
--    `state.finish` rather than painted. The corollary is that only page one is
--    *cached*: the cache key is the same key, so caching page seven under it
--    would hand page seven's rows to the next plain `<CR>` on the table.
-- 7. **The grid truncates; the yank and the float do not.** `ui/grid.lua` cuts a
--    cell to 40 columns for the layout's sake, but that is a rendering, not the
--    data. `y` yanks what `lib/value.format` produced *before* the cut — the
--    exact digits of a 39-digit integer, the whole of a long string — `Y` yanks
--    the row as JSON built from the raw decoded values, and `<CR>` (or `K`)
--    floats every column of the row untruncated, with `j`/`k` in the float
--    stepping from row to row. Truncation is therefore never lossy from the
--    user's point of view, which is what makes a 40-column budget acceptable.
-- 8. **The badge is line one, so every line index shifts with it.** It reports
--    the row count, the offset and the query's `total_duration_micros`. The
--    shift is applied once, in `build`, to the spans and to
--    `layout.first_data_line` — which every cursor mapping here is expressed
--    in — so nothing downstream has to know the badge exists.

local M = {}

-- The `error:` block, shared with every other view. Required at load time like
-- `ui/keys` below, and safe for the same reason: `ui/sections.lua` requires
-- nothing at load time, so it cannot cycle back here.
local sections = require("spacetime.ui.sections")

---How many rows one `<CR>` asks for.
---
---There is no server-side cursor, so a page is a `LIMIT`/`OFFSET` window and
---this is its size — the step `]p` and `[p` move `view.offset` by. Exported
---rather than inlined so the code, the tests and a user reading `:help` all have
---one number to point at.
M.PAGE_SIZE = 100

---The name this view claims the content buffer under.
---
---The buffer is shared with `ui/schema.lua`, so "am I still the one on screen?"
---is a question every paint has to be able to answer.
M.OWNER = "rows"

local LOADING = "loading…"
local NO_ROWS = "(no rows)"
local NO_COLUMNS = "(no columns)"

---What |spacetime.ui.rows.open()| needs to fetch and render a table.
---
---The connection is passed in rather than resolved here: `config.current()`
---reads the project config governing the *current* buffer, and by the time
---`<CR>` is pressed that buffer is our own `spacetime://sidebar` scratch. The
---sidebar resolved it from the user's buffer before the layout displaced it, and
---that is the connection this browsing session means.
---@class SpacetimeRowsRequest
---@field connection SpacetimeConnection Resolved by the sidebar, not by this module.
---@field database string Database name or identity, as it goes in the URL path.
---@field table_name string **Canonical** SQL name — `node.canonical`, not `node.name`.
---@field label? string Display name, for messages.
---@field entry? SpacetimeSchemaTable|SpacetimeSchemaView The schema entry, for primary keys.
---@field schema? SpacetimeSchema The database's schema, so a `Ref` in a column type resolves.

---Which column the grid is sorted by, and which way.
---@class SpacetimeRowsSort
---@field column integer 1-based index into `result.columns`.
---@field descending boolean

---The request plus everything the render needs. |spacetime.ui.rows.sort()| and
---|spacetime.ui.rows.page()| mutate this and call `M.render()`.
---@class SpacetimeRowsView : SpacetimeRowsRequest
---@field limit integer Rows asked for, i.e. `M.PAGE_SIZE`.
---@field offset integer Rows skipped: `M.PAGE_SIZE` per page turned.
---@field status "loading"|"ready"|"error"
---@field error? string Set when `status == "error"`.
---@field result? SpacetimeSqlResult Set when `status == "ready"`.
---@field order integer[] Display position -> index into `result.rows`.
---@field rank integer[] The inverse: index into `result.rows` -> display position.
---@field sort? SpacetimeRowsSort Absent until the user sorts.
---@field layout? SpacetimeGridLayout What was last painted, for mapping the cursor.

---What is on screen, or being fetched onto it. `nil` before the first open.
---@type SpacetimeRowsView|nil
local view = nil

---Point the display order back at the data order.
---
---Called wherever a result is *set*, cache or wire, so `order` and `rank` can
---never describe a different set of rows from the one on screen.
---@param current SpacetimeRowsView
local function reset_order(current)
	local sorting = require("spacetime.lib.sort")
	local result = current.result
	local rows = (type(result) == "table" and type(result.rows) == "table") and result.rows or {}
	current.order = sorting.identity(#rows)
	current.rank = sorting.rank(current.order)
	current.sort = nil
end

--------------------------------------------------------------------------------
-- Building the lines
--------------------------------------------------------------------------------

---The names of the primary-key columns of a table or view.
---
---Read from the schema entry rather than from the SQL response, which carries
---names and types but says nothing about keys. A view has no primary key, so it
---simply contributes an empty set.
---@param entry any
---@return table<string, boolean>
local function primary_keys(entry)
	local keys = {}
	if type(entry) ~= "table" or type(entry.columns) ~= "table" then
		return keys
	end
	for _, column in ipairs(entry.columns) do
		if type(column) == "table" and column.is_primary_key and type(column.name) == "string" then
			keys[column.name] = true
		end
	end
	return keys
end

---The badge: how many rows are on screen, where in the table they start, and how
---long the server said the query took.
---
---The duration goes through `lib/value.duration`, which is the same renderer a
---`TimeDuration` column uses, so `167µs` here and `167µs` in a cell mean the
---same thing. A server that sent no `total_duration_micros` has it parsed as `0`
---and reads `0s`, which is honest: it is what we were told.
---@param current SpacetimeRowsView
---@param count integer Rows in the result.
---@return string
local function badge_text(current, count)
	local pieces = { ("%d row%s"):format(count, count == 1 and "" or "s") }
	if current.offset > 0 then
		pieces[#pieces + 1] = ("offset %d"):format(current.offset)
	end
	local result = current.result
	local micros = (type(result) == "table" and result.duration_micros) or 0
	pieces[#pieces + 1] = require("spacetime.lib.value").duration(micros) or "?"
	return table.concat(pieces, " · ")
end

---Every line of the view, and every span to mark on it.
---
---May raise — on a ragged row, which `ui/grid.layout` treats as fatal because it
---means a decode bug rather than odd data. `M.render` calls this through `pcall`
---and turns anything that escapes into buffer text.
---@param current SpacetimeRowsView
---@return string[] lines
---@return SpacetimeGridSpan[] spans
---@return SpacetimeGridLayout|nil layout Absent unless a grid was laid out.
local function build(current)
	if current.status == "loading" then
		return { LOADING }, {}
	end
	if current.status == "error" then
		return sections.error_lines(current.error)
	end

	local result = current.result
	if type(result) ~= "table" then
		return { NO_ROWS }, {}
	end

	local keys = primary_keys(current.entry)
	local columns = {} ---@type SpacetimeGridColumn[]
	for i, column in ipairs(result.columns) do
		columns[i] = { name = column.name, pk = keys[column.name] == true }
	end
	if #columns == 0 then
		-- A mutation response has rows but no schema. `SELECT *` never lands here.
		return { NO_COLUMNS }, {}
	end

	-- The one place the sort is visible: rows are read through `order`, so a sort
	-- is a different *reading* of the same data rather than a different copy of it.
	local order = current.order
	if type(order) ~= "table" or #order ~= #result.rows then
		order = require("spacetime.lib.sort").identity(#result.rows)
	end

	local value = require("spacetime.lib.value")
	local cells = {} ---@type SpacetimeGridCell[][]
	for position, index in ipairs(order) do
		local row = result.rows[index]
		-- A row whose length disagrees with the schema is a decode bug, and one
		-- column out is worse than no grid: `lib/json.lua` keeps a JSON `null` as
		-- `vim.NIL` precisely so the lengths line up. Said plainly here rather than
		-- padded over, and caught by `M.render` so it reads as a line of text.
		if type(row) ~= "table" or #row ~= #columns then
			local count = type(row) == "table" and #row or 0
			error(("row %d has %d values, expected %d"):format(index, count, #columns), 0)
		end

		local out = {}
		for c, column in ipairs(result.columns) do
			-- Positional, and `vim.NIL` is left in place by `lib/json.lua`, so
			-- column `c` of the row really is column `c` of the schema.
			out[c] = value.cell(row[c], column.algebraic_type, current.schema)
		end
		cells[position] = out
	end

	local layout = require("spacetime.ui.grid").layout(columns, cells)
	local lines = layout.lines
	if #cells == 0 then
		-- The header alone reads as a rendering failure; say so instead.
		lines[#lines + 1] = NO_ROWS
	end

	-- Point 8 of the module header. The badge takes line one, so everything the
	-- grid reported in line numbers moves down by one — spans, and
	-- `first_data_line`, which is what every cursor mapping in this file is
	-- written in. Done here, once, rather than by each of `sort`, `y`, `Y` and `K`.
	local badge = badge_text(current, #result.rows)
	table.insert(lines, 1, badge)
	local spans = layout.spans
	for _, span in ipairs(spans) do
		span.line = span.line + 1
	end
	spans[#spans + 1] = { line = 0, start_col = 0, end_col = #badge, hl_group = "SpacetimeHeader" }
	layout.first_data_line = layout.first_data_line + 1

	return lines, spans, layout
end

--------------------------------------------------------------------------------
-- Painting
--------------------------------------------------------------------------------

---Paint the current view into the content buffer.
---
---A no-op when there is nothing to show, when the content buffer does not exist,
---or when another view has claimed it since — a rows response that lands after
---`:SpacetimeSchema` has taken the buffer must not paint over the schema. The
---view is still there either way, and the next `open()` renders it.
function M.render()
	local current = view
	if current == nil then
		return
	end

	local buffer = require("spacetime.ui.buffer")
	local bufnr = buffer.content_target(M.OWNER)
	if not bufnr then
		return
	end
	-- Idempotent, and cheap: a grid on screen always has its keys, including one
	-- painted into a buffer the user had already opened by hand.
	M.apply_keymaps(bufnr)

	-- `guarded` is what turns a raise from `build` into buffer text.
	local lines, spans, layout = sections.guarded(build, current)
	-- `nil` for `loading…`, an error, or an empty result: there is no grid to map
	-- a cursor against, and `M.sort` says so by refusing to run.
	current.layout = layout

	-- The one write. Everything above assembles; nothing below adds a line.
	buffer.paint(bufnr, lines, spans)
end

--------------------------------------------------------------------------------
-- The cursor
--------------------------------------------------------------------------------

---The window showing the content buffer, and the buffer itself.
---@return integer|nil winid `nil` when the buffer exists but nothing is showing it.
---@return integer|nil bufnr
local function content_window()
	local buffer = require("spacetime.ui.buffer")
	local bufnr = buffer.find(buffer.CONTENT_NAME)
	if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
		return nil, nil
	end
	return buffer.window_showing(bufnr), bufnr
end

---What the cursor in the content window is sitting on.
---@class SpacetimeRowsCursor
---@field view SpacetimeRowsView The view the row belongs to.
---@field result SpacetimeSqlResult The result it was rendered from.
---@field row any[] The raw row, exactly as `lib/sql.parse` decoded it.
---@field index integer Index into `result.rows` — the *data* row, not the line.
---@field column integer 1-based index into `result.columns`.

---Where the cursor is in a grid that is on screen.
---@class SpacetimeRowsPosition
---@field view SpacetimeRowsView The view on screen.
---@field result SpacetimeSqlResult The result it was rendered from.
---@field layout SpacetimeGridLayout What was last painted.
---@field winid integer The window showing the grid.
---@field column integer 1-based index into `result.columns`.
---@field index? integer Index into `result.rows`; `nil` off the data rows.

---The grid column the cursor is in and, when it is on one, the data row.
---
---`nil` is every case in which there is no grid to be anywhere in: no view, one
---still loading or in error, a result with no columns, and a content window
---nobody is showing. A cursor on the badge, on the header or on the `(no rows)`
---marker is still *in a column* — which is all a sort needs — so that is an
---answer with no `index` rather than no answer.
---
---`order` is what turns a line into a data index, so this answers with the row
---the user is *looking at* whatever the grid is currently sorted by.
---@return SpacetimeRowsPosition|nil
local function grid_position()
	local current = view
	if current == nil or current.status ~= "ready" then
		return nil
	end
	-- No layout means no grid: `loading…`, an error, or a result with no columns.
	local layout, result = current.layout, current.result
	if layout == nil or type(result) ~= "table" or #result.columns == 0 then
		return nil
	end

	local winid, bufnr = content_window()
	if winid == nil or bufnr == nil then
		return nil
	end

	local cursor = vim.api.nvim_win_get_cursor(winid)
	local line = vim.api.nvim_buf_get_lines(bufnr, cursor[1] - 1, cursor[1], false)[1] or ""
	return {
		view = current,
		result = result,
		layout = layout,
		winid = winid,
		column = require("spacetime.ui.grid").column_at(line, cursor[2], layout.widths),
		-- `first_data_line` already counts the badge, so this is buffer lines
		-- throughout. A line above the grid indexes `order` at zero or below and a
		-- line past it indexes past the end; both are `nil`, which is the answer.
		index = current.order[cursor[1] - layout.first_data_line + 1],
	}
end

---The data row and grid column under the cursor, or `nil` when there is none.
---
---`nil` is every case in which a key bound to this must be a no-op: everything
---`grid_position` answers `nil` for, and a cursor that is in the grid but not on
---one of its rows.
---@return SpacetimeRowsCursor|nil
local function cell_under_cursor()
	local at = grid_position()
	local row = (at ~= nil and at.index ~= nil) and at.result.rows[at.index] or nil
	if at == nil or type(row) ~= "table" then
		return nil
	end
	return { view = at.view, result = at.result, row = row, index = at.index, column = at.column }
end

--------------------------------------------------------------------------------
-- Sorting
--------------------------------------------------------------------------------

---Sort the grid by the column under the cursor; press again to reverse it.
---
---What `s` in the content window does. Only the `order`/`rank` mapping is
---rebuilt — `result.rows` is never touched — and the comparator works on the
---**raw** values through `lib/sort`, not on the display strings: `9` sorts
---before `10`, and a Timestamp column sorts by micros rather than by the text it
---renders as. NULLs sort last whichever way round the column is.
---
---The cursor follows the row it was on, not the line it was on: the data index
---under it is read from `order` before the sort and looked back up in `rank`
---after it, and it stays in the column it was in.
---
---A no-op unless a grid is actually on screen.
function M.sort()
	local at = grid_position()
	if at == nil then
		return
	end
	local current, result, layout, winid, column = at.view, at.result, at.layout, at.winid, at.column
	-- The data row under the cursor, read *before* the mapping changes under it.
	-- `nil` on the header and on the `(no rows)` marker, neither of which moves.
	local anchor = at.index

	-- Same column again reverses; a different column starts ascending, which is
	-- the direction a column the user has just picked is asked for.
	local descending = current.sort ~= nil and current.sort.column == column and not current.sort.descending
	current.sort = { column = column, descending = descending }

	local sorting = require("spacetime.lib.sort")
	local schema_column = result.columns[column]
	current.order = sorting.order(result.rows, column, {
		algebraic_type = type(schema_column) == "table" and schema_column.algebraic_type or nil,
		types = current.schema,
		descending = descending,
	})
	current.rank = sorting.rank(current.order)

	M.render()

	local painted = current.layout or layout
	local position = anchor ~= nil and current.rank[anchor] or nil
	if position == nil then
		return
	end
	local range = painted.ranges[position] and painted.ranges[position][column]
	-- `pcall`: a window the user closed between the two halves of this function
	-- is not an error worth reporting, and the sort itself has already landed.
	pcall(vim.api.nvim_win_set_cursor, winid, {
		painted.first_data_line + position - 1,
		range and range.start_col or 0,
	})
end

--------------------------------------------------------------------------------
-- Yanking
--------------------------------------------------------------------------------

---Put `text` in the register the user asked for.
---
---`vim.v.register` is the register the keystroke selected: `"` normally, the one
---a `"x` prefix named, and `+` or `*` when 'clipboard' is `unnamedplus` or
---`unnamed` — which is how a yank here honours that option without reading it.
---
---The confirmation reports a *size* rather than the text, unlike the sidebar's:
---a cell can be a whole JSON document, and the message area is not the place to
---print one.
---@param text any Anything but a non-empty string is nothing to yank.
---@param what string What is being yanked, for the confirmation message.
---@param default? string The register to use when the keystroke named none —
---`"`, unprefixed and with no 'clipboard' setting. Absent means `"` itself.
local function yank(text, what, default)
	local logger = require("spacetime.logger")
	if type(text) ~= "string" or text == "" then
		logger.warn("there is nothing to yank here")
		return
	end

	local register = vim.v.register
	if type(register) ~= "string" or register == "" then
		register = '"'
	end
	if register == '"' and default then
		register = default
	end
	vim.fn.setreg(register, text)
	logger.info(("yanked %s (%d bytes) to register %s"):format(what, #text, register))
end

---The whole value of one cell, as `lib/value` renders it before the grid cuts it.
---@param at SpacetimeRowsCursor
---@param column integer 1-based index into `result.columns`.
---@return string text
---@return string|nil hl
local function cell_text(at, column)
	local schema_column = at.result.columns[column]
	return require("spacetime.lib.value").format(
		at.row[column],
		type(schema_column) == "table" and schema_column.algebraic_type or nil,
		at.view.schema
	)
end

---Yank the cell under the cursor — the value, not the grid's rendering of it.
---
---What `y` in the content window does. The text is what `lib/value.format`
---produced *before* `ui/grid.lua` cut it to fit the column, so a truncated cell
---still yanks in full and a 39-digit integer yanks to its last digit. A String
---column yanks the string itself, unquoted, byte for byte.
function M.yank_cell()
	local at = cell_under_cursor()
	if at == nil then
		require("spacetime.logger").warn("there is no cell under the cursor")
		return
	end
	yank((cell_text(at, at.column)), "cell")
end

---Yank the whole row under the cursor as a JSON object.
---
---What `Y` in the content window does. Keyed by column name, valued by the
---**raw** decoded values rather than by their display text, so it round-trips
---through any JSON parser. Two consequences worth knowing: a `null` stays
---`null`, and an integer too big for a double is a JSON *string*, because that
---is how `lib/json.lua` preserved its digits and rounding them into a number
---here would undo the whole point of it.
function M.yank_row()
	local at = cell_under_cursor()
	if at == nil then
		require("spacetime.logger").warn("there is no row under the cursor")
		return
	end

	local object = {}
	for c, column in ipairs(at.result.columns) do
		local raw = at.row[c]
		-- `vim.NIL` is what a JSON `null` decoded to, and what it encodes back to.
		object[column.name] = raw == nil and vim.NIL or raw
	end

	local ok, encoded = pcall(vim.json.encode, object)
	if not ok or type(encoded) ~= "string" then
		require("spacetime.logger").warn("this row cannot be encoded as JSON")
		return
	end
	yank(encoded, "row")
end

--------------------------------------------------------------------------------
-- The row-detail float
--------------------------------------------------------------------------------

---The open row-detail float, and which row of which view it is showing.
---
---At most one is open at a time. Tracked rather than looked up, because the
---float has no buffer name to find it by; and it remembers the *view* it was
---opened on, so a `j` pressed after the grid has been refreshed, paged or
---replaced closes the float rather than reading a row out of a result it was
---never built from.
---@class SpacetimeRowsDetail
---@field win integer The float.
---@field buf integer Its scratch buffer.
---@field grid integer The window showing the grid, whose cursor follows the float.
---@field view SpacetimeRowsView The view the row belongs to.
---@field result SpacetimeSqlResult The result it was opened on: a refresh keeps the view but not this.
---@field position integer Display position in `view.order`: the line, not the data index.
---@field column integer The grid column the cursor was in, kept as the row changes.

---@type SpacetimeRowsDetail|nil
local detail = nil

---Close the row-detail float, if one is open.
---
---`pcall`: a window the user has already closed by other means is not an error,
---and a stale handle must not raise out of a keymap.
local function close_detail()
	if detail ~= nil and vim.api.nvim_win_is_valid(detail.win) then
		pcall(vim.api.nvim_win_close, detail.win, true)
	end
	detail = nil
end

---The row at a display position of `current`, as if the cursor were on it.
---@param current SpacetimeRowsView
---@param position integer Display position: index into `current.order`.
---@param column integer
---@return SpacetimeRowsCursor|nil
local function row_at(current, position, column)
	local result = current.result
	local index = current.order[position]
	local row = (index ~= nil and type(result) == "table") and result.rows[index] or nil
	if type(row) ~= "table" then
		return nil
	end
	return { view = current, result = result, row = row, index = index, column = column }
end

---Every column of one row as `name  value` lines, and the spans to mark them.
---
---Values are folded onto one line each — a newline in a String would otherwise
---break the column-per-line correspondence — but nothing is cut.
---@param at SpacetimeRowsCursor
---@return string[] lines
---@return SpacetimeGridSpan[] spans
---@return integer width The widest line, in display columns.
local function detail_lines(at)
	local grid = require("spacetime.ui.grid")

	local names, name_width = {}, 0
	for c, column in ipairs(at.result.columns) do
		names[c] = grid.sanitise(column.name)
		name_width = math.max(name_width, grid.display_width(names[c]))
	end

	local lines, spans, width = {}, {}, 0
	for c = 1, #at.result.columns do
		local text, hl = cell_text(at, c)
		text = grid.sanitise(text)
		-- Right-aligned names, so every `:` lines up and the values start in one
		-- column: the shape of a record, not of a two-column table.
		local pad = string.rep(" ", name_width - grid.display_width(names[c]))
		local prefix = pad .. names[c] .. ": "
		lines[c] = prefix .. text
		width = math.max(width, grid.display_width(lines[c]))

		spans[#spans + 1] = { line = c - 1, start_col = #pad, end_col = #pad + #names[c], hl_group = "SpacetimeHeader" }
		if hl then
			spans[#spans + 1] = { line = c - 1, start_col = #prefix, end_col = #lines[c], hl_group = hl }
		end
	end
	return lines, spans, width
end

---Paint row `position` of `detail.view` into the float, and fit the float to it.
---
---Everything that depends on the row is redone here — the lines, the size, the
---title and where the float sits — so opening the float and stepping it with
---`j`/`k` are the same code. The grid's own cursor is moved onto the row too, so
---closing the float leaves you where you have been reading rather than where
---you started.
---@param state SpacetimeRowsDetail
---@param at SpacetimeRowsCursor
local function paint_detail(state, at)
	local buffer = require("spacetime.ui.buffer")
	local lines, spans, width = detail_lines(at)
	buffer.paint(state.buf, lines, spans)

	local layout = state.view.layout
	local line = layout and (layout.first_data_line + state.position - 1) or 1
	if vim.api.nvim_win_is_valid(state.grid) then
		local range = layout and layout.ranges[state.position] and layout.ranges[state.position][state.column]
		pcall(vim.api.nvim_win_set_cursor, state.grid, { line, range and range.start_col or 0 })
	end

	-- Below the row when it is in the top half of the screen, above it otherwise:
	-- the float is anchored to the row's buffer position, so it follows the row
	-- as `j`/`k` move it, and never sits on top of the row it describes.
	local below = true
	if vim.api.nvim_win_is_valid(state.grid) then
		local screen = vim.fn.screenpos(state.grid, line, 1).row
		below = screen == 0 or screen <= math.floor(vim.o.lines / 2)
	end

	local total = #state.view.order
	local max_height = math.max(1, math.floor(vim.o.lines / 2) - 3)
	local config = {
		relative = "win",
		win = state.grid,
		bufpos = { line - 1, 0 },
		anchor = below and "NW" or "SW",
		row = below and 1 or 0,
		col = 0,
		width = math.max(20, math.min(width + 1, math.max(20, vim.o.columns - 8))),
		height = math.max(1, math.min(#lines, max_height)),
		title = (" %s · row %d of %d "):format(at.view.label or at.view.table_name, state.position, total),
	}
	if vim.api.nvim_win_is_valid(state.win) then
		vim.api.nvim_win_set_config(state.win, config)
		-- A wrapped value takes more screen rows than it has lines, and how many
		-- depends on the width just set — so the height is measured, not counted,
		-- or the last rows of a long value would sit below the float's edge.
		local ok, measured = pcall(vim.api.nvim_win_text_height, state.win, {})
		if ok and type(measured) == "table" and measured.all > config.height then
			vim.api.nvim_win_set_config(state.win, { height = math.min(measured.all, max_height) })
		end
	end
end

---Yank the row the float is showing as indented JSON, to the system clipboard.
---
---What `y` in the float does. The values are the raw decoded ones, as `Y` in the
---grid yanks them, but laid out one column per line in column order, which is
---what a row pasted into an issue or a chat wants to look like. It goes to `+`
---unless a register prefix names another: `"ay` still yanks into `a`.
function M.detail_yank()
	local state = detail
	if state == nil then
		return
	end
	local current = state.view
	local at = current.result == state.result and row_at(current, state.position, state.column) or nil
	if at == nil then
		require("spacetime.logger").warn("this row is no longer on screen")
		return
	end

	local object, order = {}, {}
	for c, column in ipairs(at.result.columns) do
		order[c] = column.name
		object[column.name] = at.row[c]
	end
	local ok, encoded = pcall(require("spacetime.lib.json").pretty, object, order)
	if not ok or type(encoded) ~= "string" then
		require("spacetime.logger").warn("this row cannot be encoded as JSON")
		return
	end
	yank(encoded, "row", "+")
end

---Show the row on `delta` lines away from the one the float is showing.
---
---What `j` and `k` in the float do. Stops at either end of the page rather than
---wrapping or beeping, as `]p` and `[p` do. A float whose view has since been
---refreshed, paged or replaced has no row to step to, so it closes.
---@param delta integer
function M.detail_step(delta)
	local state = detail
	if state == nil then
		return
	end
	local current = state.view
	if current ~= view or current.result ~= state.result or current.status ~= "ready" or current.layout == nil then
		close_detail()
		return
	end

	local position = math.max(1, math.min(#current.order, state.position + delta))
	if position == state.position then
		return
	end
	local at = row_at(current, position, state.column)
	if at == nil then
		return
	end
	state.position = position
	paint_detail(state, at)
end

---Toggle a float showing every column of the row under the cursor, untruncated.
---
---What `<CR>` (and `K`) in the content window does, and the reason a 40-column
---grid is not lossy: this is where the whole value lives. A long value wraps,
---indented under its own value column rather than back under the names.
---
---Focus moves into the float. There `j` and `k` step to the next and previous
---row, `<CR>` — the key that opened it — closes it again, and so do `q` and
---`<Esc>`.
function M.detail()
	if detail ~= nil and vim.api.nvim_win_is_valid(detail.win) then
		close_detail()
		return
	end
	close_detail()

	local at = cell_under_cursor()
	local grid = content_window()
	if at == nil or grid == nil then
		require("spacetime.logger").warn("there is no row under the cursor")
		return
	end

	local buffer = require("spacetime.ui.buffer")
	local bufnr = vim.api.nvim_create_buf(false, true)
	vim.bo[bufnr].bufhidden = "wipe"
	vim.bo[bufnr].filetype = buffer.CONTENT_FILETYPE

	-- Opened at a placeholder size and position: `paint_detail` sets the real ones,
	-- so the first paint and every `j`/`k` after it go through one path.
	local winid = vim.api.nvim_open_win(bufnr, true, {
		relative = "win",
		win = grid,
		row = 0,
		col = 0,
		width = 20,
		height = 1,
		style = "minimal",
		border = "rounded",
		title = " ",
	})
	-- A long value wraps as a hanging indent under its own value column, not back
	-- to the left edge under the names. 'breakindent' with `list:-1` indents each
	-- continuation by the width of what 'formatlistpat' matches, and the pattern
	-- matches the `  name: ` prefix — up to the first colon, which a SpacetimeDB
	-- column name cannot contain. 'showbreak' is NONE locally, or the user's own
	-- marker would be drawn at the start of the hanging indent.
	vim.wo[winid].wrap = true
	vim.wo[winid].linebreak = true
	vim.wo[winid].breakindent = true
	vim.wo[winid].breakindentopt = "list:-1"
	vim.wo[winid].showbreak = "NONE"
	vim.bo[bufnr].formatlistpat = [[^\s*[^:]\+:\s]]

	detail = {
		win = winid,
		buf = bufnr,
		grid = grid,
		view = at.view,
		result = at.result,
		position = at.view.rank[at.index] or 1,
		column = at.column,
	}
	paint_detail(detail, at)
	-- After the first write, not before it: `buffer.set_lines` restores whatever
	-- the flag was, so every later repaint leaves the buffer locked too.
	vim.bo[bufnr].modifiable = false

	-- Set directly rather than through `ui/keys`: this is the float's own buffer,
	-- wiped when it closes, so there is nothing to unbind. Its `q` and `<CR>`
	-- shadow nothing — the grid's live in the content buffer.
	local maps = {
		{ { "<CR>", "K", "q", "<Esc>" }, close_detail, "close the row detail" },
		{
			{ "j", "<Down>" },
			function()
				M.detail_step(vim.v.count1)
			end,
			"show the next row",
		},
		{ { "y" }, M.detail_yank, "yank the row as indented JSON to the clipboard" },
		{
			{ "k", "<Up>" },
			function()
				M.detail_step(-vim.v.count1)
			end,
			"show the previous row",
		},
	}
	for _, map in ipairs(maps) do
		for _, lhs in ipairs(map[1]) do
			vim.keymap.set("n", lhs, map[2], {
				buffer = bufnr,
				nowait = true,
				silent = true,
				desc = "spacetime: " .. map[3],
			})
		end
	end
end

--------------------------------------------------------------------------------
-- Keymaps
--------------------------------------------------------------------------------

---Every key the content window binds while it is showing a grid. One table, as
---in `ui/sidebar.lua`, so the mappings and the documentation cannot drift apart.
---@type SpacetimeKeymap[]
M.KEYMAPS = {
	{
		keys = { "s" },
		desc = "sort by the column under the cursor (again to reverse)",
		action = function()
			M.sort()
		end,
	},
	{
		keys = { "]p" },
		desc = "next page",
		action = function()
			M.page(1)
		end,
	},
	{
		keys = { "[p" },
		desc = "previous page",
		action = function()
			M.page(-1)
		end,
	},
	{
		keys = { "y" },
		desc = "yank the cell under the cursor, untruncated",
		action = function()
			M.yank_cell()
		end,
	},
	{
		keys = { "Y" },
		desc = "yank the row as JSON",
		action = function()
			M.yank_row()
		end,
	},
	{
		keys = { "<CR>", "K" },
		desc = "toggle a float of the whole row; j/k in it step through the rows",
		action = function()
			M.detail()
		end,
	},
	-- Shared with the sidebar and the log view: the layout is one thing, so `q`
	-- closes it, `<Tab>` crosses it and `r` refreshes both halves of it from
	-- either window. The row float's own `q` is a mapping in the float's buffer,
	-- so it still wins there and still only closes the float; the float binds
	-- neither `<Tab>` nor `r` at all.
	require("spacetime.ui.keys").REFRESH,
	require("spacetime.ui.keys").CLOSE,
	require("spacetime.ui.keys").FOCUS,
}

---Bind every content-window key, buffer-locally.
---
---Re-applied on every render, and idempotent. `ui/keys` unbinds whatever it last
---put in the buffer first, which is what takes the *schema* view's key map off
---the shared content buffer when a grid takes it back.
---@param bufnr integer The content buffer.
function M.apply_keymaps(bufnr)
	require("spacetime.ui.keys").apply(bufnr, M.KEYMAPS)
end

--------------------------------------------------------------------------------
-- Fetching
--------------------------------------------------------------------------------

---Run the view's query and repaint when it lands.
---
---`state.request` is what registers the key *before* the request goes out, which
---a stubbed transport completing inside the call makes load-bearing.
---@param current SpacetimeRowsView
local function fetch(current)
	local state = require("spacetime.state")
	local key = state.key("rows", current.database, current.table_name)
	local query = require("spacetime.lib.sql").select_all(current.table_name, current.limit, current.offset)
	local client = require("spacetime.lib.client").new(current.connection)

	state.request(key, function(seq)
		return client:sql(current.database, query, function(err, result)
			-- A response that lost its token belongs to a table the user has switched
			-- away from; painting it now would undo what they did.
			if not state.finish(key, seq) then
				return
			end
			-- Belt and braces: the token check already covers this, but a response
			-- must never be able to mutate a view it does not belong to.
			if current ~= view then
				return
			end

			if err then
				current.status = "error"
				current.error = err.message
			elseif result then
				current.status = "ready"
				current.result = result
				reset_order(current)
				-- Only page one. The cache key *is* the request key — no offset in it,
				-- which is what lets a held-down `]p` supersede itself — so caching a
				-- later page under it would hand those rows to the next `<CR>` on the
				-- table. See point 6 of the module header.
				if current.offset == 0 then
					state.cache_set(key, result)
				end
			else
				current.status = "error"
				current.error = "no result"
			end
			M.render()
		end)
	end)
end

---Turn one page, forwards or backwards, and refetch.
---
---What `]p` and `[p` in the content window do. A page is a `LIMIT`/`OFFSET`
---window of `M.PAGE_SIZE` rows, so turning one is an offset change and a
---refetch; the request goes out under the same key as every other page of this
---table, so holding `]p` down leaves one live request and drops the responses it
---overtook (point 6 of the module header).
---
---Two no-ops, both silent, because a key that beeps at the ends of a table is
---worse than one that stops: `[p` on page one would be a negative offset, and
---`]p` on a page the server returned short is a page that cannot exist.
---
---The new page arrives in the order the server sent it: the sort is a reading of
---the rows in hand, and those rows are about to be replaced.
---@param direction integer Negative for the previous page, positive for the next.
function M.page(direction)
	local current = view
	if current == nil or type(direction) ~= "number" or direction == 0 then
		return
	end

	local step = direction < 0 and -current.limit or current.limit
	local offset = current.offset + step
	if offset < 0 then
		return
	end

	local result = current.result
	local short = current.status == "ready" and type(result) == "table" and #result.rows < current.limit
	if step > 0 and short then
		return
	end

	current.offset = offset
	current.status = "loading"
	current.error = nil
	current.result = nil
	reset_order(current)

	M.render()
	fetch(current)
end

---Fetch and render a table's — or a view's — rows in the content window.
---
---What `<CR>` on a table node does. Idempotent in the useful sense: opening the
---same table twice serves the second one from the session cache, and `r` — see
---|spacetime.ui.rows.refresh()| — is the only thing that expires it.
---@param request SpacetimeRowsRequest
function M.open(request)
	vim.validate("request", request, "table")
	vim.validate("connection", request.connection, "table")
	vim.validate("database", request.database, "string")
	vim.validate("table_name", request.table_name, "string")

	if request.database == "" or request.table_name == "" then
		-- A node with no name is data we cannot query, not a programming error.
		require("spacetime.logger").warn("there is no table to open here")
		return
	end

	local state = require("spacetime.state")
	local key = state.key("rows", request.database, request.table_name)

	-- Point 2 of the module header: a different table is a different key, so
	-- `state.request` below would leave the previous fetch running and its token
	-- live. Cancel it by hand.
	if view ~= nil then
		local previous = state.key("rows", view.database, view.table_name)
		if previous ~= key then
			state.cancel(previous)
		end
	end

	view = {
		connection = request.connection,
		database = request.database,
		table_name = request.table_name,
		label = request.label,
		entry = request.entry,
		schema = request.schema,
		limit = M.PAGE_SIZE,
		offset = 0,
		status = "loading",
		order = {},
		rank = {},
	}

	-- Take the content buffer back from whatever was showing in it: every
	-- `M.render` below this checks the claim, and so does the schema view's.
	require("spacetime.ui.buffer").claim_content(M.OWNER)

	local cached = state.cache_get(key)
	if type(cached) == "table" then
		-- Nothing below this fetches, so nothing below it would supersede a page of
		-- *this* table still on the wire — a `]p` the user pressed before going back
		-- to the sidebar. Burn its token by hand, or it repaints page one with page
		-- two's rows.
		state.cancel(key)
		view.status = "ready"
		view.result = cached
		-- A cached result is a *new* view of it: re-opening a table you had sorted
		-- shows it in data order again, which is what "open this table" means.
		reset_order(view)
		M.render()
		return
	end

	M.render()
	fetch(view)
end

---Refetch the page on screen, and repaint it.
---
---One half of what `r` does — see |spacetime.ui.content.refresh()| for the other
---— and the only thing in this file that expires the cache. A grid the user has
---been looking at for a while is exactly as old as the moment it was fetched:
---the session cache has no TTL, so without the invalidation below a refresh
---would be answered from it and paint the same rows again.
---
---The page is kept and the sort is not. The offset is where the user has got to
---and re-reading it is the whole point; the sort is a reading of rows that are
---about to be replaced, which is the same reason `M.page` drops it.
---@return boolean refreshed False when no grid has been opened yet.
function M.refresh()
	local current = view
	if current == nil then
		return false
	end

	local state = require("spacetime.state")
	state.cache_invalidate(state.key("rows", current.database, current.table_name))

	current.status = "loading"
	current.error = nil
	current.result = nil
	reset_order(current)

	M.render()
	fetch(current)
	return true
end

return M
