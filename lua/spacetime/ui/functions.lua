-- The functions view: what `:SpacetimeFunctions [db]` paints into the content
-- window.
--
-- A module's callable functions belong to the *database*, not to any one of its
-- tables, so they are a view of their own rather than a section under a table's
-- schema. `lib/functions.lua` turns the normalised schema into the rows to show —
-- the signatures, and whether the server told us anything about visibility — and
-- `ui/sections.lua` lays them out; this file owns the buffer. It lives under
-- `ui/` and may therefore touch `vim.api`; everything it reads under `lib/` may
-- not.
--
-- Five things this file exists to get right:
--
-- 1. **A `Private` function is greyed out, never hidden.** It is part of the
--    module, it is simply not yours to call — and `:SpacetimeCall` (ROADMAP.md,
--    "Deferred past v1") will need to say which of the two a function is. The
--    access column exists at all only when the server sent a visibility, which v9
--    does not; see point 1 of `lib/functions.lua`'s header.
-- 2. **Reducers and procedures get a heading each, and the procedures one is
--    omitted when there are none.** They are different things — a procedure is
--    not automatically transactional and returns one value rather than an
--    `ok`/`err` pair — so merging them into one list would misreport what a name
--    does. But procedures are v10-only and most modules have none, and a
--    standing `Procedures (none)` under every module would be a report about a
--    feature that module never opted into. Reducers keep their `(none)`, because
--    a module with no reducers at all is worth saying out loud.
-- 3. **The schema is the one everything else shares.** The same
--    `state.key("schema", db)` and the same cache as the sidebar's expansion and
--    the schema view, so opening the functions of a database already expanded in
--    the tree costs no request, whichever order the two happen in.
-- 4. **Errors are buffer text.** A failed schema request, a raise from the layout
--    itself: both are rendered as lines, never as a stack trace under the cursor.
-- 5. **The content buffer is shared.** `open` claims it through
--    `ui/buffer.claim_content`, so a rows response still on the wire does not
--    paint over the functions when it lands, and the render applies this view's key
--    map — the shared `q` and nothing else — through `ui/keys`, which takes the
--    grid's `s`, `]p`, `y`, `Y` and `K` back off the buffer. A stale `]p` must not
--    page a grid that is no longer displayed.

local M = {}

-- The title/badge/sections sink, shared with `ui/schema.lua`. Required at load
-- time like `ui/keys` below, and safe for the same reason: `ui/sections.lua`
-- requires nothing at load time, so it cannot cycle back here.
local sections = require("spacetime.ui.sections")

---The name this view claims the content buffer under.
M.OWNER = "functions"

---Every key the content window binds while it is showing functions.
---
---Only the shared `q` and `<Tab>`: like the schema view this is text, with
---nothing to page, sort or filter. (The sidebar's `F` is what opens it; that is a
---mapping in the sidebar buffer, not in this one.) Applying them on every render
---is also what *unbinds* the row grid's keys — see point 4 of the module header.
---@type SpacetimeKeymap[]
M.KEYMAPS = {
	require("spacetime.ui.keys").REFRESH,
	require("spacetime.ui.keys").CLOSE,
	require("spacetime.ui.keys").FOCUS,
}

local LOADING = "loading…"

---What |spacetime.ui.functions.open()| needs.
---
---The connection is passed in rather than resolved here, for the same reason as
---the schema view's: `config.current()` reads the project config governing the
---*current* buffer, and by the time this runs that buffer may be one of our own
---scratch buffers. The caller resolves it before the layout displaces anything.
---@class SpacetimeFunctionsRequest
---@field connection SpacetimeConnection Resolved by the caller, not by this module.
---@field database string Database name or identity, as it goes in the URL path.

---The request plus what has become of it.
---
---`status`, `error` and `schema` come from `SpacetimeDetailDisplay`, which is
---what `ui/detail.fetch_schema` fills in — the same three fields the schema view
---gets back from the same request.
---@class SpacetimeFunctionsDisplay : SpacetimeFunctionsRequest, SpacetimeDetailDisplay

--------------------------------------------------------------------------------
-- Building the lines
--------------------------------------------------------------------------------

