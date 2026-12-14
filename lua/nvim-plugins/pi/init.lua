local M = {}

local options = {
	key = "<leader>pi",
	args = {},
	win = {
		position = "float",
	},
}

---@type snacks.terminal?
local terminal

-- Keep one terminal, even when the working directory or count changes.
function M.open()
	if terminal and terminal:buf_valid() then
		terminal:show()
		terminal:focus()
		return terminal
	end

	local cmd = { "pi" }
	vim.list_extend(cmd, options.args)

	---@diagnostic disable-next-line: cast-local-type
	terminal = Snacks.terminal.open(cmd, {
		cwd = options.cwd,
		win = options.win,
		auto_close = false,
	})
	local current = terminal
	-- Snacks window events are removed while hidden, so watch the buffer directly.
	vim.api.nvim_create_autocmd("TermClose", {
		buffer = current.buf,
		once = true,
		callback = function()
			if terminal == current then
				terminal = nil
			end
			current:close()
			vim.cmd.checktime()
		end,
	})

	return terminal
end

function M.toggle()
	if terminal and terminal:buf_valid() then
		return terminal:toggle()
	end
	return M.open()
end

function M.setup(opts)
	options = vim.tbl_deep_extend("keep", opts or {}, options)

	vim.keymap.set({ "n", "t" }, options.key, M.toggle, { desc = "Toggle Pi" })
end

return M
