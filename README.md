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
  mode = "auto",                -- "auto" (default): sync on save, plus the commands below
                                -- "manual": commands only, nothing runs on save
                                -- "off": plugin does nothing (commands just warn), config stays in place
  delete = false,               -- directory uploads (NvimSyncUpload/Push) also delete remote files missing locally
  exclude = { "node_modules", "*.log" }, -- globs; .git, .nvim and the config file are always excluded
  gitignore = true,             -- also skip whatever git ignores (default true; false = sync ignored files too)
}
```

`gitignore` respects whatever git ignores (`.gitignore` files at any depth, `.git/info/exclude`, your global excludes, `!` negations). Directory syncs get their file list from [`fd`](https://github.com/sharkdp/fd), which applies those rules itself; single-file saves and downloads ask `git` (`git check-ignore`). Outside a git repo, nothing extra is skipped. `fd` honors `.ignore`/`.fdignore` too, and skips tracked files that match an ignore rule (the single-file git check never skips tracked files).

`delete = true` removes remote files that no longer exist locally, but never anything that is excluded or git-ignored, and never anything outside the synced directory. It runs as a second pass after the upload: rsync lists what exists only on the remote, those names are filtered through `exclude` and `git check-ignore`, and exactly the remainder is deleted. A remote-only directory containing an ignored or excluded file is kept whole. `:NvimSyncDirDiff` shows these deletions without performing them.

Because the config is code, Neovim asks you to trust it the first time (and whenever it changes), via `vim.secure`. Until trusted, syncing is off and a notification says so. Use `:trust` to manage this.

Saving a file rsyncs it to `remote`.
Requires `rsync`, [`fd`](https://github.com/sharkdp/fd) (`fdfind` on Debian/Ubuntu) and key-based ssh auth (no password prompts). `git` is optional but needed for `gitignore`.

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

## Scope: local-first only

You edit locally, the remote is just a copy target. Nothing needs to be installed on it besides `rsync` and `sshd`: no Neovim, no config. Editing on the remote (`:connect ssh://host`, remote Neovim) is deliberately out of scope.

- Sync runs in your local Nvim server, so it keeps working after `:detach!` or a closed UI.
- Uploads overwrite the remote copy. If the remote may have changed, run `:NvimSyncDirDiff` first, or `:NvimSyncDownload` to pull.

### Faster saves: ssh connection reuse

Every rsync starts its own ssh connection, so every save pays a full handshake (TCP, key exchange, auth). A directory sync with `delete = true` runs several rsyncs (upload, scan, delete), so it pays that several times. OpenSSH can keep one connection open and share it. This is plain ssh config, the plugin needs no changes. Add to `~/.ssh/config`, ideally scoped to your sync host (use the same alias as `host` in `.nvimsync.lua`):

```
Host myserver
  ControlMaster auto
  ControlPath ~/.ssh/cm-%C
  ControlPersist 10m
```

- `ControlMaster auto`: the first ssh to the host opens the shared connection, later ones reuse it.
- `ControlPath`: the socket file. `%C` is a hash of user, host and port, which keeps the path short (unix sockets are limited to about 104 characters) and unique per host. The directory must exist and be private, `~/.ssh` is fine.
- `ControlPersist 10m`: the shared connection stays alive in the background for 10 minutes after the last use, then closes itself. Without it, the connection dies with the first ssh that opened it. Raise it if you work in long bursts.

`Host *` applies this to every ssh, including git over ssh. That usually works, but the first connection's options (forwards, `ProxyJump`, etc.) apply to everything reusing it, so a per-host block is the safer default.

Check and manage it with `ssh -O check myserver` (is it running?) and `ssh -O exit myserver` (close it).

Caveats:

- After a network change, laptop sleep or VPN switch the shared connection can go stale, and syncs then hang or fail. Run `ssh -O exit myserver` and the next save reconnects.
- It needs key-based auth, which this plugin already requires. A password or passphrase prompt can't be answered from a background rsync, so load your key into `ssh-agent` first.
- It doesn't work with Win32-OpenSSH (no multiplexing support). Windows works through WSL.
- sshd caps sessions per connection (`MaxSessions`, default 10). Many saves at the same instant could hit it, which is unlikely in normal editing.

## Similar projects

- [transfer.nvim](https://github.com/coffebar/transfer.nvim)
- [rsync.nvim](https://github.com/OscarCreator/rsync.nvim)

