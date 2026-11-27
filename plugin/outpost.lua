-- Defines :Outpost. The Lua modules load on first use, so this file costs
-- nothing at startup and no setup() call is required.

if vim.g.loaded_outpost then
    return
end
vim.g.loaded_outpost = true

if vim.fn.has("nvim-0.10") ~= 1 then
    vim.notify("outpost.nvim needs Neovim 0.10 or newer", vim.log.levels.ERROR)
    return
end

---@type table<string, { run: fun(args: string[], bang: boolean), usage: string }>
local subcommands = {
    connect = {
        usage = ":Outpost connect {host} [dir]",
        run = function(args)
            require("outpost").connect(args[1], args[2])
        end,
    },
    browse = {
        usage = ":Outpost browse {host} [dir]",
        run = function(args)
            require("outpost").browse(args[1], args[2])
        end,
    },
    sync = {
        usage = ":Outpost sync {host}",
        run = function(args)
            require("outpost").sync(args[1])
        end,
    },
    reload = {
        usage = ":Outpost reload {host} [session]",
        run = function(args)
            require("outpost").reload(args[1], args[2])
        end,
    },
    list = {
        usage = ":Outpost list {host}",
        run = function(args)
            require("outpost").list(args[1])
        end,
    },
    attach = {
        usage = ":Outpost attach {host} {session}",
        run = function(args)
            if not args[2] then
                vim.notify("usage: :Outpost attach {host} {session}", vim.log.levels.ERROR)
                return
            end
            require("outpost").attach(args[1], args[2])
        end,
    },
    restart = {
        usage = ":Outpost restart[!] {host} {session}",
        run = function(args, bang)
            if not args[2] then
                vim.notify("usage: :Outpost restart[!] {host} {session}", vim.log.levels.ERROR)
                return
            end
            require("outpost").restart(args[1], args[2], { force = bang })
        end,
    },
    stop = {
        usage = ":Outpost stop[!] {host} {session}",
        run = function(args, bang)
            if not args[2] then
                vim.notify("usage: :Outpost stop[!] {host} {session}", vim.log.levels.ERROR)
                return
            end
            require("outpost").stop(args[1], args[2], { force = bang })
        end,
    },
}

-- Inside an outpost session (the synced config installs this plugin on the
-- host too), switching between the host's sessions belongs to the session's
-- own runtime (remote/outpost.lua).
---@return boolean
local function in_session()
    return vim.g.outpost_session ~= nil and type(_G.OutpostCommand) == "function"
end

vim.api.nvim_create_user_command("Outpost", function(cmd)
    local name = cmd.fargs[1]
    -- `:Outpost stop! ...` reads better than `:Outpost! stop ...`; both work
    local bang = cmd.bang
    if name and name:sub(-1) == "!" then
        name, bang = name:sub(1, -2), true
    end
    -- `reload` without a host means this session
    local own = not name or name == "switch" or name == "open" or (name == "reload" and not cmd.fargs[2])
    if in_session() and own then
        _G.OutpostCommand(cmd.fargs)
        return
    end
    if not name then
        require("outpost").pick()
        return
    end
    local sub = subcommands[name]
    if not sub then
        local names = vim.tbl_keys(subcommands)
        table.sort(names)
        vim.notify("usage: :Outpost {" .. table.concat(names, "|") .. "} {host} ...", vim.log.levels.ERROR)
        return
    end
    local args = vim.list_slice(cmd.fargs, 2)
    if not args[1] then
        vim.notify("usage: " .. sub.usage, vim.log.levels.ERROR)
        return
    end
    sub.run(args, bang)
end, {
    nargs = "*",
    bang = true,
    desc = "Run Neovim on a remote host (outpost.nvim)",
    complete = function(arglead, line)
        -- split on unescaped spaces only: "my\\ project" is one word
        local words = {}
        for word in (line:gsub("\\ ", "\0")):gmatch("%S+") do
            table.insert(words, (word:gsub("%z", "\\ ")))
        end
        if line:match("%s$") then
            table.insert(words, "")
        end
        local position = #words - 1 -- 1: subcommand, 2: host, 3: directory
        local candidates = {}
        words[2] = words[2] and (words[2]:gsub("!$", "")) -- stop!, restart!
        if in_session() and position >= 2 and (words[2] == "switch" or words[2] == "open") then
            return _G.OutpostComplete(arglead, line)
        end
        if position == 1 then
            candidates = vim.tbl_keys(subcommands)
            if in_session() then
                vim.list_extend(candidates, { "open", "switch" })
            end
        elseif position == 2 then
            candidates = require("outpost.util").ssh_hosts()
        elseif position == 3 and (words[2] == "connect" or words[2] == "browse") then
            -- directories on the host; asks the host, so the first Tab takes a moment.
            -- Spaces are escaped the way the command line wants them, and back.
            local dirs = require("outpost.remote").dirs(words[3], (arglead:gsub("\\ ", " ")))
            return vim.tbl_map(function(d)
                return (d:gsub(" ", "\\ "))
            end, dirs)
        elseif
            position == 3
            and (words[2] == "stop" or words[2] == "restart" or words[2] == "attach" or words[2] == "reload")
        then
            -- sessions running on the host
            for _, s in ipairs(require("outpost.remote").list(words[3], true) or {}) do
                table.insert(candidates, s.name)
            end
        end
        table.sort(candidates)
        return vim.tbl_filter(function(c)
            return vim.startswith(c, arglead)
        end, candidates)
    end,
})
