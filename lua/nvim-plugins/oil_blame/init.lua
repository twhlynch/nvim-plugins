-- current line blame for the entry under the cursor in an oil buffer. gitsigns
-- will not attach to oil buffers (buftype ~= ''), so this wraps
-- gitsigns.current_line_blame.update and feeds it gitsigns' own blame data.

local M = {}

-- gitsigns clears extmark 1 in this namespace on CursorMoved/BufLeave, which
-- clears ours for free
local NS = vim.api.nvim_create_namespace("gitsigns_blame")
local MARK_ID = 1

-- resolved by init() so gitsigns and oil-git stay lazy loaded
local async, blame_formatter, config_module, git, git_blame, util
local oil_git, oil_git_trie
local initialized = false

-- absolute path -> Gitsigns.BlameInfoPublic, false for nothing to show
local cache = {}
local cache_count = 0
local CACHE_MAX = 1000

-- oil-git's repo wide status, rebuilt alongside the cache
local status_trie, status_git_root

-- bumped on every lookup so results from an older cursor position are dropped
local generation = 0

local username --- @type string?

-- MARK: helpers

local function reset_cache()
	cache = {}
	cache_count = 0
	status_trie = nil
	status_git_root = nil
end

--- @param bufnr integer
local function clear(bufnr)
	if vim.api.nvim_buf_is_valid(bufnr) then
		vim.api.nvim_buf_del_extmark(bufnr, NS, MARK_ID)
	end
end

--- @param bufnr integer
--- @return boolean
local function is_current(bufnr)
	return vim.api.nvim_buf_is_valid(bufnr) and bufnr == vim.api.nvim_get_current_buf()
end

--- @param bufnr integer
--- @return boolean
local function is_oil_bufnr(bufnr)
	-- read through package.loaded so gitsigns' global CursorMoved autocmd never
	-- forces oil open on its own
	local oil_util = package.loaded["oil.util"]
	if oil_util == nil then
		return false
	end
	return oil_util.is_oil_bufnr(bufnr)
end

-- MARK: blame

--- git blames uncommitted lines as a "Not Committed Yet" commit stamped with the
--- current time, so it wins over the last real commit whenever it is present
--- @param blames table<integer, Gitsigns.BlameInfo>
--- @return Gitsigns.BlameInfo?
local function pick_commit(blames)
	local newest, uncommitted_info
	for _, info in pairs(blames) do
		local commit = info.commit
		if commit.author == "Not Committed Yet" then
			uncommitted_info = uncommitted_info or info
		elseif not newest or commit.author_time > newest.commit.author_time then
			newest = info
		end
	end
	return uncommitted_info or newest
end

--- gitsigns' own "Not Committed Yet" info for a path with nothing to blame against
--- @param path string
--- @return Gitsigns.BlameInfoPublic
local function uncommitted(path)
	return util.convert_blame_info(git_blame.get_blame_nc(path, 1))
end

--- @async
--- @param path string absolute file path
--- @return Gitsigns.BlameInfoPublic?
local function blame_file(path)
	local obj = git.Obj.new(path, nil, "utf-8")
	if not obj then
		return nil
	end

	-- nothing to blame against, and gitsigns attaches to untracked files now
	if obj.object_missing or not obj.object_name or obj.repo.abbrev_head == "" then
		obj:close()
		return uncommitted(path)
	end

	username = obj.repo.username or username

	local blames = obj:run_blame(nil, nil)
	obj:close()

	local info = pick_commit(blames)
	return info and util.convert_blame_info(info) or nil
end

--- uncommitted content under dir, read from oil-git's shared status and fetched
--- at most once per cache generation
--- @param dir string
--- @return boolean|nil dirty nil when oil-git's cache is unavailable
local function dir_is_dirty(dir)
	if oil_git == nil then
		return nil
	end

	if status_trie == nil then
		local _, trie, git_root = async.await(2, oil_git.get_status_async, dir)
		if type(trie) ~= "table" or type(git_root) ~= "string" then
			return nil
		end
		status_trie, status_git_root = trie, git_root
	end

	-- exclude_ignored keeps gitignored content from counting as uncommitted
	return oil_git_trie.lookup(status_trie, dir, status_git_root, true) ~= nil
end

