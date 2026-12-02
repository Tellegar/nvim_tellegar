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
--   dd_input  - expansion bool for the input-source dropdown
--   shown     - name of the target shown, per root
local state = {
	sel = 1,
	dd_target = false,
	dd_input = false,
	shown = {}, ---@type table<string, string>
}
local acts = actions.new()
local set_source_after
local edit_field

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
---@field prompt string?                                     -- default: label
---@field key "args"|"input"|"cwd"
---@field unset string                                       -- shown when not set
---@field completion string?
---@field store (fun(v: string): string)?                    -- typed value -> stored value
---@field missing (fun(s: CppProject.TargetSettings): boolean)? -- set, but points at nothing
---@field after (fun(s: CppProject.TargetSettings, v: string?, was: string))? -- after a set or clear; `was` is the input source before it

--- Setting the file or the text makes it the input; clearing the one in use
--- goes back to typing it.
---@param s CppProject.TargetSettings
---@param source "file"|"text"
---@param v string? the new value, nil when cleared
---@param was string the input source before
set_source_after = function(s, source, v, was)
	if v then
		s.input_from = source
	elseif was == source then
		s.input_from = "typed"
	end
end

---@type table<string, CMenu.TargetField>
local FIELDS = {
	args = { label="arguments", key="args", unset="(none)" },
	input = { label="  file", prompt="input file", key="input", unset="(none)", completion="file",
		store = function(v) return utils.relative_to(project.root, runner.input_path(project.root, v)) end,
		missing = function(s) return vim.fn.filereadable(runner.input_path(project.root, s.input)) == 0 end,
		after = function(s, v, was) set_source_after(s, "file", v, was) end },
	cwd = { label="working dir", key="cwd", unset="(project root)", completion="dir",
		store = function(v) return utils.relative_to(project.root, runner.cwd_path(project.root, { cwd = v })) end,
		missing = function(s) return vim.fn.isdirectory(runner.cwd_path(project.root, s)) == 0 end },
}

---@param name string target
---@param field CMenu.TargetField
---@param v string? nil clears it
local function set_field(name, field, v)
	project.edit_target(name, function(s)
		local was = runner.input_source(s)
		s[field.key] = v
		if field.after then
			field.after(s, v, was)
		end
	end)
end

--- Ask for `field`'s new value; entering nothing clears it.
---@param name string target
---@param field CMenu.TargetField
---@param value string? the current value, offered for editing
edit_field = function(name, field, value)
	vim.ui.input({
		prompt = name .. " " .. (field.prompt or field.label) .. ": ",
		default = value or "",
		completion = field.completion,
	}, function(v)
		if not v then return end
		v = vim.trim(v)
		if v == "" then
			set_field(name, field, nil)
		else
			set_field(name, field, field.store and field.store(v) or v)
		end
	end)
end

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

	acts:set{
		{ key="<CR>", desc="edit", action=function() edit_field(name, field, value) end },
		{ key="x", desc="clear", action=function() set_field(name, field, nil) end },
	}
end

--- Edit `name`'s input text in a buffer at the bottom: ":w" keeps it (and makes
--- it the input), ":q" leaves. Saving it empty keeps an empty input, which a
--- program sees differently from typed input; only "x" on the row removes it. A buffer rather than a prompt, since the usual
--- input is several lines pasted in.
---@param m CMenu.Float
---@param name string target
local function edit_input_text(m, name)
	local root = project.root
	local bufname = "cmake_menu://" .. name .. "/input"
	vim.schedule(function()
		m:close()
		local buf = vim.fn.bufnr(bufname)
		if buf == -1 then
			buf = vim.api.nvim_create_buf(false, false)
			vim.api.nvim_buf_set_name(buf, bufname)
			vim.bo[buf].buftype = "acwrite"
			vim.bo[buf].bufhidden = "wipe"
			vim.bo[buf].swapfile = false
			local text = project.target_settings(name).input_text
			vim.api.nvim_buf_set_lines(buf, 0, -1, false, (text or "") ~= "" and vim.split(text, "\n") or {})
			vim.bo[buf].modified = false
			vim.api.nvim_create_autocmd("BufWriteCmd", {
				buffer = buf,
				callback = function()
					-- the session follows whichever project was opened last
					if project.root ~= root then
						vim.notify("cmake_menu: " .. root .. " isn't the current project any more, not saved",
							vim.log.levels.ERROR)
						return
					end
					local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
					-- an empty buffer still has one line
					if #lines == 1 and lines[1] == "" then
						lines = {}
					end
					project.edit_target(name, function(s)
						local was = runner.input_source(s)
						s.input_text = table.concat(lines, "\n")
						set_source_after(s, "text", s.input_text, was)
					end)
					vim.bo[buf].modified = false
					vim.notify(("cmake_menu: %s input text saved, %s"):format(name,
						#lines == 0 and "empty" or #lines .. (#lines == 1 and " line" or " lines")))
				end,
			})
		end
		local win = vim.fn.bufwinid(buf)
		if win == -1 then
			win = vim.api.nvim_open_win(buf, true, { split = "below", win = -1, height = 12 })
		end
		vim.api.nvim_set_current_win(win)
	end)
end

--- Where stdin comes from, and the file and the text it can come from. Both are
--- kept whichever is in use, so the puzzle's example and the real input can
--- sit side by side.
---@param r CMenu.Render
---@param m CMenu.Float
---@param name string target
local function body_items_input(r, m, name)
	local settings = project.target_settings(name)
	local source = runner.input_source(settings)
	r:item_begin()
	r:line2{ "input", { fill=true }, { text=source, hl=source == "typed" and HL.Dim or HL.Value } }
	r:item_end()
	acts:set{ key="<CR>", desc="pick", action=function() state.dd_input = not state.dd_input end }
	dropdown.render{
		state = state,
		open = "dd_input",
		choices = function() return { "typed", "file", "text" } end,
		tag = function(c) return c == source and "in use" or nil end,
		on_pick = function(c, ctx)
			ctx.close()
			-- a file or text that isn't there yet is asked for, and becomes the
			-- input once it's set (see set_source_after)
			if c == "file" and not settings.input then
				return edit_field(name, FIELDS.input, nil)
			elseif c == "text" and not settings.input_text then
				return edit_input_text(m, name)
			end
			project.edit_target(name, function(s) s.input_from = c end)
		end,
	}

	body_item_field(r, name, FIELDS.input)

	local text = settings.input_text
	local count = (text or "") ~= "" and #vim.split(text, "\n") or 0
	local shown = "(none)"
	if text then
		shown = count == 0 and "empty" or count .. (count == 1 and " line" or " lines")
	end
	r:item_begin()
	r:line2{ "  text", { fill=true }, { text=shown, hl=text and HL.Value or HL.Dim } }
	r:item_end()
	acts:set{
		{ key="<CR>", desc="edit", action=function() edit_input_text(m, name) end },
		{ key="x", desc="clear", action=function()
			project.edit_target(name, function(s)
				local was = runner.input_source(s)
				s.input_text = nil
				set_source_after(s, "text", nil, was)
			end)
		end },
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
	body_item_field(r, target.name, FIELDS.args)
	body_items_input(r, m, target.name)
	body_item_field(r, target.name, FIELDS.cwd)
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
