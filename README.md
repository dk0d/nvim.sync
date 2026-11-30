# nvim.sync

sync project with a target

reads `.nvimsync.lua` (or `nvimsync.lua`, `.nvim/sync.lua`) in the project as config to sync to

## Install (lazy.nvim)

No `setup()` call or options are needed: `plugin/nvimsync.lua` registers everything on load, and all configuration lives in the per-project file below.

```lua
{
  "dk0d/nvim.sync",
  lazy = false,    -- load at startup: it only registers a BufWritePost autocmd and commands
}
```

Keep it eager: save-sync needs the `BufWritePost` autocmd registered before your first save.
`:NvimSyncDiff` uses netrw's `scp://`, so don't list `netrwPlugin` in lazy's `performance.rtp.disabled_plugins`.

## Config

Looked up from the saved file's directory upwards: `.nvimsync.lua`, `nvimsync.lua`, `.nvim/sync.lua`. No config found = plugin does nothing.

The file is Lua and returns a table:

```lua
return {
  host = "user@server",         -- anything ssh/rsync accepts (~/.ssh/config aliases work)
  remote = "/var/www/project",  -- remote project root
  disable = false,              -- true = pause all syncing (save and commands) without removing the file
  delete = false,               -- directory uploads (NvimSyncUpload/Push) also delete remote files missing locally
  exclude = { "node_modules", "*.log" }, -- globs; .git, .nvim and the config file are always excluded
}
```

Because the config is code, Neovim asks you to trust it the first time (and whenever it changes), via `vim.secure`. Until trusted, syncing is off and a notification says so. Use `:trust` to manage this.

Saving a file rsyncs it to `remote`.
Needs `rsync` and key-based ssh auth (no password prompts).

## Commands

All take an optional file or directory (default: current file; `NvimSyncDirDiff` defaults to the file's directory). Paths are resolved to the project that owns them, and `exclude` is honored by every command.

| Command                    | Does                                                                                                    |
| -------------------------- | ------------------------------------------------------------------------------------------------------- |
| `:NvimSyncUpload [path]`   | upload a file, or a directory (checksum compare, honors `delete`)                                       |
| `:NvimSyncDownload [path]` | download a file or directory (never deletes local files), then `:checktime`                             |
| `:NvimSyncDirDiff [dir]`   | dry-run upload into the quickfix list: what would change or be deleted remotely, excluded paths omitted |
| `:NvimSyncDiff [file]`     | `diffsplit` the file against the remote copy (needs netrw's `scp://`)                                   |
| `:NvimSyncPush`            | upload the whole project                                                                                |
| `:NvimSyncRepeat`          | repeat the last of the above                                                                            |

## Similar projects

- [transfer.nvim](https://github.com/coffebar/transfer.nvim)
- [rsync.nvim](https://github.com/OscarCreator/rsync.nvim)

