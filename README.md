# outpost.nvim

Your Neovim, running on a remote machine, like VS Code Remote.

![outpost.nvim: open a project on a remote host, open a second one, switch between them, quit and reconnect later](assets/demo.gif)

`outpost` opens a project on a remote host in your own Neovim setup. The editor
(config, plugins, language servers, terminals) runs on the host as a headless
Neovim. It is the model VS Code Remote uses, built on Neovim's
own `--remote-ui`.

- **Sessions persist.** Detach and come back to the same buffers, windows and
  terminals. Your running sessions stay running on the remote even if you
  close.
- **Switch sessions in place.** Inside a session, `:Outpost` lists the other
  sessions on that host and moves your window to the one you pick, or opens
  another directory there as a new session.
- **Sessions are restored.** If a session crashes or the remote machine is
  shut down, its tabs, windows and open files come back the next time you
  connect, and so do unsaved changes.
- **Feels local.** Pasting reads your own clipboard, and web links opened in
  a session (`gx`, a tool that logs in through the browser) open on your
  machine.
- **Provisions the host for you.** On first connect it installs a matching
  Neovim, ships your config and your statically linked command-line tools.
  No root needed.
- **Isolated.** Everything lives under `outpost`-named directories. The host's
  own Neovim config, shell and PATH are not touched.
- **Fast after the first time.** A stamp skips the sync when nothing changed;
  connecting to a provisioned host takes a second or two.

## Requirements

- Local: Neovim 0.10+, `ssh`, `rsync`
- Host: Linux (x86_64 or arm64), `rsync`, `tar`
- ssh access that works without a prompt (agent, or a key without passphrase)

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
    "vladandrew/outpost.nvim",
    cmd = "Outpost",
    keys = {
        { "<leader>o", "<cmd>Outpost<cr>", desc = "Open a remote project" },
    },
    opts = {},
}
```

The plugin defines the `:Outpost` command and no key mappings of its own; the
`keys` line is a suggestion. To have the same key switch sessions from inside
one, map it in your config instead (your config runs on the host too):
`vim.keymap.set("n", "<leader>o", "<cmd>Outpost<cr>")`.

## Use

`<leader>o` after starting `nvim`

```vim
:Outpost                                  " pick a running session, a recent project or a host
:Outpost connect myhost ~/projects/thing  " host and directory complete with <Tab>
:Outpost browse myhost                    " walk the host's directories
:Outpost list myhost
:Outpost attach myhost thing-123456       " attach to a running session by name
:Outpost restart myhost thing-123456      " restart a session with the current setup
:Outpost stop myhost thing-123456         " refuses if it would lose work; stop! forces
:Outpost reload myhost                    " load an updated outpost into running sessions
:Outpost sync myhost
```

By default the window you run `:Outpost` in becomes the remote session (Neovim
0.12+; older versions use a terminal tab). Leave a session running with
`:detach`, or by closing the terminal or tab. `:q` / `:qa` in the remote UI
quits the remote Neovim, which ends the session.

## When the connection drops

Nothing is lost: the session keeps running on the host with its buffers,
unsaved changes and terminals. ssh keep-alives notice a dead link within about
15 seconds.

- With `open = "replace"` (the default) the window was handed to the remote
  session, so it closes, unless Neovim was started through `bin/outpost-nvim`:
  then the same terminal reconnects to the session by itself. Use it in place
  of `nvim` (`alias nvim=outpost-nvim`). Without it, run `:Outpost` again: the
  session is listed first.
- With `open = "tab"`, the tab reconnects in place.
- The `bin/outpost` shell command reconnects by itself in the same terminal.

A session that was started before the last sync still runs the older setup.
Outpost says so when you connect and in `:Outpost list`;
`:Outpost restart {host} {session}` applies the new one.

## Configuration

Defaults:

```lua
require("outpost").setup({
    nvim_version = nil,            -- release tag for hosts; nil = same as local ("nightly" for a dev build)
    appname = "outpost",           -- NVIM_APPNAME of the remote Neovim
    open = "replace",              -- "replace" (this window), "tab" or "external"
    ssh_multiplex = true,          -- reuse one ssh connection per host
    local_clipboard = true,        -- sessions may paste from this machine's clipboard
    local_open = true,             -- sessions may open web links on this machine
    restore_layout = true,         -- reopen a session's tabs and files when it starts again
    terminal_cmd = { "alacritty", "-e" }, -- for open = "external"
    ssh_options = { "-o", "BatchMode=yes", "-o", "ConnectTimeout=15" },
    sync = {
        config = true,             -- ship the local Neovim config
        config_dir = nil,          -- nil = stdpath("config")
        exclude = { ".git/" },
        tools = { "rg", "fd", "fzf", "lazygit", "delta", "zoxide", "eza", "bat" },
    },
})
```

Only tools that are statically linked and built for the host's architecture
are shipped. `:checkhealth outpost` shows which ones qualify.

## What it puts on the host

```
~/.config/outpost/              your synced config
~/.local/share/outpost/         the remote Neovim's data (plugins)
~/.local/state/outpost/         its state
~/.cache/outpost/               its cache
~/.local/share/outpost/host/    Neovim releases, shipped tools, session sockets
```

To remove it: stop the sessions and delete those directories.

## Notes

- **Clipboard:** yanks to `+` / `*` reach the local clipboard through OSC 52
  if your terminal allows it, and pasting from them reads the local clipboard
  (Neovim 0.12+).
- **Secrets are never shipped.** Only the Neovim config directory and the
  listed tools are sent.

See `:help outpost` for the full documentation.

## Development

```sh
make test        # runs the suite with mini.test (cloned into deps/)
make fmt         # stylua
make typecheck   # lua-language-server over the annotations
make hooks       # run the format and type checks before every commit
```

The suite needs no server. `tests/test_e2e.lua` runs the whole flow
(provisioning, sync, sessions, the tunnel) against a stand-in host:
`tests/fake-ssh/ssh` replaces `ssh` and runs the remote side in a temporary
home directory on the same machine. It needs `rsync` and `tar`.

## License

MIT, see [LICENSE](LICENSE).
