local M = {}

---@class outpost.Result
---@field code integer
---@field stdout string
---@field stderr string

---True when called from inside a coroutine (and not the main thread).
---@return thread?
local function current_coroutine()
    local co, is_main = coroutine.running()
    if co and not is_main then
        return co
    end
end

---Run a command. Inside a coroutine this yields until the command finishes,
---so the editor stays responsive; outside one (the CLI) it blocks.
---@param cmd string[]
---@param opts? vim.SystemOpts
---@return outpost.Result
function M.system(cmd, opts)
    opts = vim.tbl_extend("force", { text = true }, opts or {})
    local co = current_coroutine()
    -- vim.system() raises when the program cannot be started at all (not
    -- installed); report that the way a shell would, as exit code 127
    local function missing(err)
        return { code = 127, stdout = "", stderr = ("%s: %s"):format(cmd[1], tostring(err)) }
    end
    if not co then
        local ok, job = pcall(vim.system, cmd, opts)
        if not ok then
            return missing(job)
        end
        local res = job:wait()
        return { code = res.code, stdout = res.stdout or "", stderr = res.stderr or "" }
    end
    local ok, err = pcall(vim.system, cmd, opts, function(res)
        vim.schedule(function()
            M.resume(co, { code = res.code, stdout = res.stdout or "", stderr = res.stderr or "" })
        end)
    end)
    if not ok then
        return missing(err)
    end
    return coroutine.yield()
end

---Resume a coroutine and surface an error raised inside it.
---@param co thread
---@param ... any
function M.resume(co, ...)
    local ok, err = coroutine.resume(co, ...)
    if not ok then
        M.error(debug.traceback(co, tostring(err)))
    end
end

---Run `fn` as a coroutine so M.system() inside it does not block.
---@param fn fun()
function M.async(fn)
    M.resume(coroutine.create(fn))
end

---@param msg string
---@param level? integer
function M.notify(msg, level)
    if #vim.api.nvim_list_uis() == 0 then
        -- headless / CLI: progress goes to stderr, stdout stays machine readable
        io.stderr:write("outpost: " .. msg .. "\n")
        return
    end
    vim.schedule(function()
        vim.notify(msg, level or vim.log.levels.INFO, { title = "outpost" })
    end)
end

---@param msg string
function M.error(msg)
    M.notify(msg, vim.log.levels.ERROR)
end

---Quote a string for a POSIX shell.
---@param s string
---@return string
function M.shellquote(s)
    return "'" .. tostring(s):gsub("'", [['\'']]) .. "'"
end

---Parse `key=value` lines. A key that repeats becomes a list.
---@param text string
---@return table<string, string|string[]>
function M.parse_kv(text)
    local out = {}
    for line in vim.gsplit(text, "\n", { plain = true }) do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k then
            if out[k] == nil then
                out[k] = v
            elseif type(out[k]) == "table" then
                table.insert(out[k], v)
            else
                out[k] = { out[k], v }
            end
        end
    end
    return out
end

---Whether an ELF executable has no dynamic loader (static, so portable to
---another machine of the same architecture).
---@param path string
---@return boolean static, string? machine "x86_64", "aarch64" or nil when not ELF
function M.elf_info(path)
    local f = io.open(path, "rb")
    if not f then
        return false, nil
    end
    local head = f:read(64) or ""
    if #head < 64 or head:sub(1, 4) ~= "\127ELF" or head:byte(5) ~= 2 or head:byte(6) ~= 1 then
        f:close()
        return false, nil -- not a 64-bit little-endian ELF
    end
    local function u16(s, off)
        return s:byte(off + 1) + s:byte(off + 2) * 256
    end
    local function u64(s, off)
        local n = 0
        for i = 8, 1, -1 do
            n = n * 256 + s:byte(off + i)
        end
        return n
    end
    local machines = { [62] = "x86_64", [183] = "aarch64" }
    local machine = machines[u16(head, 18)]
    local phoff, phentsize, phnum = u64(head, 32), u16(head, 54), u16(head, 56)
    f:seek("set", phoff)
    local static = true
    for _ = 1, phnum do
        local ph = f:read(phentsize)
        if not ph or #ph < 4 then
            break
        end
        local p_type = ph:byte(1) + ph:byte(2) * 256 + ph:byte(3) * 65536 + ph:byte(4) * 16777216
        if p_type == 3 then -- PT_INTERP
            static = false
            break
        end
    end
    f:close()
    return static, machine
end

---Host names from ~/.ssh/config (no patterns), for command completion.
---Follows `Include` lines (relative paths are taken from ~/.ssh, as ssh does).
---@param path? string
---@return string[]
function M.ssh_hosts(path)
    path = path or vim.fs.normalize("~/.ssh/config")
    local base = vim.fs.dirname(path)
    local hosts, seen, read = {}, {}, {}
    local function scan(file, depth)
        local real = vim.uv.fs_realpath(file)
        if not real or read[real] or depth > 8 then
            return -- missing, already read (a loop), or nested absurdly deep
        end
        read[real] = true
        local f = io.open(real, "r")
        if not f then
            return
        end
        for line in f:lines() do
            local names = line:match("^%s*[Hh][Oo][Ss][Tt]%s+(.+)$")
            local include = line:match("^%s*[Ii][Nn][Cc][Ll][Uu][Dd][Ee]%s+(.+)$")
            if names then
                for name in names:gmatch("%S+") do
                    if not name:find("[*?!]") and not seen[name] then
                        seen[name] = true
                        table.insert(hosts, name)
                    end
                end
            elseif include then
                for pattern in include:gmatch("%S+") do
                    pattern = vim.fs.normalize(pattern)
                    if pattern:sub(1, 1) ~= "/" then
                        pattern = base .. "/" .. pattern
                    end
                    for _, match in ipairs(vim.fn.glob(pattern, false, true)) do
                        scan(match, depth + 1)
                    end
                end
            end
        end
        f:close()
    end
    scan(path, 0)
    return hosts
