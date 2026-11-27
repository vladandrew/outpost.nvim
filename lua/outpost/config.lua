---@class outpost.SyncConfig
---@field config boolean Ship the local Neovim config to the remote.
---@field config_dir? string Config directory to ship (default: stdpath("config")).
---@field exclude string[] rsync exclude patterns for the config directory.
---@field tools string[] Executables to ship when they are statically linked.

---@class outpost.Config
---@field nvim_version? string Neovim release tag to install remotely (default: the local version).
---@field nvim_download_url string Where hosts get Neovim: format string taking the release tag and the architecture ("x86_64" or "arm64").
---@field appname string NVIM_APPNAME used by the remote Neovim (keeps it apart from the host's own config).
---@field open "replace"|"tab"|"external" Where :Outpost connect shows the remote UI.
---@field restore_layout boolean Reopen the tabs, windows and files a session had when it last ran.
---@field ssh_multiplex boolean Reuse one ssh connection per host for outpost's own calls.
---@field local_clipboard boolean Let sessions paste from this machine's clipboard.
---@field local_open boolean Let sessions open web links on this machine.
---@field terminal_cmd string[] Terminal command used when `open = "external"`.
---@field ssh_options string[] Extra arguments for every ssh invocation.
---@field sync outpost.SyncConfig

-- What setup() accepts: the same options, each one optional.

---@class outpost.UserSyncConfig
---@field config? boolean
---@field config_dir? string
---@field exclude? string[]
---@field tools? string[]

---@class outpost.UserConfig
---@field nvim_version? string
---@field nvim_download_url? string
---@field appname? string
---@field open? "replace"|"tab"|"external"
---@field restore_layout? boolean
---@field ssh_multiplex? boolean
---@field local_clipboard? boolean
---@field local_open? boolean
---@field terminal_cmd? string[]
---@field ssh_options? string[]
---@field sync? outpost.UserSyncConfig

local M = {}

---@type outpost.Config
M.defaults = {
    nvim_version = nil,
    nvim_download_url = "https://github.com/neovim/neovim/releases/download/%s/nvim-linux-%s.tar.gz",
    appname = "outpost",
    open = "replace",
    ssh_multiplex = true,
    local_clipboard = true,
    local_open = true,
    restore_layout = true,
    terminal_cmd = { "alacritty", "-e" },
    ssh_options = { "-o", "BatchMode=yes", "-o", "ConnectTimeout=15" },
    sync = {
        config = true,
        config_dir = nil,
        exclude = { ".git/" },
        tools = { "rg", "fd", "fzf", "lazygit", "delta", "zoxide", "eza", "bat" },
    },
}

---@type outpost.Config
M.options = vim.deepcopy(M.defaults)

---Merge user options over the defaults. Also reads `vim.g.outpost`, so the
---plugin can be configured without calling setup().
---@param opts? outpost.UserConfig
---@return outpost.Config
function M.setup(opts)
    local from_global = type(vim.g.outpost) == "table" and vim.g.outpost or {}
    M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), from_global, opts or {})
    M.validate(M.options)
    return M.options
end

---Raise an error naming the first option with a wrong value.
---@param o outpost.Config
function M.validate(o)
    -- checked by hand: vim.validate() changed its signature between 0.10 and 0.11
    local function check(name, ok, expected)
        if not ok then
            error(("outpost: option `%s` must be %s"):format(name, expected), 3)
        end
    end
    check("nvim_version", o.nvim_version == nil or type(o.nvim_version) == "string", "a string or nil")
    check("nvim_download_url", type(o.nvim_download_url) == "string", "a string")
    check("appname", type(o.appname) == "string" and o.appname ~= "", "a non-empty string")
    check("open", o.open == "replace" or o.open == "tab" or o.open == "external", '"replace", "tab" or "external"')
    check("ssh_multiplex", type(o.ssh_multiplex) == "boolean", "a boolean")
    check("local_clipboard", type(o.local_clipboard) == "boolean", "a boolean")
    check("local_open", type(o.local_open) == "boolean", "a boolean")
    check("restore_layout", type(o.restore_layout) == "boolean", "a boolean")
    check("terminal_cmd", type(o.terminal_cmd) == "table", "a list of strings")
    check("ssh_options", type(o.ssh_options) == "table", "a list of strings")
    check("sync", type(o.sync) == "table", "a table")
    check("sync.tools", type(o.sync.tools) == "table", "a list of strings")
    check("sync.exclude", type(o.sync.exclude) == "table", "a list of strings")
end

---Release tag of the Neovim the remote should run.
---@return string
function M.nvim_version()
    if M.options.nvim_version then
        return M.options.nvim_version
    end
    local v = vim.version()
    if v.prerelease then
        -- a development build: there is no release with its number
        return "nightly"
    end
    return ("v%d.%d.%d"):format(v.major, v.minor, v.patch)
end

-- configured through vim.g.outpost alone, without a setup() call
if type(vim.g.outpost) == "table" then
    pcall(M.setup)
end

return M
