-- :checkhealth outpost

local M = {}

function M.check()
    local health = vim.health
    health.start("outpost.nvim")

    if vim.fn.has("nvim-0.10") == 1 then
        health.ok("Neovim " .. tostring(vim.version()))
    else
        health.error("Neovim 0.10 or newer is required")
    end

    for _, tool in ipairs({ "ssh", "rsync" }) do
        if vim.fn.executable(tool) == 1 then
            health.ok(tool .. " found")
        else
            health.error(tool .. " not found", { "Install " .. tool .. " on this machine" })
        end
    end
    if vim.fn.executable("curl") == 1 then
        health.ok("curl found (used when the host cannot download Neovim itself)")
    else
        health.warn("curl not found", { "Only needed for hosts without internet access" })
    end

    -- the options as they are; setup() here would reset them to the defaults
    local ok, err = pcall(function()
        local c = require("outpost.config")
        c.validate(c.options)
    end)
    if ok then
        health.ok("configuration is valid")
    else
        health.error("invalid configuration: " .. tostring(err))
        return
    end

    local config = require("outpost.config")
    local sync = require("outpost.sync")
    health.info("remote Neovim version: " .. config.nvim_version())
    local dir = sync.config_dir()
    if dir then
        health.ok("config to ship: " .. dir)
    else
        health.warn("config directory not found; nothing will be shipped")
    end

    local uname = vim.uv.os_uname()
    local ship, skipped = sync.tools(uname.machine)
    local names = vim.tbl_map(function(t)
        return t.name
    end, ship)
    health.info(
        ("tools that ship to %s hosts: %s"):format(uname.machine, #names > 0 and table.concat(names, ", ") or "none")
    )
    if #skipped > 0 then
        health.info("tools that stay behind: " .. table.concat(skipped, ", "))
    end

    if vim.env.SSH_AUTH_SOCK == nil then
        health.warn("no ssh agent in this session", {
            "Keys with a passphrase cannot be used: outpost runs ssh without a prompt",
        })
    else
        health.ok("ssh agent available")
    end
end

return M
