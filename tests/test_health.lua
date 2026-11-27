---@diagnostic disable: duplicate-set-field, need-check-nil
-- :checkhealth outpost

local eq = MiniTest.expect.equality

local report ---@type string[]
local real = { health = vim.health, executable = vim.fn.executable, agent = vim.env.SSH_AUTH_SOCK }

---@param kind string
local function has(kind, pattern)
    for _, line in ipairs(report) do
        if line:sub(1, #kind + 2) == kind .. ": " and line:find(pattern) then
            return true
        end
    end
    return false
end

local T = MiniTest.new_set({
    hooks = {
        pre_case = function()
            reset_outpost()
            report = {}
            local fake = {}
            for _, kind in ipairs({ "start", "ok", "warn", "error", "info" }) do
                fake[kind] = function(msg)
                    table.insert(report, kind .. ": " .. msg)
                end
            end
            vim.health = fake
            vim.env.SSH_AUTH_SOCK = "/tmp/agent.sock"
        end,
        post_case = function()
            vim.health = real.health
            vim.fn.executable = real.executable
            vim.env.SSH_AUTH_SOCK = real.agent
            vim.g.outpost = nil
        end,
    },
})

T["a working setup reports no errors or warnings"] = function()
    vim.fn.executable = function()
        return 1
    end
    -- a config directory that exists whatever machine this runs on
    local config_dir = vim.fn.tempname()
    vim.fn.mkdir(config_dir, "p")
    vim.g.outpost = { sync = { config_dir = config_dir } }
    require("outpost.health").check()
    eq(report[1], "start: outpost.nvim")
    eq(has("ok", "ssh found"), true)
    eq(has("ok", "rsync found"), true)
    eq(has("ok", "configuration is valid"), true)
    eq(has("ok", "config to ship: "), true)
    eq(has("ok", "ssh agent available"), true)
    eq(has("info", "remote Neovim version: "), true)
    eq(has("info", "tools that ship to "), true)
    eq(has("error", "."), false)
    eq(has("warn", "."), false)
end

T["missing tools are errors, missing curl only a warning"] = function()
    vim.fn.executable = function(name)
        return (name == "rsync" or name == "curl") and 0 or 1
    end
    require("outpost.health").check()
    eq(has("error", "rsync not found"), true)
    eq(has("ok", "ssh found"), true)
    eq(has("warn", "curl not found"), true)
end

T["an invalid configuration is reported and stops the check"] = function()
    vim.g.outpost = { open = "sideways" }
    require("outpost.health").check()
    eq(has("error", "invalid configuration: .*`open` must be"), true)
    eq(has("info", "remote Neovim version"), false)
end

T["no ssh agent is a warning"] = function()
    vim.env.SSH_AUTH_SOCK = nil
    require("outpost.health").check()
    eq(has("warn", "no ssh agent in this session"), true)
end

T["a missing config directory is a warning"] = function()
    vim.g.outpost = { sync = { config_dir = vim.fn.tempname() .. "-missing" } }
    require("outpost.health").check()
    eq(has("warn", "config directory not found"), true)
end

T["tools that cannot ship are listed with the reason"] = function()
    vim.g.outpost = { sync = { tools = { "outpost-no-such-tool" } } }
    require("outpost.health").check()
    eq(has("info", "tools that stay behind: outpost%-no%-such%-tool %(not installed locally%)"), true)
end

T["checking health leaves the configuration alone"] = function()
    local config = require("outpost.config")
    require("outpost").setup({ open = "tab", sync = { tools = { "rg" } } })
    require("outpost.health").check()
    eq(config.options.open, "tab")
    eq(config.options.sync.tools, { "rg" })
    eq(has("ok", "configuration is valid"), true)
end

return T
