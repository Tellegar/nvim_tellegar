--- cmake_menu.tab_project — the main tab of cmake_menu: pick/override the
--- source root, and pick which config (a cmake preset, or a manual one) to
--- use. cmake_menu.tab_configure gates itself on cpp_project.session's
--- has_config() - a config gets picked here before its fields get edited there.
---
--- This tab owns no project state of its own: the root and the selected config
--- both live in cpp_project.session, which is also what persists them. Every
--- pick below is a mutation of that session, so the Configure tab and clangd
--- see the same thing without anything being passed between tabs.

local HL = require("cmake_menu.hl")
local actions = require("cmake_menu.actions")
local clangd = require("cpp_project.clangd")
local cmake_presets = require("cpp_project.cmake_presets")
local dropdown = require("cmake_menu.dropdown")
local float = require("cmake_menu.float")
local project = require("cpp_project.session")
local render_mod = require("cmake_menu.render")
local runner = require("cpp_project.runner")
local session = require("cmake_menu.session")
local tabs = require("cmake_menu.tabs")
local utils = require("utils")

local M = {}

-- Tab state, passed by reference into the dropdown so it can mutate it in place
-- (see cmake_menu.dropdown). Persists across renders.
--   sel       - current selection index
--   dd_root   - expansion bool for the source-root dropdown (the anchor row and
--               its toggle action are rendered below, in the tab itself).
--   dd_target - expansion bool for the run-target dropdown (see body_items_run_settings).
--   dd_config - expansion bool for the config-picker dropdown (see body_item_config).
local state = {
	sel = 1,
	dd_root = false,
	dd_config = false,
	dd_target = false,
}
-- the current frame's action map; persists across renders
local acts = actions.new()