-- git pretty-format verbs, one output line each, read back in this order by commit_from_log;
-- %at/%ct are epochs, %ai/%ci carry the tz as their last field
local LOG_VERBS = { "%H", "%an", "%ae", "%at", "%ai", "%cn", "%ce", "%ct", "%ci", "%s" }
local LOG_FORMAT = table.concat(LOG_VERBS, "%n")

--- git log output for one commit as a Gitsigns.CommitInfo
--- @param out string[]
local function commit_from_log(out)
	return {
		sha = out[1],
		abbrev_sha = out[1]:sub(1, 8),
		author = out[2],
		author_mail = out[3],
		author_time = tonumber(out[4]) or 0,
		author_tz = out[5]:match("(%S+)$") or "+0000",
		committer = out[6],
		committer_mail = out[7],
		committer_time = tonumber(out[8]) or 0,
		committer_tz = out[9]:match("(%S+)$") or "+0000",
		summary = out[10],
	}
end

--- git cannot blame a tree, so directories come from git status and git log
--- through gitsigns' own runner
--- @async
--- @param dir string
--- @return Gitsigns.BlameInfoPublic?
local function blame_dir(dir)
	local dirty = dir_is_dirty(dir)

	local repo = git.Repo.get(dir)
	if not repo then
		return nil
	end

	local relpath = vim.fs.relpath(repo.toplevel, dir) or dir
	local git_username = repo.username

	if dirty == nil then
		-- oil-git's shared status is unavailable, ask git ourselves
		local status = repo:command({ "status", "--porcelain", "--untracked-files=normal", "--", relpath }, { ignore_error = true })
		dirty = #status > 0
	end

	local out
	if not dirty then
		-- run_blame only reports commits that changed line content, so a rename or
		-- chmod would never show up
		out = repo:command({ "log", "-1", "--format=" .. LOG_FORMAT, "--", relpath }, { ignore_error = true })
	end

	repo:unref()
	username = git_username or username

	if dirty then
		return uncommitted(dir)
	end
	if #out < #LOG_VERBS then
		return nil
	end

	return util.convert_blame_info({
		orig_lnum = 1,
		final_lnum = 1,
		filename = dir,
		commit = commit_from_log(out),
	})
end

--- @param path string
--- @param is_dir boolean
--- @param cb fun(info: Gitsigns.BlameInfoPublic?)
local function blame(path, is_dir, cb)
	local fn = is_dir and blame_dir or blame_file
	local task = async.run(fn, path)

	task:await(function(err, info)
		-- uv callbacks can land in a fast event, get back on the main loop first
		vim.schedule(function()
			if err then
				return
			end

			cache[path] = info or false
			cache_count = cache_count + 1
			if cache_count > CACHE_MAX then
				reset_cache()
			end

			cb(info)
		end)
	end)
end

-- MARK: render

--- formatted with gitsigns' own current_line_blame_formatter
--- @param info Gitsigns.BlameInfoPublic
--- @return string
local function format(info)
	local config = config_module.config
	local schema = config_module.schema
	local use_nc = info.author == "Not Committed Yet"
	local fmt = use_nc and config.current_line_blame_formatter_nc or config.current_line_blame_formatter

	if type(fmt) == "function" then
		local ok, chunks = pcall(fmt, username, info)
		if ok then
			local ok_chunks, sanitized = pcall(blame_formatter.sanitize_chunks, chunks)
			if ok_chunks then
				return table.concat(vim.tbl_map(function(chunk)
					return chunk[1]
				end, sanitized))
			end
		end
		-- broken formatter, fall back to gitsigns' default like gitsigns does
		local fallback = use_nc and schema.current_line_blame_formatter_nc or schema.current_line_blame_formatter
		fmt = fallback.default
	end

	return blame_formatter.expand_string(fmt, username, info, { self_author_text = "You" })
end

--- @param bufnr integer
--- @param lnum integer
--- @param name string
--- @param info Gitsigns.BlameInfoPublic
local function render(bufnr, lnum, name, info)
	if not is_current(bufnr) then
		return
	end
	if vim.api.nvim_win_get_cursor(0)[1] ~= lnum or lnum > vim.api.nvim_buf_line_count(bufnr) then
		return
	end

	-- oil may have re-rendered the buffer, make sure the line still holds the entry we blamed
	local entry = require("oil").get_entry_on_line(bufnr, lnum)
	if not entry or type(entry.name) ~= "string" or entry.name:gsub("/+$", "") ~= name then
		return
	end

	local opts = config_module.config.current_line_blame_opts
	if not opts.virt_text then
		return
	end

	local text = format(info)
	if text == "" then
		return
	end

	pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, lnum - 1, 0, {
		id = MARK_ID,
		virt_text = { { text, "GitSignsCurrentLineBlame" } },
		virt_text_pos = opts.virt_text_pos,
		priority = opts.virt_text_priority,
		hl_mode = "combine",
	})
