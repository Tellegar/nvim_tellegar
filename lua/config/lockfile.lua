-- Two lockfiles, so that trying out plugin updates never dirties the repo:
-- * live:   stdpath("state")/lazy-lock.json, what this machine has installed.
--           lazy.nvim writes it on every install/update/clean. Not in git.
-- * proven: lazy-lock.json in this repo, the pins to roll back to and to share
--           with the other machines. Changes only through :LockSave.
--
-- :LockSave     live -> proven (then commit it)
-- :LockRestore  proven -> live, and checks the plugins out at those pins
--
-- Used by config/lazy.lua, which passes M.live to lazy.nvim.
local M = {}

M.live = vim.fn.stdpath("state") .. "/lazy-lock.json"
M.proven = vim.fn.stdpath("config") .. "/lazy-lock.json"

-- Copies a lockfile; refuses one that isn't valid JSON (e.g. conflict markers).
---@param from string
---@param to string
---@return boolean ok
local function copy(from, to)
	local function fail(why)
		vim.notify("lockfile: " .. from .. " not copied: " .. why, vim.log.levels.ERROR)
		return false
	end
	local f, err = io.open(from, "rb")
	if not f then
		return fail(err)
	end
	local data = f:read("*a")
	f:close()
	if not pcall(vim.json.decode, data) then
		return fail("not valid JSON")
	end
	vim.fn.mkdir(vim.fn.fnamemodify(to, ":h"), "p")
	local out, out_err = io.open(to, "wb")
	if not out then
		return fail(out_err)
	end
	out:write(data)
	out:close()
	return true
end

-- Call before lazy's setup: a machine without a live lockfile starts from the proven pins.
function M.setup()
	if not vim.uv.fs_stat(M.live) and vim.uv.fs_stat(M.proven) then
		copy(M.proven, M.live)
	end

	vim.api.nvim_create_user_command("LockSave", function()
		if copy(M.live, M.proven) then
			vim.notify("Installed plugin pins saved to " .. M.proven)
		end
	end, { desc = "Record the installed plugin pins in the repo's lockfile" })

	vim.api.nvim_create_user_command("LockRestore", function()
		if copy(M.proven, M.live) then
			-- lazy reads its lockfile once per session; make it read the new one
			require("lazy.manage.lock")._loaded = false
			require("lazy").restore()
		end
	end, { desc = "Check plugins out at the repo's lockfile pins" })
end

return M
