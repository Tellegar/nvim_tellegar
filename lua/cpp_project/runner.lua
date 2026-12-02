-- cpp_project.runner - configure, build and run the current project, in a
-- terminal split at the bottom.
--
-- UI-independent apart from that split: cmake_menu's rows are one caller, and
-- nothing here knows about the menu. A caller closes its own float first - the
-- split opens relative to the current window, which must not be a float.
--
-- Every entry point snapshots the project (root, build dir, commands) when it's
-- called. cpp_project.session holds *one* current project and moves as soon as
-- a file from another one is opened, so nothing that runs later - a job's exit,
-- a prompt's answer - may read it again.
--
-- One job at a time: starting another is refused while one is alive, rather
-- than killing a program the user may still be talking to. "q" in the split
-- closes it, and stops its job if it's still running.
--
-- Output goes to a plain buffer, exactly as written: a terminal buffer stores
-- what's on screen, so a line longer than the window comes back as several
-- lines. Only a program you type input into gets a terminal, which it needs.
-- Colours are kept (see env_colour) and shown as highlights (cpp_project.ansi).
--
-- Typing into a program puts the split in terminal mode, where every key goes
-- to the program. <Esc> leaves it (these programs read text, they don't need
-- the key), and so does the program ending, so "q" and window moves work.

local ansi = require("cpp_project.ansi")
local clangd = require("cpp_project.clangd")
local cmake = require("cpp_project.cmake")
local session = require("cpp_project.session")
local utils = require("utils")

local M = {}

local HEIGHT = 12

---@class CppProject.Run.Project
---@field buf integer        -- the buffer the user was in
---@field root string
---@field build_dir string   -- absolute
---@field run CppProject.RunSettings
---@field config CMake.Config -- what the configure command passes
---@field configure string   -- the configure command, exactly as the Configure tab previews it

-- The target last picked from the question, offered first the next time. In
-- memory only - the one to always use is session.run.target.
local last_target = {} ---@type table<string, string>

local function notify(msg, level)
	vim.notify("cmake: " .. msg, level or vim.log.levels.INFO)
end

--- The current project, frozen for the length of one action.
---@param buf integer
---@return CppProject.Run.Project? nil (with a message) when no config is picked
local function snapshot(buf)
	local build_dir = session.build_dir()
	if not build_dir then
		notify("no config picked", vim.log.levels.WARN)
		return
	end
	return {
		buf = buf,
		root = session.root,
		build_dir = build_dir,
		run = vim.deepcopy(session.run),
		config = session.command_config(),
		configure = cmake.command(session.command_config()),
	}
end

----------------------------------------------------------------------------------------------------
-- terminal split
----------------------------------------------------------------------------------------------------

local term = { buf = nil, win = nil, job = nil } ---@type { buf: integer?, win: integer?, job: integer? }

local function busy()
	if term.job then
		notify("a job is still running (q in its split stops it)", vim.log.levels.WARN)
		return true
	end
	return false
end

--- Show a fresh buffer in the split, reusing the window when it's still there.
--- Each job gets its own buffer since a terminal buffer can't be restarted.
---@return integer buf
local function open_split()
	local old = term.buf
	local buf = vim.api.nvim_create_buf(false, true)
	if term.win and vim.api.nvim_win_is_valid(term.win) then
		vim.api.nvim_win_set_buf(term.win, buf)
	else
		term.win = vim.api.nvim_open_win(buf, false, { split = "below", win = -1, height = HEIGHT })
	end
	-- output as it is: wrapped on screen only, nothing drawn into it
	for option, value in pairs({ wrap = true, linebreak = false, list = false, number = false,
		relativenumber = false, spell = false, signcolumn = "no" }) do
		vim.api.nvim_set_option_value(option, value, { win = term.win, scope = "local" })
	end
	if old and vim.api.nvim_buf_is_valid(old) then
		vim.api.nvim_buf_delete(old, { force = true })
	end
	term.buf = buf
	vim.keymap.set("n", "q", function()
		-- deleting a terminal buffer ends its job, a plain one's needs stopping
		if vim.b[buf].cmake_job then
			pcall(vim.fn.jobstop, vim.b[buf].cmake_job)
		end
		if vim.api.nvim_buf_is_valid(buf) then
			vim.api.nvim_buf_delete(buf, { force = true })
		end
	end, { buffer = buf, nowait = true, desc = "close (stops the job)" })
	vim.keymap.set("t", "<Esc>", [[<C-\><C-n>]], { buffer = buf, nowait = true, desc = "stop typing into the program" })
	return buf
