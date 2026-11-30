local M = {}

local NAMES = { ".nvimsync.lua", "nvimsync.lua", ".nvim/sync.lua" }
local ALWAYS_EXCLUDE = { ".git", ".nvim", ".nvimsync.lua", "nvimsync.lua" }

local function notify(msg, level)
	vim.notify(msg, level or vim.log.levels.INFO, { title = "nvimsync" })
end

-- walk up from `path` looking for a config file; returns project root, config path
function M.find_config(path)
	for dir in vim.fs.parents(vim.fn.fnamemodify(path, ":p")) do
		for _, name in ipairs(NAMES) do
			local f = dir .. "/" .. name
			local stat = vim.uv.fs_stat(f)
			if stat and stat.type == "file" then
				return dir, f
			end
		end
	end
end

-- Runs the config file and returns its table. The file is code, so vim.secure.read makes
-- Neovim ask the user to trust it first (re-asks whenever the file's contents change).
function M.load(path)
	local src = vim.secure.read(path)
	if not src then
		return nil, path .. ": not trusted (`:trust` the file to enable syncing)"
	end
	local fn, err = loadstring(src, "@" .. path)
	local ok, cfg = false, err
	if fn then
		ok, cfg = pcall(fn)
	end
	if not ok then
		return nil, path .. ": " .. tostring(cfg)
	end
	if type(cfg) ~= "table" then
		return nil, path .. ": must `return` a table"
	end
	if cfg.disable == true then
		return cfg
	end
	for _, k in ipairs({ "host", "remote" }) do
		if type(cfg[k]) ~= "string" or cfg[k] == "" then
			return nil, path .. ": `" .. k .. "` must be a non-empty string"
		end
	end
	if
		cfg.exclude ~= nil
		and not (vim.islist(cfg.exclude) and vim.iter(cfg.exclude):all(function(p)
			return type(p) == "string"
		end))
	then
		return nil, path .. ": `exclude` must be a list of strings"
	end
	cfg.exclude = vim.list_extend(vim.deepcopy(ALWAYS_EXCLUDE), cfg.exclude or {})
	return cfg
end

-- Config is read once per file and reused until its mtime/size changes (or :NvimSyncReload).
-- Failures are cached too, so a denied trust prompt is not repeated on every save.
local cache = {}
local function get_config(path)
	local st = vim.uv.fs_stat(path)
	local key = st and (st.mtime.sec .. "." .. st.mtime.nsec .. ":" .. st.size)
	local hit = cache[path]
	if hit and hit.key == key then
		return hit.cfg, hit.err
	end
	local cfg, err = M.load(path)
	cache[path] = { key = key, cfg = cfg, err = err }
	return cfg, err
end

-- true if `rel` (project-relative) or any parent dir / path component matches an exclude glob
function M.excluded(rel, patterns)
	local parts = vim.split(rel, "/", { plain = true })
	local candidates, prefix = vim.deepcopy(parts), nil
	for _, p in ipairs(parts) do
		prefix = prefix and (prefix .. "/" .. p) or p
		candidates[#candidates + 1] = prefix
	end
	for _, pat in ipairs(patterns) do
		local glob = vim.glob.to_lpeg((pat:gsub("/$", "")))
		for _, c in ipairs(candidates) do
			if glob:match(c) then
				return true
			end
		end
	end
	return false
end

-- A do-nothing in-process LSP client whose only job is to emit `$/progress`, so every
-- LspProgress consumer (noice mini view, fidget, lualine lsp_status) shows our spinner.
local client_id, dispatchers, closing
local function progress_client()
	local c = client_id and vim.lsp.get_client_by_id(client_id)
	if c and not c:is_stopped() then
		return true
	end
	closing = false
	client_id = vim.lsp.start({
		name = "nvimsync",
		cmd = function(d)
			dispatchers = d
			return {
				request = function(method, _, cb)
					if method == "initialize" then
						cb(nil, { capabilities = {} })
					elseif method == "shutdown" then
						cb(nil, nil)
					end
					return true, 1
				end,
				notify = function()
					return true
				end,
				is_closing = function()
					return closing
				end,
				terminate = function()
					closing = true
				end,
			}
		end,
	}, { attach = false })
	return client_id ~= nil
end

local token = 0
local function progress(kind, tok, fields)
	if
		not pcall(function()
			dispatchers.notification(
				"$/progress",
				{ token = tok, value = vim.tbl_extend("force", { kind = kind }, fields) }
			)
		end)
	then
		return false
	end
	return true
end

-- Runs rsync with a spinner titled `label`. Errors stay a normal (persistent) notification.
local function rsync(root, cfg, label, args, on_ok)
	local target = cfg.host .. ":" .. cfg.remote:gsub("/*$", "/")
	local cmd = { "rsync", "-az" }
	vim.list_extend(cmd, args(target))
	token = token + 1
	local tok = "nvimsync." .. token
	local shown = progress_client() and progress("begin", tok, { title = label })
	vim.system(cmd, { cwd = root, text = true }, function(res)
		vim.schedule(function()
			if shown then
				progress("end", tok, { message = res.code == 0 and "done" or "failed" })
			elseif res.code == 0 then
				notify(label .. ": done")
			end
			if res.code ~= 0 then
				notify(("rsync failed (%d)\n%s"):format(res.code, res.stderr or ""), vim.log.levels.ERROR)
			elseif on_ok then
				on_ok(res)
			end
		end)
	end)
end

-- Returns root, cfg for the project containing `path`, or nil. Silent unless `verbose`
-- (the on-save hook must stay quiet outside configured/enabled projects).
local function project(path, verbose)
	local root, cfgpath = M.find_config(path)
	if not root then
		if verbose then
			notify("no nvimsync config found", vim.log.levels.WARN)
		end
		return
	end
	local cfg, err = get_config(cfgpath)
	if not cfg then
		return notify(err, vim.log.levels.ERROR)
	end
	if cfg.disable == true then
		if verbose then
			notify("sync is disabled (disable = true in " .. cfgpath .. ")", vim.log.levels.WARN)
		end
		return
	end
	return root, cfg
end

-- rsync --exclude list for a transfer rooted at project-relative dir `rel`.
-- Anchored patterns (leading or inner `/`) are project-relative, so re-root them under `rel`.
-- shortcut: only `**/` globs are kept as-is, other anchored globs with wildcards may be mis-rooted.
function M.dir_excludes(patterns, rel)
	local out = {}
	for _, p in ipairs(patterns) do
		local q = p:gsub("^/", "")
		local anchored = p:sub(1, 1) == "/" or (q:gsub("/$", "")):find("/", 1, true)
		if not anchored or rel == "" or q:find("^%*%*/") then
			out[#out + 1] = p
		elseif vim.startswith(q, rel .. "/") and #q > #rel + 1 then
			out[#out + 1] = "/" .. q:sub(#rel + 2)
		end
	end
	return out
end

local function exclude_args(cfg, rel)
	local a = {}
	for _, p in ipairs(M.dir_excludes(cfg.exclude, rel)) do
		vim.list_extend(a, { "--exclude", p })
	end
	return a
end

-- Resolve a command argument (default: current file) to the project it belongs to.
local function resolve(arg)
	local p = arg ~= "" and arg or vim.api.nvim_buf_get_name(0)
	if p == "" then
		p = vim.uv.cwd()
	end
	p = (vim.fn.fnamemodify(p, ":p"):gsub("/$", ""))
	local isdir = vim.fn.isdirectory(p) == 1
	local root, cfg = project(isdir and p .. "/." or p, true)
	if not root then
		return
	end
	local rel = p == root and "" or p:sub(#root + 2)
	if rel ~= "" and M.excluded(rel, cfg.exclude) then
		return notify("excluded by config: " .. rel, vim.log.levels.WARN)
	end
	return { root = root, cfg = cfg, rel = rel, isdir = isdir }
end

local function on_save(args)
	if vim.bo[args.buf].buftype ~= "" then
		return
	end
	local file = vim.fn.fnamemodify(args.file, ":p")
	local root, cfg = project(file, false)
	if not root then
		return
	end
	local rel = file:sub(#root + 2)
	if M.excluded(rel, cfg.exclude) then
		return
	end
	-- -R keeps the relative directory structure under the remote root
	rsync(root, cfg, "syncing " .. rel, function(target)
		return { "-R", "--", "./" .. rel, target }
	end)
end

local function upload(arg)
	local c = resolve(arg)
	if not c then
		return
	end
	local what = c.rel == "" and "." or c.rel
	rsync(c.root, c.cfg, "uploading " .. what, function(target)
		if not c.isdir then
			return { "-R", "--", "./" .. c.rel, target }
		end
		local a = { "-c" }
		if c.cfg.delete then
			a[#a + 1] = "--delete"
		end
		vim.list_extend(a, exclude_args(c.cfg, c.rel))
		local sub = c.rel == "" and "" or c.rel .. "/"
		return vim.list_extend(a, { "--", "./" .. sub, target .. sub })
	end)
end

-- never deletes local files
local function download(arg)
	local c = resolve(arg)
	if not c then
		return
	end
	local what = c.rel == "" and "." or c.rel
	rsync(c.root, c.cfg, "downloading " .. what, function(target)
		if not c.isdir then
			return { "--", target .. c.rel, c.root .. "/" .. c.rel }
		end
		local sub = c.rel == "" and "" or c.rel .. "/"
		local a = { "-c" }
		vim.list_extend(a, exclude_args(c.cfg, c.rel))
		return vim.list_extend(a, { "--", target .. sub, c.root .. "/" .. sub })
	end, function()
		vim.cmd("checktime")
	end)
end

-- Dry-run of an upload: what would change on the remote. Excluded paths never show up.
local function dirdiff(arg)
	if arg == "" then
		arg = vim.fn.expand("%:p:h")
	end
	local c = resolve(arg)
	if not c then
		return
	end
	if not c.isdir then
		return notify("not a directory: " .. c.rel, vim.log.levels.WARN)
	end
	local what = c.rel == "" and "." or c.rel
	rsync(c.root, c.cfg, "diffing " .. what, function(target)
		local a = { "-c", "-n", "-i" }
		if c.cfg.delete then
			a[#a + 1] = "--delete"
		end
		vim.list_extend(a, exclude_args(c.cfg, c.rel))
		local sub = c.rel == "" and "" or c.rel .. "/"
		return vim.list_extend(a, { "--", "./" .. sub, target .. sub })
	end, function(res)
		local lines = { "local " .. what .. " -> " .. c.cfg.host .. ":" .. c.cfg.remote, "------" }
		for l in vim.gsplit(res.stdout or "", "\n", { trimempty = true }) do
			lines[#lines + 1] = (l:gsub("^%*deleting%s+", "deleting "))
		end
		if #lines == 2 then
			lines[3] = "No differences found"
		end
		vim.fn.setqflist({}, "r", { title = "NvimSyncDirDiff: " .. what, lines = lines })
		vim.cmd("copen")
	end)
end

-- Diff the current (or given) file against the remote copy through netrw's scp://
local function diff(arg)
	local c = resolve(arg)
	if not c then
		return
	end
	if c.isdir or c.rel == "" then
		return notify("NvimSyncDiff needs a file, use NvimSyncDirDiff for directories", vim.log.levels.WARN)
	end
	vim.cmd("diffsplit scp://" .. c.cfg.host .. "/" .. c.cfg.remote:gsub("/*$", "") .. "/" .. c.rel)
end

local function push()
	local name = vim.api.nvim_buf_get_name(0)
	local root = M.find_config(name ~= "" and name or vim.uv.cwd() .. "/.")
	if not root then
		return notify("no nvimsync config found", vim.log.levels.WARN)
	end
	upload(root)
end

function M.setup()
	local group = vim.api.nvim_create_augroup("nvimsync", { clear = true })
	vim.api.nvim_create_autocmd("BufWritePost", { group = group, callback = on_save, desc = "nvimsync upload" })

	local last
	local function define(name, fn, desc)
		vim.api.nvim_create_user_command(name, function(o)
			last = function()
				fn(o.args)
			end
			fn(o.args)
		end, { nargs = "?", complete = "file", desc = desc })
	end
	define("NvimSyncUpload", upload, "Upload file or directory (default: current file)")
	define("NvimSyncDownload", download, "Download file or directory (default: current file)")
	define("NvimSyncDirDiff", dirdiff, "List what an upload of a directory would change")
	define("NvimSyncDiff", diff, "Diff current file against the remote copy")
	vim.api.nvim_create_user_command("NvimSyncReload", function()
		cache = {}
		notify("config cache cleared")
	end, { desc = "Re-read nvimsync config files (e.g. after :trust)" })
	vim.api.nvim_create_user_command("NvimSyncPush", push, { desc = "Upload the whole project" })
	vim.api.nvim_create_user_command("NvimSyncRepeat", function()
		if last then
			last()
		else
			notify("nothing to repeat", vim.log.levels.WARN)
		end
	end, { desc = "Repeat the last nvimsync command" })
end

return M
