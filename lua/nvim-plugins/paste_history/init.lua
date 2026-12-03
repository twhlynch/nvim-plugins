local M = {}

local options = {
	key = "<leader><A-p>",
	max = 100,
}

local history = {}

local function record()
	local event = vim.v.event
	local regcontents = event.regcontents

	if event.regname == "_" or type(regcontents) ~= "table" or #regcontents == 0 then
		return
	end

	local contents = vim.deepcopy(regcontents)

	if table.concat(contents, "\n") == "" then
		return
	end

	-- move duplicates to the front
	for i = #history, 1, -1 do
		if history[i].regtype == event.regtype and vim.deep_equal(history[i].contents, contents) then
			table.remove(history, i)
		end
	end

	table.insert(history, 1, {
		contents = contents,
		regtype = event.regtype,
		filetype = vim.bo.filetype,
	})

	while #history > options.max do
		table.remove(history)
	end
end

function M.pick()
	if not Snacks or not Snacks.picker then
		vim.notify("Snacks Picker is not available", vim.log.levels.ERROR)
		return
	end

	if #history == 0 then
		vim.notify("Paste history is empty", vim.log.levels.INFO)
		return
	end

	local win = vim.api.nvim_get_current_win()
	local buf = vim.api.nvim_get_current_buf()
	local items = {}

	for _, entry in ipairs(history) do
		local text = table.concat(entry.contents, "\n")

		items[#items + 1] = {
			text = text:gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t"),
			entry = entry,
			preview = { text = text, ft = entry.filetype },
		}
	end

	Snacks.picker.pick({
		title = "Paste History",
		items = items,
		format = "text",
		preview = "preview",
		sort = { fields = { "score:desc", "idx" } },

		confirm = function(picker, item)
			picker:close()

			if not item then
				return
			end

			vim.schedule(function()
				if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
					return
				end

				if not vim.bo[buf].modifiable then
					vim.notify("Cannot paste into an unmodifiable buffer", vim.log.levels.WARN)
					return
				end

				vim.api.nvim_set_current_win(win)
				vim.api.nvim_put(item.entry.contents, item.entry.regtype, true, true)
			end)
		end,
	})
end

function M.setup(opts)
	options = vim.tbl_deep_extend("keep", opts or {}, options)
	assert(type(options.max) == "number" and options.max >= 1 and options.max % 1 == 0, "paste_history.max must be a positive integer")

	while #history > options.max do
		table.remove(history)
	end

	local group = vim.api.nvim_create_augroup("PasteHistory", { clear = true })

	vim.api.nvim_create_autocmd("TextYankPost", {
		group = group,
		callback = record,
		desc = "Remember yanked and deleted text",
	})

	vim.keymap.set("n", options.key, M.pick, { desc = "Paste history" })

	vim.api.nvim_create_user_command("PasteHistory", M.pick, {})
end

return M
