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
assert(sync.load(cfgfile("return { disable = true }")).disable == true)
for _, bad in ipairs({
  "return 1", "return {}", 'return { host = "h", remote = "" }', "error('boom')", "return {",
  'return { host = "h", remote = "/r", exclude = "x" }',
}) do
  assert(not sync.load(cfgfile(bad)), bad)
end
vim.secure.trust({ action = "remove", path = tmp .. "/cfg.lua" })
print("ok")
