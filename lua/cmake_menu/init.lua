-- cmake_menu - the menu's single entry point (the command/keybind target).
--
-- open() captures the session once (the buffer the user was in, its resolved
-- source root) and then hands off to the tab layer. Everything downstream -
-- tab switching, each tab_*'s render - reads from cmake_menu.session and never
-- re-captures, so buf 0 becoming the float's buffer can't corrupt the state.
--
-- It only ever opens when asked to. Setting a project up in the background is
-- cpp_project.clangd's autostart, which needs no menu.

local session = require("cmake_menu.session")

local M = {}

--- Open the menu at `tab` (default the first tab), for `bufnr` (default the
--- current buffer) - see cmake_menu.session.capture for why a caller driven
--- by an event's own buffer should pass it explicitly.
---@param tab string? tab name, e.g. "Project"
---@param bufnr integer?
function M.open(tab, bufnr)
	-- capture() resolves through cpp_project.session, which re-reads the store
	-- on the way: opening the menu reflects another instance's saves or
	-- removals, not this session's first read of the file.
	session.capture(bufnr)
	require("cmake_menu.tabs").open(tab or "Project")
end

return M