end

local ns = vim.api.nvim_create_namespace("cpp_project.runner")
local parsers = {} ---@type table<integer, CppProject.AnsiParser>

--- Append a job's output to `buf`. `data` is what on_stdout hands over: its
--- items joined with "\n" are the chunk of output, the first continuing the
--- last line. Colour codes become highlights. A window showing the end keeps
--- showing it.
---@param buf integer
---@param data string[]
local function append(buf, data)
	if not vim.api.nvim_buf_is_valid(buf) then
		parsers[buf] = nil
		return
	end
	parsers[buf] = parsers[buf] or ansi.new()
	local lines, marks = parsers[buf]:feed(table.concat(data, "\n"))

	local follow = {}
	local last = vim.api.nvim_buf_line_count(buf)
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		if vim.api.nvim_win_get_cursor(win)[1] == last then
			follow[#follow + 1] = win
		end
	end
	local tail = #(vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or "")
	vim.bo[buf].modifiable = true
	-- set_text, not set_lines: replacing the last line would drop its highlights
	vim.api.nvim_buf_set_text(buf, last - 1, tail, last - 1, tail, lines)
	vim.bo[buf].modifiable = false
	for _, m in ipairs(marks) do
		local row = last - 1 + m.line - 1
		local shift = m.line == 1 and tail or 0
		vim.api.nvim_buf_set_extmark(buf, ns, row, m.col + shift, { end_col = m.end_col + shift, hl_group = m.hl })
	end
	for _, win in ipairs(follow) do
		vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
	end
end

--- Environment for a job that isn't in a terminal: still told to colour its
--- output. Compilers colour only when cmake passes them the flag, which it
--- does once CMAKE_COLOR_DIAGNOSTICS was set at a configure (and then keeps it
--- in the cache); ninja strips colours from a non-terminal unless forced.
local env_colour = {
	TERM = "dumb", -- no progress redraws, no cursor movement
	CLICOLOR_FORCE = "1",
	CMAKE_COLOR_DIAGNOSTICS = "ON",
}

---@class CppProject.Run.JobOpts
---@field interactive boolean?          -- focus the split and type into it
---@field on_exit fun(code: integer)?

--- Run `cmd` (a shell command) in the split, with the project root as cwd:
--- both a relative `-B` and `--preset` are resolved against cwd by cmake.
---@param cmd string
---@param root string
---@param opts CppProject.Run.JobOpts?
local function job(cmd, root, opts)
	opts = opts or {}
	local before = vim.api.nvim_get_current_win()
	local buf = open_split()
	local id
	local function on_exit(_, code)
		if term.job == id then
			term.job = nil
		end
		vim.schedule(function()
			if not opts.interactive then
				-- what a terminal would say
				append(buf, { "", "[Process exited " .. code .. "]" })
			elseif vim.api.nvim_get_current_buf() == buf and vim.fn.mode() == "t" then
				-- otherwise the next key would close the split, output and all
				vim.cmd.stopinsert()
			end
		end)
		if opts.on_exit then
			vim.schedule(function() opts.on_exit(code) end)
		end
	end

	if opts.interactive then
		-- a terminal job takes over the *current* buffer
		vim.api.nvim_set_current_win(term.win)
		id = vim.fn.jobstart(cmd, { term = true, cwd = root, on_exit = on_exit })
	else
		vim.bo[buf].modifiable = false
		local function out(_, data)
			vim.schedule(function() append(buf, data) end)
		end
		-- still a pty, so the program writes as it would to a terminal: line by
		-- line, its errors in order with the rest
		id = vim.fn.jobstart(cmd, { cwd = root, pty = true, env = env_colour,
			on_stdout = out, on_exit = on_exit })
	end
	if id <= 0 then
		notify("could not start: " .. cmd, vim.log.levels.ERROR)
		vim.api.nvim_set_current_win(before)
		return
	end
	term.job = id
	vim.b[buf].cmake_job = id
	if opts.interactive then
		-- a terminal window only follows its output while the cursor is on the last line
		vim.cmd("normal! G")
		vim.cmd.startinsert()
	elseif before ~= term.win and vim.api.nvim_win_is_valid(before) then
		vim.api.nvim_set_current_win(before)
	end
end

----------------------------------------------------------------------------------------------------
-- cmake file API: which executables does the project have
----------------------------------------------------------------------------------------------------

local function api_dir(build_dir)
	return build_dir .. "/.cmake/api/v1"
end

--- Ask cmake to describe the targets, and the files it read to get them, the
--- next time it generates. An empty query file is the whole request (see
--- cmake-file-api(7)); cmake answers it from then on, so this is only ever
--- needed once per build dir.
---@param build_dir string
local function request_targets(build_dir)
	local dir = api_dir(build_dir) .. "/query"
	vim.fn.mkdir(dir, "p")
	for _, kind in ipairs({ "codemodel-v2", "cmakeFiles-v1" }) do
		if vim.fn.filereadable(dir .. "/" .. kind) == 0 then
			vim.fn.writefile({}, dir .. "/" .. kind)
		end
	end
end

---@param path string
---@return table?
local function read_json(path)
	local ok, data = pcall(function()
		return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
	end)
	return ok and data or nil
end

---@class CppProject.Run.Target
---@field name string
---@field path string absolute path of the executable

--- The newest answer's index file, or nil when cmake hasn't answered.
---@param build_dir string
---@return string?
local function newest_index(build_dir)
	-- cmake names the index so that the newest sorts last
	local indexes = vim.fn.glob(api_dir(build_dir) .. "/reply/index-*.json", true, true)
	table.sort(indexes)
	return indexes[#indexes]
end

---@param path string
---@return number? seconds, with the fraction; nil when there's no such file
local function mtime(path)
	local st = vim.uv.fs_stat(path)
	return st and st.mtime.sec + st.mtime.nsec / 1e9 or nil
end

--- The project's own CMake files, as cmake listed them the last time it
--- generated: every CMakeLists.txt and included .cmake file, not cmake's own
--- modules nor ones it generated. Falls back to the root CMakeLists.txt when
--- cmake hasn't answered that question (yet).
---@param root string
---@param build_dir string
---@return string[]
local function cmake_inputs(root, build_dir)
	local dir = api_dir(build_dir) .. "/reply/"
	local newest = newest_index(build_dir)
	local index = newest and read_json(newest)
	for _, object in ipairs(index and index.objects or {}) do
		local files = object.kind == "cmakeFiles" and read_json(dir .. object.jsonFile)
		if files then
			local out = {}
			for _, input in ipairs(files.inputs or {}) do
				if not (input.isExternal or input.isCMake or input.isGenerated) then
					local path = input.path
					out[#out + 1] = vim.startswith(path, "/") and path or files.paths.source .. "/" .. path
				end
			end
			return out
		end
	end
	return { root .. "/CMakeLists.txt" }
end

--- Whether a CMake file of the project changed after cmake last generated the
--- build dir: a build would regenerate it by itself, but until then the target
--- list and clangd's compile database are out of date.
---@param root string
---@param build_dir string
---@return boolean
function M.cmake_files_changed(root, build_dir)
	local generated = math.max(
		mtime(newest_index(build_dir) or "") or 0,
		mtime(build_dir .. "/build.ninja") or 0,
		mtime(build_dir .. "/Makefile") or 0)
	for _, path in ipairs(cmake_inputs(root, build_dir)) do
		if (mtime(path) or 0) > generated then
			return true
		end
	end
	return false
end

--- Whether cmake's list of targets is current.
---@param p CppProject.Run.Project
---@return boolean
local function targets_current(p)
	return newest_index(p.build_dir) ~= nil and not M.cmake_files_changed(p.root, p.build_dir)
end

--- The executables cmake last generated for, sorted by name; empty when it
--- hasn't answered (see targets_current for whether that's still right).
---@param build_dir string
---@return CppProject.Run.Target[]
function M.executables(build_dir)
	local dir = api_dir(build_dir) .. "/reply/"
	local newest = newest_index(build_dir)
	local index = newest and read_json(newest)
	if not index then
		return {}
	end
	for _, object in ipairs(index.objects or {}) do
		local model = object.kind == "codemodel" and read_json(dir .. object.jsonFile)
		if model then
			local out = {}
			for _, ref in ipairs(model.configurations[1].targets) do
				local target = read_json(dir .. ref.jsonFile)
				if target and target.type == "EXECUTABLE" and target.artifacts then
					local path = target.artifacts[1].path
					if not vim.startswith(path, "/") then
						path = build_dir .. "/" .. path
					end
					out[#out + 1] = { name = target.name, path = path }
				end
			end
			table.sort(out, function(a, b) return a.name < b.name end)
			return out
		end
	end
	return {}
end

--- The target a Run would use without asking: the chosen one while it still
--- exists, else the only one.
---@param targets CppProject.Run.Target[]
---@param run CppProject.RunSettings
---@return CppProject.Run.Target?
function M.default_target(targets, run)
	for _, t in ipairs(targets) do
		if t.name == run.target then
			return t
		end
	end
	return #targets == 1 and targets[1] or nil
end

--- `input` as an absolute path: relative to the project first, then to nvim's
--- cwd, which is what command-line completion offers paths relative to.
---@param root string
---@param input string
---@return string
function M.input_path(root, input)
	local path = vim.fs.normalize(input)
	if vim.fn.filereadable(root .. "/" .. path) == 1 then
		return root .. "/" .. path
	end
	if vim.startswith(path, "/") or vim.fn.filereadable(path) == 1 then
		return vim.fn.fnamemodify(path, ":p")
	end
	return root .. "/" .. path -- doesn't exist (yet)
end

----------------------------------------------------------------------------------------------------
-- actions
----------------------------------------------------------------------------------------------------

---@param p CppProject.Run.Project
local function restart_clangd(p)
	clangd.restart(p.buf, p.root, p.build_dir)
end

--- After a configure there may be a compile database where there was none, so
--- this is also the moment clangd's autostart was waiting for.
---@param p CppProject.Run.Project
local function refresh_clangd(p)
	if clangd.status(p.root) ~= "stopped" then
		restart_clangd(p)
	elseif vim.fn.filereadable(p.build_dir .. "/compile_commands.json") == 1
		and vim.api.nvim_buf_is_valid(p.buf)
		and clangd.belongs_to(p.buf, p.root) then
		clangd.start(p.buf, p.root, p.build_dir)
	end
end

---@param p CppProject.Run.Project
---@param on_success fun()?
local function configure(p, on_success)
	request_targets(p.build_dir)
	job(p.configure, p.root, {
		on_exit = function(code)
			if code ~= 0 then
				return
			end
			refresh_clangd(p)
			if on_success then
				on_success()
			end
		end,
	})
end

--- `build_dir`'s CMakeCache.txt as name -> value, or nil when there is none.
---@param build_dir string
---@return table<string, string>?
local function read_cache(build_dir)
	local ok, lines = pcall(vim.fn.readfile, build_dir .. "/CMakeCache.txt")
	if not ok then
		return nil
	end
	local cache = {}
	for _, line in ipairs(lines) do
		local name, value = line:match("^([%w_%-]+):[%w]+=(.*)$")
		if name then
			cache[name] = value
		end
	end
	return cache
end

--- Whether the cache holds `want` for a variable: as is, or as the path a
--- program name or relative path resolves to (CMAKE_CXX_COMPILER=clang++ is
--- cached as /usr/bin/clang++).
---@param have string?
---@param want string
---@return boolean
local function same_value(have, want)
	if have == nil then
		return false
	end
	if have == want then
		return true
	end
	local exe = vim.fn.exepath(want)
	return (exe ~= "" and vim.fs.normalize(exe) == have)
end

--- Whether `build_dir` was configured, and with `config`'s settings:
---   "none"  - never configured
---   "stale" - configured, but the generator or a -D value differs from the
---             config now (edited in the Configure tab since), or a CMake file
---             of the project changed after cmake last generated
---   "ok"
--- Values a preset supplies aren't compared; cmake re-reads the preset itself.
---@param root string
---@param build_dir string
---@param config CMake.Config as session.command_config() gives it
---@return "none"|"stale"|"ok"
function M.configure_state(root, build_dir, config)
	local cache = read_cache(build_dir)
	if not cache then
		return "none"
	end
	if config.generator and cache.CMAKE_GENERATOR ~= config.generator then
		return "stale"
	end
	for _, d in ipairs(config.defines or {}) do
		if not same_value(cache[d.name], d.value) then
			return "stale"
		end
	end
	if M.cmake_files_changed(root, build_dir) then
		return "stale"
	end
	return "ok"
end

---@param p CppProject.Run.Project
---@return boolean
local function configured(p)
	return M.configure_state(p.root, p.build_dir, p.config) == "ok"
end

---@param p CppProject.Run.Project
---@return string
local function build_command(p)
	return "cmake --build " .. utils.shell_escape(p.build_dir)
end

--- Configure with the current config.
---@param buf integer
function M.configure(buf)
	local p = not busy() and snapshot(buf)
	if p then
		configure(p)
	end
end

--- Build every target, configuring first if that hasn't happened yet.
---@param buf integer
function M.build(buf)
	local p = not busy() and snapshot(buf)
	if not p then
		return
	end
	local function build()
		job(build_command(p), p.root, {
			on_exit = function(code)
				if code == 0 then
					restart_clangd(p)
				end
			end,
		})
	end
	if configured(p) then
		build()
	else
		configure(p, build)
	end
end

--- A target's working directory as an absolute path.
---@param root string
---@param settings CppProject.TargetSettings
---@return string
function M.cwd_path(root, settings)
	local cwd = settings.cwd and vim.fs.normalize(settings.cwd)
	if not cwd then
		return root
	end
	return vim.startswith(cwd, "/") and cwd or vim.fs.normalize(root .. "/" .. cwd)
end

--- Where `settings` take stdin from. Kept apart from the file and the text
--- themselves, so switching between an example and the real input loses neither.
---@param settings CppProject.TargetSettings
---@return "typed"|"file"|"text"
function M.input_source(settings)
	return settings.input_from or (settings.input and "file" or "typed")
end

--- The commands a Run chains with `&&`: build the target, then run it with its
--- settings. Also what the Target tab previews, where `text_path` (the file a
--- Run writes the input text to) isn't known yet.
---@param root string
---@param build_dir string
---@param target CppProject.Run.Target
---@param settings CppProject.TargetSettings
---@param text_path string?
---@return string[]
function M.run_commands(root, build_dir, target, settings, text_path)
	local out = {
		"cmake --build " .. utils.shell_escape(build_dir) .. " --target " .. utils.shell_escape(target.name),
	}
	if settings.cwd then
		out[#out + 1] = "cd " .. utils.shell_escape(M.cwd_path(root, settings))
	end
	local parts = {}
	for _, v in ipairs(settings.env or {}) do
		parts[#parts + 1] = v.name .. "=" .. utils.shell_escape(v.value)
	end
	parts[#parts + 1] = utils.shell_escape(target.path)
	parts[#parts + 1] = settings.args
	local source = M.input_source(settings)
	if source == "file" and settings.input then
		parts[#parts + 1] = "< " .. utils.shell_escape(M.input_path(root, settings.input))
	elseif source == "text" then
		parts[#parts + 1] = "< " .. (text_path and utils.shell_escape(text_path) or "<input text>")
	end
	out[#out + 1] = table.concat(parts, " ")
	return out
end

--- Build `target` and run it with its settings.
---@param p CppProject.Run.Project
---@param target CppProject.Run.Target
local function run_target(p, target)
	if busy() then
		return
	end
	local settings = (p.run.targets or {})[target.name] or {}
	local source = M.input_source(settings)
	if source == "file" and not settings.input then
		notify(target.name .. ": no input file set", vim.log.levels.ERROR)
		return
	end
	if source == "file" and vim.fn.filereadable(M.input_path(p.root, settings.input)) == 0 then
		notify("no such input file: " .. M.input_path(p.root, settings.input), vim.log.levels.ERROR)
		return
	end
	if vim.fn.isdirectory(M.cwd_path(p.root, settings)) == 0 then
		notify("no such working dir: " .. M.cwd_path(p.root, settings), vim.log.levels.ERROR)
		return
	end
	-- the text goes to the program the same way a file does; nvim removes its
	-- temp dir on exit
	local text_path
	-- "" is input with nothing in it: an empty file, not one empty line
	local lines = (settings.input_text or "") ~= "" and vim.split(settings.input_text, "\n") or {}
	if source == "text" then
		text_path = vim.fn.tempname()
		vim.fn.writefile(lines, text_path)
	end
	local commands = M.run_commands(p.root, p.build_dir, target, settings, text_path)
	-- a line where the program starts: without it, one waiting for typed input
	-- looks like a build that never finishes
	local banner = ({
		file = "-- " .. target.name .. " < " .. (settings.input or "") .. " --",
		text = "-- " .. target.name .. " < input text (" .. #lines .. (#lines == 1 and " line" or " lines") .. ") --",
		typed = "-- " .. target.name .. ": type its input, Ctrl+D to end, Esc to stop typing --",
	})[source]
	table.insert(commands, #commands, "printf '\\n%s\\n' " .. utils.shell_escape(banner))
	local cmd = table.concat(commands, " && ")
	job(cmd, p.root, { interactive = source == "typed" })
end

---@param p CppProject.Run.Project
local function pick_target_and_run(p)
	local targets = M.executables(p.build_dir)
	if #targets == 0 then
		notify("no executable targets in " .. p.build_dir, vim.log.levels.WARN)
		return
	end
	local target = M.default_target(targets, p.run)
	if target then
		return run_target(p, target)
	end
	-- last one first, so a repeated run is the first choice
	table.sort(targets, function(a, b)
		local last = last_target[p.root]
		if (a.name == last) ~= (b.name == last) then
			return a.name == last
		end
		return a.name < b.name
	end)
	vim.ui.select(targets, {
		prompt = "run target:",
		format_item = function(t) return t.name end,
	}, function(t)
		if t then
			last_target[p.root] = t.name
			run_target(p, t)
		end
	end)
end

--- Build one executable and run it. Configures first when cmake hasn't told us
--- the current targets: never configured, configured outside nvim, or
--- CMakeLists.txt edited since.
---@param buf integer
function M.run(buf)
	local p = not busy() and snapshot(buf)
	if not p then
		return
	end
	if configured(p) and targets_current(p) then
		pick_target_and_run(p)
	else
		configure(p, function() pick_target_and_run(p) end)
	end
end

return M
