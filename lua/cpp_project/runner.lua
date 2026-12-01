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
---@field configure string   -- the configure command, exactly as the Configure tab previews it

-- What each root last ran, offered as the default next time. In memory only.
local last_target = {} ---@type table<string, string>
local last_input = {} ---@type table<string, string>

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
	if old and vim.api.nvim_buf_is_valid(old) then
		vim.api.nvim_buf_delete(old, { force = true })
	end
	term.buf = buf
	vim.keymap.set("n", "q", function()
		if vim.api.nvim_buf_is_valid(buf) then
			vim.api.nvim_buf_delete(buf, { force = true }) -- also ends the job
		end
	end, { buffer = buf, nowait = true, desc = "close (stops the job)" })
	return buf
end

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
	-- a terminal job takes over the *current* buffer
	vim.api.nvim_set_current_win(term.win)
	local id
	id = vim.fn.jobstart(cmd, {
		term = true,
		cwd = root,
		on_exit = function(_, code)
			if term.job == id then
				term.job = nil
			end
			if opts.on_exit then
				-- out of the exit callback, where the terminal is still closing
				vim.schedule(function() opts.on_exit(code) end)
			end
		end,
	})
	if id <= 0 then
		notify("could not start: " .. cmd, vim.log.levels.ERROR)
		vim.api.nvim_set_current_win(before)
		return
	end
	term.job = id
	-- a terminal window only follows its output while the cursor is on the last line
	vim.cmd("normal! G")
	if opts.interactive then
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

--- Ask cmake to describe the targets the next time it generates. An empty
--- query file is the whole request (see cmake-file-api(7)); cmake answers it
--- from then on, so this is only ever needed once per build dir.
---@param build_dir string
local function request_targets(build_dir)
	local dir = api_dir(build_dir) .. "/query"
	vim.fn.mkdir(dir, "p")
	if vim.fn.filereadable(dir .. "/codemodel-v2") == 0 then
		vim.fn.writefile({}, dir .. "/codemodel-v2")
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

--- The executables cmake last generated for, or nil when it hasn't answered or
--- the project's CMakeLists.txt is newer than the answer (a target added since).
--- Only the root CMakeLists.txt counts; one in a subdirectory shows up after the
--- next build.
---@param root string
---@param build_dir string
---@return CppProject.Run.Target[]?
local function executables(root, build_dir)
	local dir = api_dir(build_dir) .. "/reply/"
	-- cmake names the index so that the newest sorts last
	local indexes = vim.fn.glob(dir .. "index-*.json", true, true)
	table.sort(indexes)
	local newest = indexes[#indexes]
	if not newest or vim.fn.getftime(root .. "/CMakeLists.txt") > vim.fn.getftime(newest) then
		return nil
	end
	local index = read_json(newest)
	if not index then
		return nil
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
			return out
		end
	end
	return nil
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

---@param p CppProject.Run.Project
---@return boolean
local function configured(p)
	return vim.fn.filereadable(p.build_dir .. "/CMakeCache.txt") == 1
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

--- Ask what to feed the program, then build `target` and run it.
---@param p CppProject.Run.Project
---@param target CppProject.Run.Target
local function ask_input_and_run(p, target)
	vim.ui.input({
		prompt = "input file (empty: type it): ",
		default = last_input[p.root] or "",
		completion = "file",
	}, function(v)
		if not v or busy() then
			return
		end
		last_target[p.root] = target.name
		last_input[p.root] = v

		local cmd = build_command(p) .. " --target " .. utils.shell_escape(target.name)
			.. " && " .. utils.shell_escape(target.path)
		if v ~= "" then
			local path = vim.fs.normalize(v)
			-- relative to the project first; completion offers paths relative to nvim's cwd
			if vim.fn.filereadable(p.root .. "/" .. path) == 1 then
				path = p.root .. "/" .. path
			else
				path = vim.fn.fnamemodify(path, ":p")
			end
			if vim.fn.filereadable(path) == 0 then
				notify("no such file: " .. path, vim.log.levels.ERROR)
				return
			end
			cmd = cmd .. " < " .. utils.shell_escape(path)
		end
		job(cmd, p.root, { interactive = v == "" })
	end)
end

---@param p CppProject.Run.Project
local function pick_target_and_run(p)
	local targets = executables(p.root, p.build_dir)
	if not targets or #targets == 0 then
		notify("no executable targets in " .. p.build_dir, vim.log.levels.WARN)
		return
	end
	if #targets == 1 then
		return ask_input_and_run(p, targets[1])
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
			ask_input_and_run(p, t)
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
	if configured(p) and executables(p.root, p.build_dir) then
		pick_target_and_run(p)
	else
		configure(p, function() pick_target_and_run(p) end)
	end
end

return M