end

-- Progress -------------------------------------------------------------------

---@class outpost.Progress
---@field title string
---@field text string
---@field started integer
---@field headless boolean
---@field state "running"|"done"|"failed"|"closed"
---@field buf? integer
---@field win? integer
---@field timer? uv.uv_timer_t
---@field delay integer
local Progress = {}
Progress.__index = Progress

local FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

---A line in the corner that says what is going on right now, with a spinner
---and the time it has taken so far, so a slow step never looks like a stuck
---one. Without a UI (the command line) each step is written to stderr.
---@param title string
---@param opts? { delay?: integer } `delay`: ms before the line appears, so quick steps do not flash it.
---@return outpost.Progress
function M.progress(title, opts)
    return setmetatable({
        title = title,
        text = "",
        started = vim.uv.hrtime(),
        headless = #vim.api.nvim_list_uis() == 0,
        state = "running",
        delay = opts and opts.delay or 0,
    }, Progress)
end

function Progress:_line()
    local icon = ({ done = "✓", failed = "✗" })[self.state]
    if not icon then
        local frame = math.floor((vim.uv.hrtime() - self.started) / 1e8) % #FRAMES + 1
        icon = FRAMES[frame]
    end
    local line = (" %s %s: %s"):format(icon, self.title, self.text)
    local seconds = math.floor((vim.uv.hrtime() - self.started) / 1e9)
    if self.state == "running" and seconds >= 2 then
        line = line .. (" (%ds)"):format(seconds)
    end
    return line .. " "
end

function Progress:_render()
    if self.state == "closed" or self.headless then
        return
    end
    if self.state == "running" and (vim.uv.hrtime() - self.started) / 1e6 < self.delay then
        return -- not yet: it may be over before anyone would notice
    end
    local line = self:_line()
    local width = math.min(vim.fn.strdisplaywidth(line), math.max(vim.o.columns - 4, 10))
    if not (self.buf and vim.api.nvim_buf_is_valid(self.buf)) then
        self.buf = vim.api.nvim_create_buf(false, true)
        vim.bo[self.buf].bufhidden = "wipe"
    end
    vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, { line })
    local cfg = {
        relative = "editor",
        anchor = "SE",
        row = math.max(vim.o.lines - vim.o.cmdheight - 1, 1),
        col = vim.o.columns,
        width = width,
        height = 1,
        style = "minimal",
        border = "rounded",
        focusable = false,
        zindex = 250,
    }
    if self.win and vim.api.nvim_win_is_valid(self.win) then
        vim.api.nvim_win_set_config(self.win, cfg)
    else
        cfg.noautocmd = true
        self.win = vim.api.nvim_open_win(self.buf, false, cfg)
        local hl = ({ done = "DiagnosticOk", failed = "DiagnosticError" })[self.state] or "Normal"
        vim.wo[self.win].winhighlight = "NormalFloat:" .. hl .. ",FloatBorder:FloatBorder"
    end
    if self.state ~= "running" then
        local hl = ({ done = "DiagnosticOk", failed = "DiagnosticError" })[self.state]
        vim.wo[self.win].winhighlight = "NormalFloat:" .. hl .. ",FloatBorder:" .. hl
    end
    vim.cmd.redraw()
end

---Say what is happening now.
---@param text string
function Progress:step(text)
    if self.state ~= "running" then
        return
    end
    self.text = text
    if self.headless then
        io.stderr:write(("outpost: %s: %s\n"):format(self.title, text))
        return
    end
    self:_render()
    if not self.timer then
        self.timer = vim.uv.new_timer()
        if self.timer then
            self.timer:start(
                100,
                100,
                vim.schedule_wrap(function()
                    if self.state == "running" then
                        self:_render()
                    end
                end)
            )
        end
    end
end

function Progress:_stop_timer()
    if self.timer then
        self.timer:stop()
        if not self.timer:is_closing() then
            self.timer:close()
        end
        self.timer = nil
    end
end

---Take the line away.
function Progress:close()
    self:_stop_timer()
    self.state = "closed"
    local win = self.win
    self.win = nil
    if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
    end
end

---End on a result that stays in view for a moment.
---@param state "done"|"failed"
---@param text string
---@param ms integer
function Progress:_finish(state, text, ms)
    if self.state ~= "running" then
        return
    end
    self:_stop_timer()
    self.state = state
    self.text = text
    if self.headless or not self.win then
        self:close() -- never shown: nothing to show the result on
        return
    end
    self:_render()
    vim.defer_fn(function()
        self:close()
    end, ms)
end

---@param text string
function Progress:done(text)
    self:_finish("done", text, 1500)
end

---@param text string
function Progress:fail(text)
    self:_finish("failed", text, 5000)
end

return M
