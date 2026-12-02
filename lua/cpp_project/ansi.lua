-- cpp_project.ansi - colour codes in program output, shown as highlights.
--
-- cpp_project.runner writes output into a plain buffer (a terminal buffer
-- would break long lines), so nothing interprets the ANSI escape sequences that
-- compilers and ninja colour their messages with. This does: it strips every
-- escape sequence from the text and turns the SGR ones (ESC [ ... m) into
-- highlights on what follows them.
--
-- Output arrives in chunks that can end anywhere, even inside a sequence, so a
-- Parser keeps the current attributes and any unfinished sequence between
-- chunks.
--
--   local p = ansi.new()
--   local lines, marks = p:feed("\27[1;31merror\27[0m: x\n")
--   -- lines = { "error: x", "" }
--   -- marks = { { line = 1, col = 0, end_col = 5, hl = "CppAnsi_..." } }

local M = {}

-- xterm's first 16 colours, for when the colorscheme sets no terminal_color_N
local BASE16 = {
	"#000000", "#cd0000", "#00cd00", "#cdcd00", "#0000ee", "#cd00cd", "#00cdcd", "#e5e5e5",
	"#7f7f7f", "#ff0000", "#00ff00", "#ffff00", "#5c5cff", "#ff00ff", "#00ffff", "#ffffff",
}

--- Colour `n` of the 256-colour palette as "#rrggbb". 0-15 follow the
--- colorscheme's terminal colours, like nvim's own terminal does.
---@param n integer
---@return string
local function palette(n)
	if n < 16 then
		return vim.g["terminal_color_" .. n] or BASE16[n + 1]
	elseif n < 232 then
		n = n - 16
		local function c(v) return v == 0 and 0 or 55 + v * 40 end
		return ("#%02x%02x%02x"):format(c(math.floor(n / 36)), c(math.floor(n / 6) % 6), c(n % 6))
	end
	local v = 8 + (n - 232) * 10
	return ("#%02x%02x%02x"):format(v, v, v)
end

--- Apply one SGR parameter list to `a` (in place).
---@param a table attributes: fg, bg, bold, italic, underline, reverse
---@param params integer[]
local function sgr(a, params)
	local i = 1
	if #params == 0 then
		params = { 0 }
	end
	while i <= #params do
		local p = params[i]
		if p == 0 then
			for k in pairs(a) do a[k] = nil end
		elseif p == 1 then a.bold = true
		elseif p == 3 then a.italic = true
		elseif p == 4 then a.underline = true
		elseif p == 7 then a.reverse = true
		elseif p == 22 then a.bold = nil
		elseif p == 23 then a.italic = nil
		elseif p == 24 then a.underline = nil
		elseif p == 27 then a.reverse = nil
		elseif p >= 30 and p <= 37 then a.fg = palette(p - 30)
		elseif p >= 90 and p <= 97 then a.fg = palette(p - 90 + 8)
		elseif p == 39 then a.fg = nil
		elseif p >= 40 and p <= 47 then a.bg = palette(p - 40)
		elseif p >= 100 and p <= 107 then a.bg = palette(p - 100 + 8)
		elseif p == 49 then a.bg = nil
		elseif p == 38 or p == 48 then
			local key = p == 38 and "fg" or "bg"
			if params[i + 1] == 5 and params[i + 2] then
				a[key] = palette(params[i + 2])
				i = i + 2
			elseif params[i + 1] == 2 and params[i + 4] then
				a[key] = ("#%02x%02x%02x"):format(params[i + 2], params[i + 3], params[i + 4])
				i = i + 4
			end
		end
		i = i + 1
	end
end

local defined = {} ---@type table<string, true>

--- The highlight group for attributes `a`, defined on first use; nil when `a`
--- is plain text.
---@param a table
---@return string?
local function group(a)
	if next(a) == nil then
		return nil
	end
	local name = ("CppAnsi_%s_%s_%s%s%s%s"):format(
		(a.fg or "x"):gsub("#", ""), (a.bg or "x"):gsub("#", ""),
		a.bold and "b" or "", a.italic and "i" or "", a.underline and "u" or "", a.reverse and "r" or "")
	if not defined[name] then
		defined[name] = true
		vim.api.nvim_set_hl(0, name, {
			fg = a.fg, bg = a.bg, bold = a.bold, italic = a.italic, underline = a.underline, reverse = a.reverse,
		})
	end
	return name
end

-- groups are cleared with the rest on :colorscheme
vim.api.nvim_create_autocmd("ColorScheme", {
	group = vim.api.nvim_create_augroup("cpp_project.ansi", { clear = true }),
	callback = function() defined = {} end,
})

---@class CppProject.AnsiMark
---@field line integer   -- 1-based, into the lines feed() returned
---@field col integer    -- 0-based byte columns
---@field end_col integer
---@field hl string

---@class CppProject.AnsiParser
---@field attr table
---@field pending string  -- an escape sequence cut off at the end of the last chunk
local P = {}
P.__index = P

---@return CppProject.AnsiParser
function M.new()
	return setmetatable({ attr = {}, pending = "" }, P)
end

--- Strip the escape sequences out of `chunk` and say where each colour goes.
--- The first returned line continues the last line of the previous chunk; a
--- chunk ending in "\n" ends with an empty line, which the next one continues.
--- Carriage returns are dropped.
---@param chunk string
---@return string[] lines
---@return CppProject.AnsiMark[] marks
function P:feed(chunk)
	local s = self.pending .. chunk
	self.pending = ""
	local lines, marks = { "" }, {}
	local i, n = 1, #s
	local function put(text)
		if text == "" then return end
		local line = lines[#lines]
		local hl = group(self.attr)
		if hl then
			marks[#marks + 1] = { line = #lines, col = #line, end_col = #line + #text, hl = hl }
		end
		lines[#lines] = line .. text
	end
	while i <= n do
		local esc = s:find("[\27\r\n]", i)
		if not esc then
			put(s:sub(i))
			break
		end
		put(s:sub(i, esc - 1))
		local ch = s:sub(esc, esc)
		if ch == "\n" then
			lines[#lines + 1] = ""
			i = esc + 1
		elseif ch == "\r" then
			i = esc + 1
		else
			-- CSI: ESC [ params final; OSC: ESC ] ... BEL or ESC \; other: ESC + one char
			local nxt = s:sub(esc + 1, esc + 1)
			if nxt == "" then
				self.pending = s:sub(esc)
				break
			elseif nxt == "[" then
				local params, final_at = s:match("^([%d;:?]*)()[\64-\126]", esc + 2)
				if not final_at then
					if s:find("^[%d;:?]*$", esc + 2) then
						self.pending = s:sub(esc) -- cut off mid-sequence
					end
					i = s:find("^[%d;:?]*$", esc + 2) and n + 1 or esc + 2
				else
					if s:sub(final_at, final_at) == "m" then
						local list = {}
						for v in (params .. ";"):gmatch("([^;:]*)[;:]") do
							list[#list + 1] = tonumber(v) or 0
						end
						if params == "" then list = {} end
						sgr(self.attr, list)
					end
					i = final_at + 1
				end
			elseif nxt == "]" then
				local stop = s:find("\7", esc + 2, true) or select(2, s:find("\27\\", esc + 2, true))
				if not stop then
					self.pending = s:sub(esc)
					break
				end
				i = stop + 1
			else
				i = esc + 2
			end
		end
	end
	return lines, marks
end

return M
