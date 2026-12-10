local M = {}

local NAMES = { ".nvimsync.lua", "nvimsync.lua", ".nvim/sync.lua" }
-- off: nothing runs. auto: sync on save + commands. manual: commands only.
local MODES = { off = true, auto = true, manual = true }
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
  if cfg.disable ~= nil then
    return nil, path .. ': `disable` was replaced by `mode = "off" | "auto" | "manual"`'
  end
  cfg.mode = cfg.mode or "auto"
  if not MODES[cfg.mode] then
    return nil, path .. ': `mode` must be "off", "auto" or "manual"'
  end
  if cfg.mode == "off" then
    return cfg
  end
  for _, k in ipairs({ "host", "remote" }) do
    if type(cfg[k]) ~= "string" or cfg[k] == "" then
      return nil, path .. ": `" .. k .. "` must be a non-empty string"
    end
  end
  if
    cfg.exclude ~= nil
    and not (
      vim.islist(cfg.exclude) and vim.iter(cfg.exclude):all(function(p)
        return type(p) == "string"
      end)
    )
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
  -- the trust db's mtime is part of the key so `:trust` invalidates a cached "not trusted"
  local tr = vim.uv.fs_stat(vim.fn.stdpath("state") .. "/trust")
  local key = st
    and (
      st.mtime.sec
      .. "."
      .. st.mtime.nsec
      .. ":"
      .. st.size
      .. "/"
      .. (tr and tr.mtime.sec .. "." .. tr.mtime.nsec or "")
    )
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
      dispatchers.notification("$/progress", { token = tok, value = vim.tbl_extend("force", { kind = kind }, fields) })
    end)
  then
    return false
  end
  return true
end

local function target_of(cfg)
  return cfg.host .. ":" .. cfg.remote:gsub("/*$", "/")
end