end

--- @param bufnr integer
local function update(bufnr)
	if not is_current(bufnr) then
		return
	end
	if vim.api.nvim_get_mode().mode == "i" then
		return
	end

	local oil = require("oil")
	local dir = oil.get_current_dir(bufnr)
	if type(dir) ~= "string" then
		return
	end

	local lnum = vim.api.nvim_win_get_cursor(0)[1]
	local entry = oil.get_entry_on_line(bufnr, lnum)
	if not entry or type(entry.name) ~= "string" then
		return
	end

	-- only the entry types git can resolve a path for
	local is_dir = entry.type == "directory"
	if not is_dir and entry.type ~= "file" and entry.type ~= "link" then
		return
	end

	local name = entry.name:gsub("/+$", "")
	if name == "" or name == ".." then
		return
	end

	generation = generation + 1
	local my_generation = generation

	local path = vim.fs.joinpath(vim.fs.normalize(dir), name)
	local cached = cache[path]
	if cached ~= nil then
		if cached then
			render(bufnr, lnum, name, cached)
		end
		return
	end

	blame(path, is_dir, function(info)
		if my_generation ~= generation or not info then
			return
		end
		render(bufnr, lnum, name, info)
	end)
end

-- MARK: setup

local function init()
	if initialized then
		return
	end
	initialized = true

	-- requiring any gitsigns module loads the plugin and runs its setup, so this
	-- has to wait for VeryLazy
	async = require("gitsigns.async")
	blame_formatter = require("gitsigns.blame_formatter")
	config_module = require("gitsigns.config")
	git = require("gitsigns.git")
	git_blame = require("gitsigns.git.blame")
	util = require("gitsigns.util")

	-- oil-git caches a repo wide git status, reuse it for directory state
	local ok_status, status_mod = pcall(require, "oil-git.git")
	local ok_trie, trie_mod = pcall(require, "oil-git.trie")
	if ok_status and ok_trie and type(status_mod.get_status_async) == "function" and type(trie_mod.lookup) == "function" then
		oil_git, oil_git_trie = status_mod, trie_mod
	end

	local current_line_blame = require("gitsigns.current_line_blame")
	if current_line_blame._oil_blame then
		return
	end
	current_line_blame._oil_blame = true

	-- route oil buffers to our debounced update, everything else to gitsigns
	local config = config_module.config
	local orig_update = current_line_blame.update
	local oil_update = require("gitsigns.debounce").debounce_trailing(function()
		return config.current_line_blame_opts.delay
	end, function(bufnr)
		vim.schedule(function()
			update(bufnr)
		end)
	end)

	---@diagnostic disable-next-line: duplicate-set-field
	current_line_blame.update = function(bufnr, ...)
		if bufnr and is_current(bufnr) and is_oil_bufnr(bufnr) then
			oil_update(bufnr)
		else
			orig_update(bufnr, ...)
		end
	end

	local group = vim.api.nvim_create_augroup("gitsigns.oil_blame", { clear = true })

	-- oil rewrites its buffer in place, extmarks do not follow the entries
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		group = group,
		pattern = "oil://*",
		callback = function(args)
			clear(args.buf)
			if is_current(args.buf) then
				current_line_blame.update(args.buf)
			end
		end,
	})

	vim.api.nvim_create_autocmd("User", {
		group = group,
		pattern = { "GitSignsUpdate", "FugitiveChanged", "LazyGitClosed" },
		callback = reset_cache,
	})

	vim.api.nvim_create_autocmd({ "BufWritePost", "TermClose", "FocusGained" }, {
		group = group,
		callback = reset_cache,
	})
end

-- gitsigns lazy loads on VeryLazy, don't drag it in during startup
function M.setup()
	if package.loaded["gitsigns"] then
		init()
	else
		vim.api.nvim_create_autocmd("User", {
			pattern = "VeryLazy",
			once = true,
			callback = init,
		})
	end
end

return M
