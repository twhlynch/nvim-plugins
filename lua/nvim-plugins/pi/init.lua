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

local function forward_kitty_request(ev)
	local sequence = ev.data.sequence
	if not sequence:match("^\27_G[^\27]*$") then
		return
	end

	-- TermRequest omits the string terminator. Forward native Kitty APCs,
	-- adding a tmux envelope only after they leave Neovim's terminal parser.
	local packet = sequence .. "\27\\"
	if vim.env.TMUX then
		packet = "\27Ptmux;" .. packet:gsub("\27", "\27\27") .. "\27\\"
	end

	if vim.api.nvim_ui_send then
		vim.api.nvim_ui_send(packet)
	else
		io.stdout:write(packet)
		io.stdout:flush()
	end
end

local function setup_image_passthrough()
	vim.api.nvim_create_autocmd("TermRequest", {
		group = vim.api.nvim_create_augroup("nvim-plugins.terminal-images", { clear = true }),
		desc = "Forward native Kitty graphics from terminal buffers",
		callback = forward_kitty_request,
	})
end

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

	setup_image_passthrough()

	vim.keymap.set({ "n", "t" }, options.key, M.toggle, { desc = "Toggle Pi" })
end

return M
