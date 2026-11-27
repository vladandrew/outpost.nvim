---@diagnostic disable: duplicate-set-field, need-check-nil
local config ---@type table set per case

local T = MiniTest.new_set({
    hooks = {
        pre_case = function()
            reset_outpost()
            config = require("outpost.config")
            config.setup()
        end,
    },
})
local eq = MiniTest.expect.equality

T["defaults"] = function()
    eq(config.options.appname, "outpost")
    eq(config.options.open, "replace")
    eq(config.options.ssh_multiplex, true)
    eq(config.options.sync.config, true)
end

T["setup merges deeply and keeps other defaults"] = function()
    config.setup({ sync = { tools = { "rg" } }, open = "external" })
    eq(config.options.sync.tools, { "rg" })
    eq(config.options.sync.config, true)
    eq(config.options.open, "external")
    eq(config.defaults.open, "replace") -- defaults are not mutated
end

T["vim.g.outpost is read, setup() arguments win"] = function()
    vim.g.outpost = { appname = "from-global", open = "external" }
    config.setup({ open = "tab" })
    eq(config.options.appname, "from-global")
    eq(config.options.open, "tab")
end

T["rejects invalid values"] = function()
    MiniTest.expect.error(function()
        config.setup({ open = "window" })
    end)
    MiniTest.expect.error(function()
        config.setup({ ssh_options = "-v" })
    end)
end

T["nvim_version"] = function()
    local real = vim.version
    local fake = { major = 0, minor = 12, patch = 6 }
    vim.version = setmetatable({}, {
        __call = function()
            return fake
        end,
        __index = real,
    })
    eq(config.nvim_version(), "v0.12.6")
    -- a development build has no release of its own number: hosts get the nightly
    fake = { major = 0, minor = 13, patch = 0, prerelease = "dev" }
    eq(config.nvim_version(), "nightly")
    vim.version = real
    config.setup({ nvim_version = "v0.11.0" })
    eq(config.nvim_version(), "v0.11.0")
end

return T