--- <C-s>'s handler: "start tracking this project" - write the current root and
--- config into project_store, which is also what puts the root into
--- cpp_project.known_projects (a root is tracked exactly when it's in the
--- store, so <C-s>'s state and known_projects membership are the same fact).
---
--- Once tracked, picking a config below saves straight through; until then the
--- picks are session-only. Either way nothing saves without a user action -
--- that's what stops this instance from silently resurrecting a project
--- another instance removed.
local function track_project()
	if not project.root then
		return
	end
	if project.tracked() then
		vim.notify("cmake_menu: already tracking this project", vim.log.levels.INFO)
		return
	end
	if project.track() then
		vim.notify("cmake_menu: now tracking " .. project.root, vim.log.levels.INFO)
	end
end

----------------------------------------------------------------------------------------------------
-- body item: config (picks the cmake preset or manual config to use)
----------------------------------------------------------------------------------------------------

--- The config-picker dropdown's choices: every cmake preset, then every
--- manual config, then a trailing action to create a new manual one. `kind`
--- drives both on_pick (below) and the right-aligned source tag
--- (config_tag_of).
---
--- No "(unset)" row: the list is what you can *pick*, and unsetting isn't
--- picking anything. It stays on the anchor row's own "x" (see
--- body_item_config), which is where the rest of the menu already puts
--- "clear this field" - and having it in both places made "x" mean two
--- different things one row apart, since inside the list "x" deletes.
---@param root string
---@return table[]
local function config_choices(root)
	local list = {}
	for _, p in ipairs(cmake_presets.list(root)) do
		list[#list + 1] = { kind = "preset", label = p.display, name = p.name }
	end
	for _, c in ipairs(project.manual_configs()) do
		list[#list + 1] = { kind = "manual", label = utils.relative_to(root, c.build_dir), config = c }
	end
	list[#list + 1] = { kind = "add", label = "+ add manual config" }
	return list
end

local config_tag_of = {
	preset = "cmake preset",
	manual = "manual config",
}

--- Picking writes straight through cpp_project.session, which persists it when
--- the project is tracked - so a pick here is what the Configure tab edits and
--- what a later nvim reads back. Every kind is a terminal pick, "add" included:
--- select_build_dir() below both creates the entry and selects it, so there's
--- nothing left to do inside the list once it returns - close like any other
--- pick.
---@param c table one of config_choices()'s entries
---@param ctx CMenu.DropdownCtx
local function config_on_pick(c, ctx)
	if c.kind == "preset" then
		project.select_preset(c.name)
	elseif c.kind == "manual" then
		project.select(c.config)
	elseif c.kind == "add" then
		vim.ui.input({ prompt = "build dir: " }, function(v)
			if not v or v == "" then return end
			project.select_build_dir(v)
			ctx.close()
		end)
		return
	end
	ctx.close()
end

--- Only a manual config is a stored entry a choice row can point at directly -
--- a preset row is just a name from CMakePresets.json (config_choices doesn't
--- even carry which, if any, of `project.configs` overrides it), and "add"
--- isn't an entry at all. So "x" here removes the *manual config*, not merely
--- the current selection: unlike the anchor row's own "x" (unselect, which
--- leaves the entry saved), this is the delete half of managing saved entries.
---@param c table one of config_choices()'s entries
---@return boolean
local function config_deletable(c)
	return c.kind == "manual"
end

--- Deleting keeps the list open and the selection put: the row vanishes and
--- the one below shifts up into its slot, so the cursor is already on "the
--- next entry". The exception is the last manual config, whose slot is taken
--- over by the "+ add manual config" row that trails the list - landing on an
--- action row after deleting an entry reads as a jump, so that one steps back
--- onto the previous entry (or the anchor, once the last one is gone).
---@param c table one of config_choices()'s entries
---@param ctx CMenu.DropdownCtx
local function config_on_delete(c, ctx)
	project.remove(c.config)
	if ctx.index == ctx.count - 1 then
		ctx.focus(ctx.index - 1)
	end
end

---@param r CMenu.Render
local function body_item_config(r)
	local config = project.config
	local label, hl
	if not project.has_config() then
		label, hl = "(unset)", HL.Dim
	elseif config.cmake_preset_name then
		label = assert(config.cmake_preset_name)
		hl = HL.Value
	else
		label = utils.relative_to(project.root, config.build_dir)
		hl = HL.Value
	end

	r:item_begin()
	r:line2{ "config", { fill=true }, { text=label, hl=hl } }
	r:item_end()
	acts:set{
		{ key="<CR>",   desc="pick",      action=function() state.dd_config = not state.dd_config end },
		{ key="x",      desc="unset",     action=function() project.unselect() end },
		{ key="<S-CR>", desc="configure", action=function() tabs.open("Configure") end },
	}
	dropdown.render{
		state = state,
		open = "dd_config",
		choices = function() return config_choices(project.root) end,
		text = function(c) return c.label end,
		tag = function(c) return config_tag_of[c.kind] end,
		on_pick = config_on_pick,
		deletable = config_deletable,
		on_delete = config_on_delete,
	}
end

--- Configure / Build / Run. Each closes the menu and hands over to
--- cpp_project.runner, whose terminal split can't open from inside a float.
--- Scheduled for the same reason as body_items_lsp_buffers: the <CR> mapping
--- re-renders the float after dispatch returns, which a closed one can't survive.
---@param r CMenu.Render
---@param m CMenu.Float
local function body_items_run(r, m)
	for _, item in ipairs{
		{ label="Configure", desc="configure", run=runner.configure },
		{ label="Build",     desc="build",     run=runner.build },
		{ label="Run",       desc="build and run", run=runner.run },
	} do
		r:item_begin()
		r:line2{{ text=item.label, hl=HL.Action }}
		r:item_end()
		acts:set{ key="<CR>", desc=item.desc, action=function()
			vim.schedule(function()
				m:close()
				item.run(session.buf)
			end)
		end }
	end
end

--- What Run uses, so that Run itself asks nothing: the target (only a choice
--- when the project has several executables) and the file that target reads on
--- stdin. Saved with the project, like the config.
---@param r CMenu.Render
local function body_items_run_settings(r)
	local targets = runner.executables(assert(project.build_dir()))
	local target = runner.default_target(targets, project.run)

	local label, hl = "(ask)", HL.Dim
	if #targets == 0 then
		label = "(configure first)"
	elseif target then
		label = target.name
		hl = #targets > 1 and HL.Value or HL.Dim
	end
	r:item_begin()
	r:line2{ "  target", { fill=true }, { text=label, hl=hl } }
	r:item_end()
	if #targets > 1 then
		acts:set{
			{ key="<CR>", desc="pick",  action=function() state.dd_target = not state.dd_target end },
			{ key="x",    desc="unset", action=function() project.set_run_target(nil) end },
		}
		dropdown.render{
			state = state,
			open = "dd_target",
			choices = function() return targets end,
			text = function(t) return t.name end,
			on_pick = function(t, ctx)
				project.set_run_target(t.name)
				ctx.close()
			end,
		}
	end

	if not target then
		return
	end
	local input = (project.run.inputs or {})[target.name]
	local missing = input and vim.fn.filereadable(runner.input_path(project.root, input)) == 0
	r:item_begin()
	r:line2{
		"  input file",
		{ fill=true },
		{ text=input or "(none, typed)", hl=missing and HL.Error or input and HL.Value or HL.Dim },
	}
	r:item_end()
	acts:set{
		{ key="<CR>", desc="edit", action=function()
			vim.ui.input({
				prompt = target.name .. " input file: ",
				default = input or "",
				completion = "file",
			}, function(v)
				if not v then return end
				project.set_run_input(target.name,
					v ~= "" and utils.relative_to(project.root, runner.input_path(project.root, v)) or nil)
			end)
		end },
		{ key="x", desc="clear", action=function() project.set_run_input(target.name, nil) end },
	}
end

--- The lsp row: a deliberate, explicit start/stop rather than an autostart, so
--- it only fires once the config row above reads the way the user wants - see
--- cpp_project.clangd's header for why. No separate "restart": toggling is
--- start-if-not-running, stop-if-running, and starting again after a stop
--- already gets you a fresh client (vim.lsp.start reuses one only by
--- (name, root_dir), and stop() tears the old one down first) - a third
--- *lifecycle* state would be the same action with an extra name.
---
--- There IS a third *display* state, though: vim.lsp.start() doesn't block, so
--- clangd.running() stays false for the whole initialize handshake right after
--- starting - reading that as "stopped" would make the row silently flip back
--- to "start lsp" for however long clangd takes to come up, inviting a second,
--- redundant start. clangd.status() surfaces the in-between "starting" state
--- instead, still stoppable (cancels a client stuck mid-handshake).
---
--- Only rendered once project.build_dir() can produce something - not just
--- project.root - since that's the actual information clangd.start() needs
--- (project.has_config() alone isn't quite enough: build_dir() also guards on
--- project.root itself, which could in principle be nil while a stale config
--- lingers).
---@param r CMenu.Render
local function body_item_start_lsp(r)
	local status = clangd.status(project.root)
	local label = ({ stopped = "start lsp", starting = "lsp starting...", running = "stop lsp" })[status]
	r:item_begin()
	r:line2{{ text=status == "stopped" and ("+" .. label) or label, hl=HL.Action }}
	r:item_end()
	acts:set{
		{ key="<CR>", desc=status == "stopped" and "start" or "stop",
			action=function()
				if status == "stopped" then
					-- the row above is only rendered once build_dir() is non-nil
					-- (see this function's doc comment); by the time this can
					-- fire, that's already been true for a full render
					clangd.start(session.buf, project.root, assert(project.build_dir()))
				else
					clangd.stop(project.root)
				end
			end },
	}
end

--- One row per buffer attached to the project's clangd, under the lsp row -
--- the answer to "is this client actually serving the files I think it is",
--- which nothing else in the menu shows. <CR> jumps to the buffer, so the
--- list doubles as a project-file picker scoped to what clangd already knows.
---
--- Nothing is rendered while the client is stopped (clangd.buffers() is empty
--- then), so these rows appear and disappear with the row above them.
---
--- Paths are shown relative to the root, which is on screen a few rows up;
--- utils.relative_to leaves a buffer outside the root absolute, and that's
--- worth seeing rather than hiding - it means the client adopted a file the
--- project root doesn't cover.
---@param r CMenu.Render
---@param m CMenu.Float
local function body_items_lsp_buffers(r, m)
	for _, buf in ipairs(clangd.buffers(project.root)) do
		local name = vim.api.nvim_buf_get_name(buf)
		local segs = {
			"  ",
			{ text = name ~= "" and utils.relative_to(project.root, name) or "[No Name]" },
		}
		if buf == session.buf then
			segs[#segs + 1] = { fill = true }
			segs[#segs + 1] = { text = "current", hl = HL.Dim }
		end
		r:item_begin()
		r:line2(segs)
		r:item_end()
		acts:set{ key = "<CR>", desc = "open", action = function()
			-- deferred: the <CR> mapping re-renders the float after dispatch
			-- returns, which a closed float can't survive (its panes are gone).
			-- Scheduling puts the close *after* that render instead.
			vim.schedule(function()
				m:close()
				if vim.api.nvim_buf_is_valid(buf) then
					vim.api.nvim_set_current_buf(buf)
				end
			end)
		end }
	end
end

--- Visual-only scratch rows: every key combo cmake_menu.keyicon knows how to
--- render, bound to nops. Select one and read the footer to check the icons
--- (not wired into open()'s m:map, so most of these don't actually fire -
--- that's fine, these items exist to be looked at, not pressed). Split across
--- several rows (max 5 actions each) just so the footer hint doesn't get cut
--- off/wrap - not a general rule for other items. Remove once keyicon's
--- rendering has been eyeballed against the real terminal font.
---@param r CMenu.Render
local function body_item_keyicon_scratch(r)
	local nop = function() end

	r:item_begin()
	r:line2{{ text="(keyicon scratch 1)", hl=HL.Dim }}
	r:item_end()
	acts:set{
		{ key="<CR>",        desc="plain",      action=nop },
		{ key="<S-CR>",      desc="shift",      action=nop },
		{ key="<C-CR>",      desc="ctrl",       action=nop },
		{ key="<C-S-CR>",    desc="ctrl+shift", action=nop },
		{ key="x",           desc="letter",     action=nop },
	}

	r:item_begin()
	r:line2{{ text="(keyicon scratch 2)", hl=HL.Dim }}
	r:item_end()
	acts:set{
		{ key="<Tab>",       desc="tab",        action=nop },
		{ key="<S-Tab>",     desc="s-tab",      action=nop },
		{ key="<Esc>",       desc="esc",        action=nop },
		{ key="<BS>",        desc="bs",         action=nop },
		{ key="<Del>",       desc="del",        action=nop },
	}

	r:item_begin()
	r:line2{{ text="(keyicon scratch 3)", hl=HL.Dim }}
	r:item_end()
	acts:set{
		{ key="<Up>",        desc="up",         action=nop },
		{ key="<Down>",      desc="down",       action=nop },
		{ key="<Left>",      desc="left",       action=nop },
		{ key="<Right>",     desc="right",      action=nop },
		{ key="<Home>",      desc="home",       action=nop },
	}

	r:item_begin()
	r:line2{{ text="(keyicon scratch 4)", hl=HL.Dim }}
	r:item_end()
	acts:set{
		{ key="<End>",       desc="end",        action=nop },
		{ key="<PageUp>",    desc="pgup",       action=nop },
		{ key="<PageDown>",  desc="pgdn",       action=nop },
		{ key="<Space>",     desc="space",      action=nop },
		{ key="<M-x>",       desc="alt",        action=nop },
	}

	r:item_begin()
	r:line2{{ text="(keyicon scratch 5)", hl=HL.Dim }}
	r:item_end()
	acts:set{
		{ key="<D-a>",       desc="cmd",        action=nop },
	}
end

--- Candidate roots to override with: session.dir() and its ancestors, nearest
--- first. Recomputed each render (depends on session.buf), passed to the dropdown
--- as a function.
---@return string[]
local function root_candidates()
	local dirs = {}
	local dir = session.dir()
	while dir do
		dirs[#dirs + 1] = dir
		local parent = vim.fs.dirname(dir)
		if parent == dir then break end
		dir = parent
	end
	return dirs
end

----------------------------------------------------------------------------------------------------
-- render
----------------------------------------------------------------------------------------------------

---@param m CMenu.Float
local function render(m)
	tabs.render(m.header)

	-- body: a fresh render context per pass; actions rebind to it
	local r = render_mod.new(m.body)
	r.margin = "  "
	acts:begin(r)

	r:line("")
	r:item_begin()
	r:line2{
		{ text="source root" },
		{ fill=true },
		{
			text=project.root and vim.fn.fnamemodify(project.root, ":~") or "(unset)",
			hl=project.root and HL.Value or HL.Dim
		},
	}
	r:line2{
		"   ",
		{ text="found via", hl=HL.Dim },
		{ fill=true },
		{ text=utils.inspect(project.found_via or {}),
			hl=HL.Dim
		},
	}
	r:line2{
		"   ",
		{ text="path", hl=HL.Dim },
		{ fill=true },
		{
			text=vim.fn.fnamemodify(
				vim.api.nvim_buf_get_name(session.buf),
				":~:h"
			),
			hl=HL.Dim
		},
	}
	r:item_end()
	-- the source-root row is the expandable anchor; <CR> toggles its dropdown
	acts:set{ key = "<CR>", desc = "pick", action = function()
		state.dd_root = not state.dd_root
	end }
	-- "clear override" only makes sense when there's one to clear - a root that
	-- resolved via known_projects/marker-sniffing isn't a session override, and
	-- project.set_root(nil) against a non-override root would silently do
	-- nothing (there's nothing in cpp_project.session_roots to remove).
	if project.found_via and project.found_via.source == "session_roots" then
		acts:set{ key = "x", desc = "clear override", action = function()
			project.set_root(nil)
		end }
	end

	-- the expansion itself: candidate roots (state-dependent) + pick callback.
	-- render() also collapses the dropdown when state.sel steps off it, writing
	-- the (possibly-collapsed) open flag and the adjusted sel back into state.
	-- on_pick does the pick and closes the dropdown (the tab owns the flag).
	dropdown.render{
		state = state,
		open = "dd_root",
		choices = root_candidates,
		text = function(dir) return vim.fn.fnamemodify(dir, ":~") end,
		-- every choice is a terminal pick: set the root, collapse, back to the anchor
		on_pick = function(dir, ctx) project.set_root(dir); ctx.close() end,
	}

	if project.root then
		r:line("")
		body_item_config(r)
		if project.build_dir() then
			body_items_run(r, m)
			body_items_run_settings(r)
			r:line("")
			body_item_start_lsp(r)
			body_items_lsp_buffers(r, m)
		end
	end

	r:line("")
	body_item_keyicon_scratch(r)

	r:render()
	r:render_selection(state) -- clamps state.sel in place; footer reads the clamped value

	-- footer: the selected item's own actions, not a generic movement hint -
	-- j/k/tab are assumed known, so repeating them here added nothing.
	do
		local text = " " .. acts:hint(state.sel)
		m.footer:set_lines({ text })
		m.footer:hl(0, 0, { end_col = #text, hl_group = HL.Dim })
	end
end

----------------------------------------------------------------------------------------------------
-- open
----------------------------------------------------------------------------------------------------

function M.open()
	local m
	local function move(delta)
		state.sel = state.sel + delta
		m:render()
	end
	m = float.open{ render = render }
	m:map{
		{ lhs="j",      rhs=function() move(1) end },
		{ lhs="k",      rhs=function() move(-1) end },
		{ lhs="<Down>", rhs=function() move(1) end },
		{ lhs="<Up>",   rhs=function() move(-1) end },
		{ lhs="<CR>",   rhs=function() acts:dispatch(state.sel, "<CR>"); m:render() end },
		{ lhs="x",      rhs=function() acts:dispatch(state.sel, "x"); m:render() end },
		-- no m:render() after: the config item's <S-CR> handler switches tabs,
		-- which replaces this float outright (float.open is a singleton) - `m`
		-- is the old, now-closed one by the time dispatch returns.
		{ lhs="<S-CR>", rhs=function() acts:dispatch(state.sel, "<S-CR>") end },
		-- re-rendered like every other action: tracking re-resolves the root, so
		-- the "found via" row above is stale the moment it returns
		{ lhs="<C-s>",  rhs=function() track_project(); m:render() end },
	}
	m:map(tabs.mappings())
	return m
end

return M
