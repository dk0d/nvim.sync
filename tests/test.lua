-- run: nvim -l tests/test.lua   (from the repo root)
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local sync = require("nvimsync")

assert(sync.excluded("node_modules/x/y.js", { "node_modules" }))
assert(sync.excluded("a/node_modules/y.js", { "node_modules" }))
assert(sync.excluded("a/b.log", { "*.log" }))
assert(sync.excluded("src/gen/a.lua", { "src/gen/" }))
assert(not sync.excluded("src/main.lua", { "src/gen", "*.log" }))

-- config discovery for all three names
local tmp = vim.fn.tempname()
for _, name in ipairs({ ".nvimsync.lua", "nvimsync.lua", ".nvim/sync.lua" }) do
  vim.fn.mkdir(tmp .. "/p/sub", "p")
  vim.fn.mkdir(tmp .. "/p/.nvim", "p")
  vim.fn.writefile({}, tmp .. "/p/" .. name)
  local root = sync.find_config(tmp .. "/p/sub/f.lua")
  assert(root == tmp .. "/p", name)
  vim.fn.delete(tmp .. "/p/" .. name)
end
assert(not sync.find_config(tmp .. "/p/sub/f.lua"))

local ex = { "node_modules", "*.log", "src/gen/", "/build", "**/tmp", "other/x" }
assert(vim.deep_equal(sync.dir_excludes(ex, ""), ex))
assert(vim.deep_equal(sync.dir_excludes(ex, "src"), { "node_modules", "*.log", "/gen/", "**/tmp" }))
assert(vim.deep_equal(sync.dir_excludes(ex, "src/gen"), { "node_modules", "*.log", "**/tmp" }))

-- config loading (trusted files only)
local function cfgfile(src, trust)
  local f = tmp .. "/cfg.lua"
  vim.fn.writefile(vim.split(src, "\n"), f)
  if trust ~= false then
    vim.secure.trust({ action = "allow", path = f })
  end
  return f
end
local c = assert(sync.load(cfgfile('return { host = "h", remote = "/r", exclude = { "x" } }')))
assert(c.host == "h" and vim.deep_equal(c.exclude, { ".git", ".nvim", ".nvimsync.lua", "nvimsync.lua", "x" }))
assert(c.mode == "auto", "mode defaults to auto")
assert(sync.load(cfgfile("return { mode = 'off' }")).mode == "off", "off needs no host/remote")
assert(sync.load(cfgfile('return { mode = "manual", host = "h", remote = "/r" }')).mode == "manual")
for _, bad in ipairs({
  "return 1",
  "return {}",
  'return { host = "h", remote = "" }',
  "error('boom')",
  "return {",
  'return { host = "h", remote = "/r", exclude = "x" }',
}) do
  assert(not sync.load(cfgfile(bad)), bad)
end
vim.secure.trust({ action = "remove", path = tmp .. "/cfg.lua" })

-- git ignore rules
local g = tmp .. "/g"
vim.fn.mkdir(g .. "/src/node_modules", "p")
vim.fn.mkdir(g .. "/build", "p")
vim.fn.writefile({ "node_modules", "*.log", "!keep.log", "build/", "we\\[ird\\].txt" }, g .. "/.gitignore")
for _, f in ipairs({ "a.log", "keep.log", "src/ok.txt", "src/node_modules/x", "build/o", "we[ird].txt", "tracked.log" }) do
  vim.fn.writefile({ "1" }, g .. "/" .. f)
end
vim.system({ "git", "init", "-q" }, { cwd = g }):wait()
vim.system({ "git", "add", "-f", "tracked.log" }, { cwd = g }):wait()
assert(sync.git_ignored(g, "a.log") and sync.git_ignored(g, "src/node_modules/x") and sync.git_ignored(g, "build"))
assert(not sync.git_ignored(g, "keep.log") and not sync.git_ignored(g, "src/ok.txt"))
assert(not sync.git_ignored(g, "tracked.log"), "tracked files are never ignored")
local ge = sync.git_excludes(g)
table.sort(ge)
assert(vim.deep_equal(ge, { "/a.log", "/build/", "/src/node_modules/", "/we\\[ird\\].txt" }), vim.inspect(ge))
assert(not sync.git_ignored(tmp, "a.log"), "non-repo ignores nothing")
assert(vim.deep_equal(sync.git_excludes(tmp), {}))

-- directory file list via fd (required)
assert(vim.fn.executable("fd") == 1, "tests need fd")
local function files(cfg, rel)
  local l = vim.split(assert(sync.fd_files(g, cfg, rel)), "\0", { trimempty = true })
  table.sort(l)
  return l
end
local l = files({ exclude = {} }, "")
assert(vim.deep_equal(l, { "./.gitignore", "./keep.log", "./src/ok.txt" }), vim.inspect(l))
assert(vim.deep_equal(files({ exclude = { "ok.txt" } }, ""), { "./.gitignore", "./keep.log" }))
assert(vim.deep_equal(files({ exclude = { "src/ok.txt" } }, "src"), {}), "anchored exclude re-rooted")
assert(#files({ exclude = {}, gitignore = false }, "") > 3, "gitignore = false lists ignored files")

-- delete = true: remote-only entries that may be deleted
local out = table.concat({
  "build/remote_only",
  ".env",
  "gonedir/",
  "gonedir/x",
  "gonedir/sub/",
  "gonedir/sub/y",
  "src/remote.log",
  "src/removed",
  "tmpd/",
  "tmpd/del.txt",
  "tmpd/keep.log",
  "own.tmp",
  "we[ird]",
}, "\n")
local sg = tmp .. "/sg"
vim.fn.mkdir(sg, "p")
vim.fn.writefile({ "build/", "*.log", ".env" }, sg .. "/.gitignore")
vim.system({ "git", "init", "-q" }, { cwd = sg }):wait()
local inc = sync.stale_includes(sg, { exclude = { "*.tmp" } }, "", out)
table.sort(inc)
assert(
  vim.deep_equal(inc, {
    "/gonedir/",
    "/gonedir/sub/",
    "/gonedir/sub/y",
    "/gonedir/x",
    "/src/",
    "/src/removed",
    "/we\\[ird\\]",
  }),
  vim.inspect(inc)
)
local inc2 = sync.stale_includes(sg, { exclude = {}, gitignore = false }, "", ".env\nsrc/remote.log\n")
table.sort(inc2)
assert(vim.deep_equal(inc2, { "/.env", "/src/", "/src/remote.log" }), vim.inspect(inc2))
local inc3 = sync.stale_includes(sg, { exclude = {} }, "src", "removed\nremote.log\nsub/\nsub/y\n")
table.sort(inc3)
assert(vim.deep_equal(inc3, { "/removed", "/sub/", "/sub/y" }), vim.inspect(inc3))
print("ok")
