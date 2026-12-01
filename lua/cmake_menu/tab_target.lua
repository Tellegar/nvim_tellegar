--- cmake_menu.tab_target — the "Target" tab: how each executable is run.
---
--- Settings are per target and live in cpp_project.session (run.targets); every
--- edit goes through session.edit_target(), which saves it when the project is
--- tracked. cpp_project.runner is what uses them, and what builds the command
--- previewed at the bottom, so the preview is what Run runs.
---
--- The target row picks which target is *shown* here. Which one Run uses is a
--- separate choice (the Project tab's target row, or <S-CR> here), so a target
--- can be set up without switching to it.

local HL = require("cmake_menu.hl")
local actions = require("cmake_menu.actions")
local dropdown = require("cmake_menu.dropdown")
local float = require("cmake_menu.float")
local project = require("cpp_project.session")
local render_mod = require("cmake_menu.render")
local runner = require("cpp_project.runner")
local tabs = require("cmake_menu.tabs")
local utils = require("utils")

local M = {}

-- Tab state, passed by reference into the dropdown (see cmake_menu.dropdown).
--   sel       - current selection index
--   dd_target - expansion bool for the target dropdown
--   shown     - name of the target shown, per root
local state = {
	sel = 1,
	dd_target = false,
	shown = {}, ---@type table<string, string>
}
local acts = actions.new()

--- The target to show: the one picked here, else the one Run uses, else the first.
---@param targets CppProject.Run.Target[]
---@return CppProject.Run.Target
local function shown_target(targets)
	for _, t in ipairs(targets) do
		if t.name == state.shown[project.root] then
			return t
		end
	end
	return runner.default_target(targets, project.run) or targets[1]
end

----------------------------------------------------------------------------------------------------
-- body items
----------------------------------------------------------------------------------------------------

---@param r CMenu.Render
---@param targets CppProject.Run.Target[]
---@param target CppProject.Run.Target
local function body_item_target(r, targets, target)
	local default = runner.default_target(targets, project.run)
	local function tag_of(t)
		return default and t.name == default.name and "run target" or nil
	end
	r:item_begin()
	r:line2{
		"target",
		{ fill=true },
		{ text=tag_of(target) and "run target  " or "", hl=HL.Dim },
		{ text=target.name, hl=HL.Value },
	}
	r:item_end()
	if #targets == 1 then
		return
	end
	acts:set{
		{ key="<CR>",   desc="pick", action=function() state.dd_target = not state.dd_target end },
		{ key="<S-CR>", desc="make run target", action=function() project.set_run_target(target.name) end },
	}
	dropdown.render{
		state = state,
		open = "dd_target",
		choices = function() return targets end,
		text = function(t) return t.name end,
		tag = tag_of,
		on_pick = function(t, ctx)
			state.shown[project.root] = t.name
			ctx.close()
		end,
	}
end

--- One single-valued setting: <CR> edits it, "x" clears it, and so does
--- entering nothing.
---@class CMenu.TargetField
---@field label string
---@field key "args"|"input"|"cwd"
---@field unset string                                       -- shown when not set
---@field completion string?
---@field store (fun(v: string): string)?                    -- typed value -> stored value
---@field missing (fun(s: CppProject.TargetSettings): boolean)? -- set, but points at nothing

---@type CMenu.TargetField[]
local FIELDS = {
	{ label="arguments", key="args", unset="(none)" },
	{ label="input file", key="input", unset="(none, typed)", completion="file",
		store = function(v) return utils.relative_to(project.root, runner.input_path(project.root, v)) end,
		missing = function(s) return vim.fn.filereadable(runner.input_path(project.root, s.input)) == 0 end },
	{ label="working dir", key="cwd", unset="(project root)", completion="dir",
		store = function(v) return utils.relative_to(project.root, runner.cwd_path(project.root, { cwd = v })) end,
		missing = function(s) return vim.fn.isdirectory(runner.cwd_path(project.root, s)) == 0 end },
}

---@param r CMenu.Render
---@param name string target
---@param field CMenu.TargetField
local function body_item_field(r, name, field)
	local settings = project.target_settings(name)
	local value = settings[field.key]
	local hl = HL.Dim
	if value then
		hl = field.missing and field.missing(settings) and HL.Error or HL.Value
	end
	r:item_begin()
	r:line2{ field.label, { fill=true }, { text=value or field.unset, hl=hl } }
	r:item_end()

	local function set(v)
		project.edit_target(name, function(s) s[field.key] = v end)
	end
	acts:set{
		{ key="<CR>", desc="edit", action=function()
			vim.ui.input({
				prompt = name .. " " .. field.label .. ": ",
				default = value or "",
				completion = field.completion,
			}, function(v)
				if not v then return end
				v = vim.trim(v)
				if v == "" then
					set(nil)
				else
					set(field.store and field.store(v) or v)
				end
			end)
		end },
		{ key="x", desc="clear", action=function() set(nil) end },
	}
end

--- Set one environment variable, replacing it if it's already there.
---@param name string target
---@param var string
---@param value string
---@return boolean added
local function env_set(name, var, value)
	local added = false
	project.edit_target(name, function(s)
		s.env = s.env or {}
		for _, e in ipairs(s.env) do
			if e.name == var then
				e.value = value
				return
			end
		end
		s.env[#s.env + 1] = { name = var, value = value }
		added = true
	end)
	return added
end

---@param r CMenu.Render
---@param name string target
local function body_items_env(r, name)
	r:line2{{ text="Environment:", hl=HL.Heading }}
	for i, e in ipairs(project.target_settings(name).env or {}) do
		r:item_begin()
		r:line2{ " ", e.name, { fill=true }, { text=e.value, hl=HL.Value } }
		r:item_end()
		acts:set{
			{ key="<CR>", desc="edit", action=function()
				vim.ui.input({ prompt = e.name .. " = ", default = e.value }, function(v)
					if not v then return end
					env_set(name, e.name, v)
				end)
			end },
			{ key="x", desc="remove", action=function()
				project.edit_target(name, function(s) table.remove(s.env, i) end)
			end },
		}
	end
	r:item_begin()
	r:line2{{ text="+Add variable", hl=HL.Action }}
	r:item_end()
	acts:set{
		{ key="<CR>", desc="add", action=function()
			vim.ui.input({ prompt = "NAME=VALUE: " }, function(v)
				if not v or v == "" then return end
				-- the name goes into the command unquoted, so only a real one will do
				local var, value = v:match("^%s*([%a_][%w_]*)=(.*)$")
				if not var then
					vim.notify("cmake_menu: expected NAME=VALUE, got: " .. v, vim.log.levels.ERROR)
					return
				end
				if env_set(name, var, value) then
					state.sel = state.sel + 1 -- stay on this row
				end
			end)
		end },
	}
end

---@param r CMenu.Render
---@param target CppProject.Run.Target
local function body_item_command_preview(r, target)
	local commands = runner.run_commands(project.root, assert(project.build_dir()), target,
		project.target_settings(target.name))
	r:item_begin()
	for i, c in ipairs(commands) do
		r:line2{{ text=i < #commands and c .. " &&" or c, hl=HL.Dim }}
	end
	r:item_end()
	acts:set{
		{ key="<C-c>", desc="copy", action=function()
			vim.fn.setreg("+", table.concat(commands, " && "))
			vim.notify("cmake_menu: copied command to clipboard", vim.log.levels.INFO)
		end },
	}
end

----------------------------------------------------------------------------------------------------
-- render
----------------------------------------------------------------------------------------------------

---@param m CMenu.Float
local function render(m)
	tabs.render(m.header)

	local r = render_mod.new(m.body)
	r.margin = "  "
	acts:begin(r)
	r:line("")

	local build_dir = project.build_dir()
	local targets = build_dir and runner.executables(build_dir) or {}
	if #targets == 0 then
		-- nothing selectable, like the Configure tab without a config
		r:line2{{ text = build_dir and "no known targets: Configure in the Project tab first"
			or "pick a cmake preset or set a build dir in the Project tab first", hl=HL.Dim }}
		r:render()
		local text = " tab/S-tab switch   q quit"
		m.footer:set_lines({ text })
		m.footer:hl(0, 0, { end_col = #text, hl_group = HL.Dim })
		return
	end

	local target = shown_target(targets)
	body_item_target(r, targets, target)
	r:line("")
	for _, field in ipairs(FIELDS) do
		body_item_field(r, target.name, field)
	end
	r:line("")
	body_items_env(r, target.name)
	r:line("")
	body_item_command_preview(r, target)

	r:render()
	r:render_selection(state)

	local text = " " .. acts:hint(state.sel)
	m.footer:set_lines({ text })
	m.footer:hl(0, 0, { end_col = #text, hl_group = HL.Dim })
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
		{ lhs="<S-CR>", rhs=function() acts:dispatch(state.sel, "<S-CR>"); m:render() end },
		{ lhs="x",      rhs=function() acts:dispatch(state.sel, "x"); m:render() end },
		{ lhs="<C-c>",  rhs=function() acts:dispatch(state.sel, "<C-c>") end },
	}
	m:map(tabs.mappings())
	return m
end

return M
