local M = {}

function M.build(bufnr, cursor, token, options)
	local name = vim.api.nvim_buf_get_name(bufnr)
	local root = vim.fs.root(bufnr, { ".git", "package.json", "Cargo.toml", "go.mod", "pyproject.toml" })
	local remaining = options.max_context_chars
	local parts = {}
	local function add(text)
		text = text:sub(1, remaining)
		parts[#parts + 1] = text
		remaining = math.max(0, remaining - #text)
	end

	add(("Token: %s\nFile: %s\nFiletype: %s\nCursor: line %d, column %d\n"):format(token, name, vim.bo[bufnr].filetype, cursor[1], cursor[2] + 1))
	local first = math.max(0, cursor[1] - options.context_lines - 1)
	local last = math.min(vim.api.nvim_buf_line_count(bufnr), cursor[1] + options.context_lines)
	add("\nNearby code (current, unsaved buffer; line numbers on the left):\n")
	for i, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, first, last, false)) do
		add(("%d: %s\n"):format(first + i, line))
		if remaining == 0 then
			break
		end
	end

	if root and remaining > 0 then
		add("\nRepository root: " .. root .. "\n")
		-- Only read explicitly listed files, never recursively collect the repository.
		for _, file in ipairs(options.repo_files) do
			if remaining == 0 then
				break
			end
			local path = vim.fs.joinpath(root, file)
			if vim.fn.filereadable(path) == 1 then
				local handle = io.open(path, "r")
				if handle then
					local content = handle:read(math.min(options.repo_file_chars, remaining))
					handle:close()
					if content then
						add("\nRepository file: " .. file .. "\n" .. content .. "\n")
					end
				end
			end
		end
	end

	return table.concat(parts)
end

return M
