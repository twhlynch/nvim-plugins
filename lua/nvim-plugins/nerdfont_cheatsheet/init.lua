local M = {}

local DATA_URL = "https://raw.githubusercontent.com/ryanoasis/nerd-fonts/master/glyphnames.json"

local cache_file = vim.fn.stdpath("cache") .. "/nerdfont-picker.json"

local icons
local loading = false
local pending = {}

-- Convert upstream glyph metadata into picker entries.
local function parse_data(json)
	local data = vim.json.decode(json)
	local result = {}

	for name, entry in pairs(data) do
		if name ~= "METADATA" and type(entry) == "table" and type(entry.char) == "string" and type(entry.code) == "string" then
			local code = tonumber(entry.code, 16)

			if code then
				local id = name:match("^nfold%-") and name or "nf-" .. name

				result[#result + 1] = {
					text = string.format("%s %s %s", id, name, entry.code),
					id = id,
					name = name,
					glyph = entry.char,
					code = code,
					hex = entry.code,
				}
			end
		end
	end

	table.sort(result, function(a, b)
		return a.id < b.id
	end)

	return result
end

-- Load from cache, or download the upstream database.
local function load(callback)
	if icons then
		callback(icons)
		return
	end

	pending[#pending + 1] = callback

	if loading then
		return
	end

	loading = true

	local function done(result)
		loading = false
		icons = result

		local callbacks = pending
		pending = {}

		for _, cb in ipairs(callbacks) do
			cb(result)
		end
	end

	if vim.fn.filereadable(cache_file) == 1 then
		local contents = table.concat(vim.fn.readfile(cache_file), "\n")

		local ok, result = pcall(parse_data, contents)

		if ok and #result > 0 then
			done(result)
			return
		end
	end

	vim.notify("Downloading Nerd Font glyph database...")

	vim.fn.mkdir(vim.fn.fnamemodify(cache_file, ":h"), "p")

	vim.system({
		"curl",
		"-fsSL",
		"--max-time",
		"30",
		DATA_URL,
	}, { text = true }, function(result)
		vim.schedule(function()
			if result.code ~= 0 or not result.stdout then
				vim.notify("Failed to download Nerd Font database", vim.log.levels.ERROR)
				done(nil)
				return
			end

			local ok, parsed = pcall(parse_data, result.stdout)

			if not ok or #parsed == 0 then
				vim.notify("Failed to parse Nerd Font database", vim.log.levels.ERROR)
				done(nil)
				return
			end

			vim.fn.writefile(vim.split(result.stdout, "\n"), cache_file)

			vim.notify(("Loaded %d Nerd Font icons"):format(#parsed))

			done(parsed)
		end)
	end)
end

-- Convert pasted glyphs into hexadecimal search terms.
local function normalize_query(query)
	local result = {}

	for i = 0, vim.fn.strchars(query) - 1 do
		local char = vim.fn.strcharpart(query, i, 1)
		local cp = vim.fn.char2nr(char)

		if cp > 255 then
			result[#result + 1] = string.format("%x", cp)
		else
			result[#result + 1] = char
		end
	end

	return table.concat(result):lower()
end

-- Snacks formatter.
local function format_icon(item)
	return {
		{ item.glyph .. "  ", "SnacksPickerIcon" },
		{ item.id .. "  ", "SnacksPickerFile" },
		{ "U+" .. item.hex:upper(), "SnacksPickerComment" },
	}
end

function M.pick()
	if not Snacks or not Snacks.picker then
		vim.notify("Snacks Picker is not available", vim.log.levels.ERROR)
		return
	end

	local buf = vim.api.nvim_get_current_buf()
	local win = vim.api.nvim_get_current_win()
	local position = vim.api.nvim_win_get_cursor(win)
	local insert_mode = vim.api.nvim_get_mode().mode:match("^i") ~= nil

	load(function(database)
		if not database then
			return
		end

		Snacks.picker.pick({
			title = "Nerd Font Icons",
			layout = { hidden = { "preview" } },
			live = false,
			show_empty = true,
			notify = false,
			items = database,
			matcher = { fuzzy = true },
			filter = {
				transform = function(_, filter)
					filter.pattern = normalize_query(filter.pattern)
				end,
			},

			format = format_icon,

			confirm = function(picker, item)
				picker:close()

				if not item then
					return
				end

				if not vim.api.nvim_buf_is_valid(buf) then
					return
				end

				if not vim.api.nvim_win_is_valid(win) then
					return
				end

				vim.api.nvim_set_current_win(win)

				vim.api.nvim_buf_set_text(buf, position[1] - 1, position[2], position[1] - 1, position[2], {
					item.glyph,
				})

				vim.api.nvim_win_set_cursor(win, {
					position[1],
					position[2] + #item.glyph,
				})

				if insert_mode then
					vim.schedule(function()
						vim.cmd("startinsert")
					end)
				end
			end,
		})
	end)
end

function M.refresh()
	icons = nil
	vim.fn.delete(cache_file)
	M.pick()
end

function M.setup(opts)
	opts = opts or {}

	vim.keymap.set({ "i", "n" }, opts.key or "<C-.>", M.pick, { desc = "Nerd Font icon picker" })

	vim.api.nvim_create_user_command("NerdFontPicker", M.pick, {})

	vim.api.nvim_create_user_command("NerdFontRefresh", M.refresh, {})
end

return M