-- Runs rsync with a spinner titled `label`. `args(target)` returns the arguments and optionally
-- a string for rsync's stdin. Errors stay a normal (persistent) notification.
local function rsync(root, cfg, label, args, on_ok)
  local target = target_of(cfg)
  local cmd = { "rsync", "-az" }
  local a, stdin = args(target)
  vim.list_extend(cmd, a)
  token = token + 1
  local tok = "nvimsync." .. token
  local shown = progress_client() and progress("begin", tok, { title = label })
  vim.system(cmd, { cwd = root, text = true, stdin = stdin }, function(res)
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
  if cfg.mode == "off" then
    if verbose then
      notify('sync is off (mode = "off" in ' .. cfgpath .. ")", vim.log.levels.WARN)
    end
    return
  end
  return root, cfg
end

-- Git integration (single-file ignore checks, remote-only paths, download excludes). A project that is
-- not a git repo (or has no git) simply ignores nothing.
local function git(root, args, stdin)
  local ok, res = pcall(function()
    return vim.system(vim.list_extend({ "git" }, args), { cwd = root, text = true, stdin = stdin }):wait()
  end)
  return ok and res or { code = -1 }
end

function M.git_ignored(root, rel)
  return git(root, { "check-ignore", "-q", "--", rel }).code == 0
end

-- Ignored paths as project-anchored rsync patterns (dirs keep their trailing slash).
-- shortcut: only paths that exist locally are listed, so remote-only ignored files can still be downloaded.
function M.git_excludes(root)
  local res = git(root, { "ls-files", "-z", "-o", "-i", "--exclude-standard", "--directory" })
  local out = {}
  if res.code ~= 0 then
    return out
  end
  for p in vim.gsplit(res.stdout, "\0", { trimempty = true }) do
    out[#out + 1] = "/" .. p:gsub("([%*%?%[%]\\])", "\\%1")
  end
  return out
end

-- true if config excludes or (unless `gitignore = false`) git ignore rules skip the project-relative path
local function skipped(root, cfg, rel)
  return M.excluded(rel, cfg.exclude) or (cfg.gitignore ~= false and M.git_ignored(root, rel))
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

local function exclude_args(cfg, rel, extra)
  local patterns = vim.list_extend(vim.deepcopy(cfg.exclude), extra or {})
  local a = {}
  for _, p in ipairs(M.dir_excludes(patterns, rel)) do
    vim.list_extend(a, { "--exclude", p })
  end
  return a
end

-- Files to sync under project-relative dir `rel` as a NUL-separated list. `fd` is required: it
-- applies .gitignore itself, so no git walk or giant exclude list is needed.
-- shortcut: fd also honors .ignore/.fdignore and skips tracked-but-ignored files, unlike the single-file git check.
function M.fd_files(root, cfg, rel)
  local fd = vim.iter({ "fd", "fdfind" }):find(function(b)
    return vim.fn.executable(b) == 1
  end)
  if not fd then
    return nil, "nvimsync needs `fd` for directory syncs: https://github.com/sharkdp/fd"
  end
  local cmd = { fd, "-H", "-t", "f", "-t", "l", "--print0", "-E", ".git" }
  if cfg.gitignore == false then
    cmd[#cmd + 1] = "-I"
  end
  for _, p in ipairs(M.dir_excludes(cfg.exclude, rel)) do
    vim.list_extend(cmd, { "-E", p })
  end
  local res = vim.system(cmd, { cwd = rel == "" and root or root .. "/" .. rel, text = true }):wait()
  if res.code ~= 0 then
    return nil, "fd failed: " .. (res.stderr or "")
  end
  return res.stdout
end

local function esc(p)
  return (p:gsub("[%*%?%[%]\\]", "\\%0"))
end

-- `out` is the name list (dirs end in "/") of a dry-run download, i.e. entries that exist only on
-- the remote, relative to project dir `rel`. Returns rsync include patterns for those that may be
-- deleted: not config-excluded and not git-ignored (checked with `git check-ignore`, which also
-- works for paths that do not exist locally). A remote-only dir holding a kept entry is itself
-- kept, with its other files, so rsync never has to remove a non-empty dir.
-- Patterns are relative to `rel` (the directory the delete pass runs in).
function M.stale_includes(root, cfg, rel, out)
  local prefix = rel == "" and "" or rel .. "/"
  local cands, isc = {}, {}
  for l in vim.gsplit(out or "", "\n", { trimempty = true }) do
    -- rsync -a also lists local dirs whose mtime/mode differ: only dirs missing locally are remote-only
    if not (l:sub(-1) == "/" and vim.uv.fs_stat(root .. "/" .. prefix .. l)) then
      cands[#cands + 1] = prefix .. l
      isc[prefix .. l] = true
    end
  end
  local ignored = {}
  if cfg.gitignore ~= false and #cands > 0 then
    local res = git(root, { "check-ignore", "--stdin", "-z" }, table.concat(cands, "\0"))
    for p in vim.gsplit(res.stdout or "", "\0", { trimempty = true }) do
      ignored[p] = true
    end
  end
  local function parents(p)
    local out_ = {}
    for i in p:gsub("/$", ""):gmatch("()/") do
      out_[#out_ + 1] = p:sub(1, i)
    end
    return out_
  end
  local keep, anc = {}, {}
  for _, p in ipairs(cands) do
    if ignored[p] or M.excluded((p:gsub("/$", "")), cfg.exclude) then
      keep[p] = true
      for _, d in ipairs(parents(p)) do
        anc[d] = isc[d] or nil -- only remote-only dirs; local ones are just descended into
      end
    end
  end
  local inc, seen = {}, {}
  local function add(p)
    if not seen[p] then
      seen[p] = true
      inc[#inc + 1] = "/" .. esc(p:sub(#prefix + 1))
    end
  end
  for _, p in ipairs(cands) do
    local ok = not keep[p] and not anc[p]
    local ps = parents(p)
    for _, d in ipairs(ps) do
      ok = ok and not anc[d]
    end
    if ok then
      for _, d in ipairs(ps) do
        if not isc[d] and #d > #prefix then
          add(d) -- exists locally: only needs to be descended into
        end
      end
      add(p)
    end
  end
  return inc
end

-- delete = true. --files-from cannot prune, so deletion is a separate pass: list what exists only
-- on the remote, drop what is excluded/ignored, then delete exactly the rest (rsync with only
-- include rules + --exclude=*, so nothing else can be touched). cb(res) gets nil if nothing to delete.
local function delete_pass(c, flags, cb)
  local sub = c.rel == "" and "" or c.rel .. "/"
  local what = c.rel == "" and "." or c.rel
  rsync(c.root, c.cfg, "scanning " .. what, function(target)
    return { "-rl", "-n", "--ignore-existing", "--out-format=%n", "--", target .. sub, "./" .. sub }
  end, function(res)
    local inc = M.stale_includes(c.root, c.cfg, c.rel, res.stdout)
    if #inc == 0 then
      return cb(nil)
    end
    rsync(c.root, c.cfg, "deleting in " .. what, function(target)
      local a = { "--delete", "--from0", "--include-from=-", "--exclude=*" }
      vim.list_extend(a, flags)
      return vim.list_extend(a, { "--", "./" .. sub, target .. sub }), table.concat(inc, "\0") .. "\0" -- rsync --from0 drops an unterminated last entry
    end, cb)
  end)
end

-- Upload directory `c` (flags e.g. dry-run), then with delete = true remove stale remote entries.
-- on_done(upload_res, delete_res) is optional.
local function sync_dir(c, label, flags, on_done)
  local list, err = M.fd_files(c.root, c.cfg, c.rel)
  if not list then
    return notify(err, vim.log.levels.ERROR)
  end
  local sub = c.rel == "" and "" or c.rel .. "/"
  rsync(c.root, c.cfg, label, function(target)
    local a = vim.list_extend({ "-c", "--from0", "--files-from=-" }, flags)
    return vim.list_extend(a, { "--", "./" .. sub, target .. sub }), list
  end, function(res)
    if c.cfg.delete then
      delete_pass(c, flags, function(dres)
        if on_done then
          on_done(res, dres)
        end
      end)
    elseif on_done then
      on_done(res)
    end
  end)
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
  if rel ~= "" and skipped(root, cfg, rel) then
    return notify("excluded by config or .gitignore: " .. rel, vim.log.levels.WARN)
  end
  return { root = root, cfg = cfg, rel = rel, isdir = isdir }
end

local function on_save(args)
  if vim.bo[args.buf].buftype ~= "" then
    return
  end
  local file = vim.fn.fnamemodify(args.file, ":p")
  local root, cfg = project(file, false)
  if not root or cfg.mode ~= "auto" then
    return
  end
  local rel = file:sub(#root + 2)
  if skipped(root, cfg, rel) then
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
  if c.isdir then
    return sync_dir(c, "uploading " .. what, {})
  end
  rsync(c.root, c.cfg, "uploading " .. what, function(target)
    return { "-R", "--", "./" .. c.rel, target }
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
    vim.list_extend(a, exclude_args(c.cfg, c.rel, c.cfg.gitignore ~= false and M.git_excludes(c.root) or nil))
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
  sync_dir(c, "diffing " .. what, { "-n", "-i" }, function(res, dres)
    local lines = { "local " .. what .. " -> " .. c.cfg.host .. ":" .. c.cfg.remote, "------" }
    for _, r in ipairs({ res, dres or {} }) do
      for l in vim.gsplit(r.stdout or "", "\n", { trimempty = true }) do
        lines[#lines + 1] = (l:gsub("^%*deleting%s+", "deleting "))
      end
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
