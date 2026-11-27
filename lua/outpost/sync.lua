---Ships the local setup to the host: the Neovim config, static command-line
---tools and outpost's remote runtime file. A stamp makes this a no-op when
---nothing changed since the last sync.

local config = require("outpost.config")
local remote = require("outpost.remote")
local ssh = require("outpost.ssh")
local util = require("outpost.util")

local M = {}

---Directory of this plugin (holds remote/outpost.lua).
---@return string
local function plugin_root()
    local src = debug.getinfo(1, "S").source:sub(2)
    return vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(src)))
end

---Local config directory, with symlinks resolved (dotfile setups link it).
---@return string?
function M.config_dir()
    local dir = config.options.sync.config_dir or vim.fn.stdpath("config")
    return vim.uv.fs_realpath(vim.fs.normalize(dir))
end

---@class outpost.Tool
---@field name string
---@field path string The real file, symlinks resolved.
---@field source? string How the tool is called (may be a symlink to `path`).

---Tools that can be shipped: found locally, statically linked, and built for
---the remote architecture.
---@param arch string remote `uname -m`
---@return outpost.Tool[] ship, string[] skipped
function M.tools(arch)
    local want = ({ x86_64 = "x86_64", aarch64 = "aarch64", arm64 = "aarch64" })[arch]
    local ship, skipped = {}, {}
    for _, name in ipairs(config.options.sync.tools) do
        local path = vim.fn.exepath(name)
        local real = path ~= "" and vim.uv.fs_realpath(path) or nil
        if not real then
            table.insert(skipped, name .. " (not installed locally)")
        else
            local static, machine = util.elf_info(real)
            if not static then
                table.insert(skipped, name .. " (not statically linked)")
            elseif machine ~= want then
                table.insert(skipped, name .. " (built for another architecture)")
            else
                -- `path` is the real file (what gets checked and hashed), `source`
                -- the way it is called: copied from there it keeps its name
                table.insert(ship, { name = name, path = real, source = path })
            end
        end
    end
    return ship, skipped
end

---Hash of everything a sync would send, in two parts: `{setup}:{runtime}`.
---The second is outpost's own runtime file alone, which a running session can
---load again (`:Outpost reload`); the first is the rest (your config, the
---tools), which only a restart brings in. Uses names, sizes and modification
---times, so it is cheap to compute on every connect.
---@param tools outpost.Tool[]
---@return string
function M.stamp(tools)
    local parts = { "outpost-stamp-1", config.nvim_version(), config.options.appname }
    local function add(path, label)
        local st = vim.uv.fs_stat(path)
        if st then
            table.insert(parts, ("%s:%d:%d.%d"):format(label, st.size, st.mtime.sec, st.mtime.nsec))
        end
    end
    local dir = config.options.sync.config and M.config_dir() or nil
    if dir then
        local files = vim.fs.find(function()
            return true
        end, { path = dir, type = "file", limit = math.huge })
        table.sort(files)
        for _, file in ipairs(files) do
            local rel = file:sub(#dir + 2)
            if not rel:find("^%.git/") then
                add(file, rel)
            end
        end
    end
    for _, tool in ipairs(tools) do
        add(tool.path, "tool/" .. tool.name)
    end
    local setup = vim.fn.sha256(table.concat(parts, "\n")):sub(1, 32)
    parts = { "outpost-runtime-1" }
    add(vim.fs.joinpath(plugin_root(), "remote", "outpost.lua"), "runtime")
    return setup .. ":" .. vim.fn.sha256(table.concat(parts, "\n")):sub(1, 32)
end

---Bring the host up to date.
---@param host string
---@param probe outpost.Probe
---@param force? boolean Sync even when the stamp matches.
---@param progress? outpost.Progress Told when there is something to copy.
---@return boolean ok, string? err_or_note
function M.run(host, probe, force, progress)
    local tools, skipped = M.tools(probe.arch)
    local stamp = M.stamp(tools)
    if not force and probe.stamp == stamp then
        return true, "up to date"
    end
    if vim.fn.executable("rsync") ~= 1 or not probe.has.rsync then
        return false, "rsync is needed on both machines to sync the setup"
    end
    if progress then
        progress:step("copying your setup to the host")
    end
    local ok, err = remote.prepare(host)
    if not ok then
        return false, err
    end

    local app = config.options.appname
    local dir = config.options.sync.config and M.config_dir() or nil
    if dir then
        -- --checksum: compare contents, not size and time. An edit that keeps
        -- a file's size within the same second would otherwise be missed, and
        -- a config directory is small enough for this to cost nothing.
        -- spell/ is kept: words added to the dictionary while working on the
        -- host (zg) are written there, and exist nowhere else.
        local args = { "--delete", "--checksum", "--filter=P /spell/", "--filter=P /spell/**" }
        for _, pattern in ipairs(config.options.sync.exclude) do
            vim.list_extend(args, { "--exclude", pattern })
        end
        vim.list_extend(args, { dir .. "/", ("%s:.config/%s/"):format(host, app) })
        local res = ssh.rsync(args)
        if res.code ~= 0 then
            return false, "config sync failed: " .. vim.trim(res.stderr)
        end
    end

    local host_root = ("%s:.local/share/%s/host"):format(host, app)
    if #tools > 0 then
        local args = { "--copy-links" }
        for _, tool in ipairs(tools) do
            table.insert(args, tool.source or tool.path)
        end
        table.insert(args, host_root .. "/bin/")
        local res = ssh.rsync(args)
        if res.code ~= 0 then
            return false, "tool sync failed: " .. vim.trim(res.stderr)
        end
    end

    local runtime = vim.fs.joinpath(plugin_root(), "remote", "outpost.lua")
    local res = ssh.rsync({ runtime, host_root .. "/runtime/outpost.lua" })
    if res.code ~= 0 then
        return false, "runtime sync failed: " .. vim.trim(res.stderr)
    end

    remote.write_stamp(host, stamp)
    local note = ("synced config%s"):format(#tools > 0 and (" and %d tools"):format(#tools) or "")
    if #skipped > 0 then
        -- short: a note wider than the screen stops Neovim at "Press ENTER"
        note = note .. ("; %d left out (see :checkhealth outpost)"):format(#skipped)
    end
    return true, note
end

return M