---Every line of the view, and every span to mark on it.
---
---May raise — `ui/grid.layout` treats a ragged row as fatal. `M.render` calls
---this through `pcall` and turns anything that escapes into buffer text.
---@param current SpacetimeFunctionsDisplay
---@return string[] lines
---@return SpacetimeGridSpan[] spans
local function build(current)
	if current.status == "loading" then
		return { LOADING }, {}
	end
	if current.status == "error" then
		return sections.error_lines(current.error)
	end

	local schema = current.schema
	if type(schema) ~= "table" then
		return sections.error_lines("no schema")
	end

	local list = require("spacetime.lib.functions").list(schema)

	local columns = { { name = "signature" } } ---@type SpacetimeGridColumn[]
	if list.show_access then
		columns = { { name = "access" }, { name = "signature" } }
	end

	---One kind's rows as grid cells. Both kinds share the column layout, so that
	---the access marker lands in the same place under either heading.
	---@param rows SpacetimeFunctionRow[]
	---@return SpacetimeGridCell[][]
	local function cells_of(rows)
		local cells = {} ---@type SpacetimeGridCell[][]
		for i, row in ipairs(rows) do
			-- Greyed out, not hidden; see point 1 of the module header.
			local hl = row.is_private and "SpacetimeNull" or nil
			if list.show_access then
				cells[i] = { { text = row.access, hl = hl }, { text = row.signature, hl = hl } }
			else
				cells[i] = { { text = row.signature, hl = hl } }
			end
		end
		return cells
	end

	local reducers, procedures = cells_of(list.reducers), cells_of(list.procedures)

	local sink = sections.new()
	-- The title is the database, because that is what a function belongs to. The
	-- badge counts each kind it has and ends with the schema version that said so
	-- — the same last fact the schema view's badge ends with.
	sections.push(sink, current.database, "SpacetimeHeader")
	local counts = { ("%d reducer%s"):format(#reducers, #reducers == 1 and "" or "s") }
	if #procedures > 0 then
		counts[#counts + 1] = ("%d procedure%s"):format(#procedures, #procedures == 1 and "" or "s")
	end
	counts[#counts + 1] = "schema v" .. tostring(schema.version)
	sections.push(sink, table.concat(counts, " · "))

	sections.section(sink, "Reducers", columns, reducers)
	-- Omitted entirely when the module has none, rather than rendered as
	-- `(none)`; see point 2 of the module header.
	if #procedures > 0 then
		sections.section(sink, "Procedures", columns, procedures)
	end

	return sink.lines, sink.spans
end

--------------------------------------------------------------------------------
-- The view
--------------------------------------------------------------------------------

-- Everything but `build` is `ui/detail.lua`'s: the view on screen, the render,
-- the cache and the fetch are the same machine the schema view runs on, and the
-- same request — see point 3 of the module header — so this and the schema view
-- supersede each other rather than both asking.
local detail = require("spacetime.ui.detail").view({ owner = M.OWNER, keymaps = M.KEYMAPS, build = build })

---Paint the current view into the content buffer.
---
---A no-op when there is nothing to show, when the content buffer does not exist,
---or when another view has claimed it since — a schema response that lands after
---the user has opened a table's rows must not paint over the grid.
function M.render()
	detail.render()
end

---Show a database's reducers and procedures in the content window.
---
---What `:SpacetimeFunctions` does. The schema is cached per database for the
---session, so a database already expanded in the sidebar renders without a
---request; `r` — see |spacetime.ui.functions.refresh()| — is the only thing that
---expires it.
---@param request SpacetimeFunctionsRequest
function M.open(request)
	vim.validate("request", request, "table")
	vim.validate("connection", request.connection, "table")
	vim.validate("database", request.database, "string")

	if request.database == "" then
		-- A name we cannot look anything up by is data, not a programming error.
		require("spacetime.logger").warn("there are no functions to show: no database was named")
		return
	end

	detail.show({ connection = request.connection, database = request.database })
end

---Re-request the schema behind the view, and repaint it.
---
---What `r` reaches through |spacetime.ui.content.refresh()| to do here, and the
---same three steps as the schema view's: drop the cache entry, which has no TTL
---and would otherwise answer the refetch; go back to `loading…`; ask again. The
---two views share the request (`ui/detail.lua`), so refreshing either one
---refreshes the schema the other would have been served from.
---@return boolean refreshed False when no function list has been opened yet.
function M.refresh()
	return detail.refresh()
end

return M
