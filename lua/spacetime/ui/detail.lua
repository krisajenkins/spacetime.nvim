-- The machine the two detail views share.
--
-- `ui/schema.lua` and `ui/functions.lua` are the same machine pointed at two
-- readings of one response: both want the database's schema, both want it under
-- the same `state` key as everything else that asks, both want the tree
-- repainted afterwards, and both then paint, cache and refresh in exactly the
-- same way. `ui/sections.lua` is where they share the *layout*; this is where
-- they share everything else, so the caching rule cannot come to mean two
-- different things depending on which view you opened first. What is left in
-- each of them is the one thing that differs: `build`, the lines to show.
--
-- `M.view` is that machine — the view on screen, its render, its open and its
-- refresh — and `M.fetch_schema` is the request underneath it.
--
-- It lives under `ui/` rather than `lib/` because it paints the content buffer
-- and calls `ui/sidebar.render`. Every `require` is inside a function body, as
-- everywhere else under `ui/`: the sidebar requires both views back.
--
-- Three things this file exists to get right:
--
-- 1. **One key, so one request.** `state.key("schema", db)` is the same key the
--    sidebar's own expansion fetch uses, so expanding a database and describing
--    one of its tables in the same breath costs one request between them,
--    whichever order they happen in.
-- 2. **The tree is repainted on the way out.** One key means one request, so
--    this fetch may have *superseded* the sidebar's. The answer is in the cache
--    either way, so repainting the tree fills the node in rather than leaving it
--    reading `loading…` for a request that was taken over.
-- 3. **A response that lost its token paints nothing.** It belongs to a database
--    the user has moved away from, and painting it now would undo what they did.
--    `still_showing` is the second half of that guard: the token can be live
--    while the *view object* has been replaced, and a response must never mutate
--    a view it does not belong to.

local M = {}

---What `M.fetch_schema` needs of a view, and what it writes back into one.
---
---Structural rather than a class either view inherits: `SpacetimeSchemaDisplay`
---and `SpacetimeFunctionsDisplay` are both already this, plus whatever else their
---own layout wants.
---@class SpacetimeDetailDisplay
---@field connection SpacetimeConnection
---@field database string
---@field status "loading"|"ready"|"error"
---@field error? string Set when `status == "error"`.
---@field schema? SpacetimeSchema Set when `status == "ready"`.

---Fetch `current.database`'s schema into `current`, then repaint.
---
---`current` is mutated in place with the outcome — `status`, and one of `schema`
---or `error` — and `render` is called once, whichever way it went. Nothing is
---raised at the user: a failure is a `status` for the caller's `build` to turn
---into buffer text.
---@param current SpacetimeDetailDisplay The view to fill in. Mutated in place.
---@param still_showing fun(): boolean Is `current` still the view on screen?
---@param render fun() Repaint the caller's view.
function M.fetch_schema(current, still_showing, render)
	local state = require("spacetime.state")
	local key = state.key("schema", current.database)
	local client = require("spacetime.lib.client").new(current.connection)

	state.request(key, function(seq)
		return client:schema(current.database, nil, function(err, schema)
			-- Point 3 of the module header: the token first, then the view.
			if not state.finish(key, seq) then
				return
			end
			if not still_showing() then
				return
			end

			if err then
				current.status = "error"
				current.error = err.message
			elseif schema then
				current.status = "ready"
				current.schema = schema
				state.cache_set(key, schema)
				-- Point 2 of the module header.
				require("spacetime.ui.sidebar").render()
			else
				current.status = "error"
				current.error = "no schema"
			end
			render()
		end)
	end)
end

---What makes one detail view different from the other.
---@class SpacetimeDetailSpec
---@field owner string The name the view claims the content buffer under.
---@field keymaps SpacetimeKeymap[] Every key the content window binds while it is showing.
---@field build fun(current: SpacetimeDetailDisplay): string[], SpacetimeGridSpan[] May raise.

---What a detail view is opened on. Either view may add fields of its own for
---its `build` to read — the schema view's `table_name` — and they are carried
---through untouched.
---@class SpacetimeDetailTarget
---@field connection SpacetimeConnection
---@field database string

---One detail view: what is on screen, and the three things that happen to it.
---@class SpacetimeDetailView
---@field show fun(target: SpacetimeDetailTarget) Replace the view and paint it, fetching if need be.
---@field render fun() Paint the view on screen, if this view still holds the buffer.
---@field refresh fun(): boolean Drop the cached schema and fetch it again. False before the first `show`.

---A detail view over `spec.build`.
---
---The view on screen is held here, in the closure, rather than in the module
---that asked for it: it is this machine's state, and neither view has any reason
---to read it except through `build`, which is handed it.
---@param spec SpacetimeDetailSpec
---@return SpacetimeDetailView
function M.view(spec)
	---What is on screen, or being fetched onto it. `nil` before the first `show`.
	---@type SpacetimeDetailDisplay|nil
	local view = nil

	local V = {}

	---Paint the current view into the content buffer.
	---
	---A no-op when there is nothing to show, when the content buffer does not
	---exist, or when another view has claimed it since — a schema response that
	---lands after the user has opened a table's rows must not paint over the grid.
	function V.render()
		local current = view
		if current == nil then
			return
		end

		local buffer = require("spacetime.ui.buffer")
		local bufnr = buffer.content_target(spec.owner)
		if not bufnr then
			return
		end
		-- Applying this view's short key map is how the row grid's keys come off
		-- the shared buffer: a stale `]p` must not page a grid that is no longer
		-- displayed.
		require("spacetime.ui.keys").apply(bufnr, spec.keymaps)

		-- `guarded` assembles, and turns a raise into buffer text.
		local lines, spans = require("spacetime.ui.sections").guarded(spec.build, current)

		-- The one write. Everything above assembles; nothing below adds a line.
		buffer.paint(bufnr, lines, spans)
	end

	---@param current SpacetimeDetailDisplay
	local function fetch(current)
		M.fetch_schema(current, function()
			return current == view
		end, V.render)
	end

	---Show `display`, from the session cache when the schema is already in hand.
	---
	---The cache is the one the sidebar's expansion fills, so a database already
	---expanded in the tree renders without a request; `refresh` is the only thing
	---that expires it.
	---@param target SpacetimeDetailTarget Taken over, and becomes the view.
	function V.show(target)
		local display = target --[[@as SpacetimeDetailDisplay]]
		local state = require("spacetime.state")
		local key = state.key("schema", display.database)

		-- A different database is a different key, so `state.request` in the fetch
		-- would leave the previous one running and its token live. Cancel it by
		-- hand.
		if view ~= nil then
			local previous = state.key("schema", view.database)
			if previous ~= key then
				state.cancel(previous)
			end
		end

		display.status = "loading"
		view = display

		require("spacetime.ui.buffer").claim_content(spec.owner)

		local cached = state.cache_get(key)
		if type(cached) == "table" then
			display.status = "ready"
			display.schema = cached
			V.render()
			return
		end

		V.render()
		fetch(display)
	end

	---Re-request the schema behind the view, and repaint it.
	---
	---The cache entry goes first: it is keyed by database and has no TTL, so a
	---refresh that read it would re-render the schema it is meant to replace —
	---and dropping it is also what makes `r` the way to see a module you have just
	---republished. Everything else about the view is kept, because a refresh is
	---the same view again; and since both detail views share the entry, refreshing
	---either one refreshes the schema the other would have been served from.
	---@return boolean refreshed False when nothing has been shown yet.
	function V.refresh()
		local current = view
		if current == nil then
			return false
		end

		local state = require("spacetime.state")
		state.cache_invalidate(state.key("schema", current.database))

		current.status = "loading"
		current.error = nil
		current.schema = nil

		V.render()
		fetch(current)
		return true
	end

	return V
end

return M
