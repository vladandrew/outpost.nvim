---Everything that runs on the remote host. Each operation is a small POSIX sh
---script sent over ssh; they print `key=value` lines that the caller parses.
---
---Remote layout (APP is `config.appname`, "outpost" by default):
---  ~/.config/APP/                 the synced Neovim config (via NVIM_APPNAME)
---  ~/.local/share/APP/            Neovim's data dir (plugins)
---  ~/.local/share/APP/host/       outpost's own files:
---      nvim/<version>/            Neovim releases
---      bin/                       shipped tools, prepended to PATH
---      runtime/outpost.lua        loaded by the remote Neovim at startup
---      run/<session>.sock|.log    one socket per session
---      stamp                      hash of what was last synced

local config = require("outpost.config")
local ssh = require("outpost.ssh")
local util = require("outpost.util")

local M = {}

-- Shared prologue: paths, and a check whether a session socket answers.
local PRELUDE = [[
ROOT="$HOME/.local/share/$APP/host"
NVIM="$ROOT/nvim/$VER/bin/nvim"
# Every question to a session has a time limit: a session that is stuck must
# not hold up listing, connecting to or stopping the others.
T=""
command -v timeout >/dev/null 2>&1 && T="timeout 5"
# 0: the session answers, 1: it is gone, 2: it is there but does not answer
state() {
    [ -S "$1" ] || return 1
    $T "$NVIM" --server "$1" --remote-expr '1' >/dev/null 2>&1
    case $? in
        0) return 0 ;;
        124) return 2 ;;
        *) return 1 ;;
    esac
}
# a stuck session still counts as alive: it must not be cleaned up or replaced
alive() { state "$1"; [ $? -ne 1 ]; }
# a field of the session's own record (g:outpost_session), "" when unknown
field() { $T "$NVIM" --server "$1" --remote-expr "get(get(g:, 'outpost_session', {}), '$2', '')" 2>/dev/null; }
current_stamp() { cat "$ROOT/stamp" 2>/dev/null; }
# what a session wrote about itself when it started: its process id and directory
pid_of() { sed -n 1p "$ROOT/run/$1.pid" 2>/dev/null; }
dir_of() { sed -n 2p "$ROOT/run/$1.pid" 2>/dev/null; }
# whether process $1 really is the Neovim listening on socket $2 (ids get reused)
is_session() { [ -n "$1" ] && grep -qaF -- "$2" "/proc/$1/cmdline" 2>/dev/null; }
]]

local PROBE = PRELUDE
    .. [[
echo "home=$HOME"
echo "os=$(uname -s)"
echo "arch=$(uname -m)"
for t in curl wget tar rsync setsid; do
    command -v "$t" >/dev/null 2>&1 && echo "has_$t=1"
done
[ -x "$NVIM" ] && echo "nvim=1"
[ -f "$ROOT/stamp" ] && echo "stamp=$(cat "$ROOT/stamp")"
exit 0
]]

-- Install a Neovim release. Uses $TARBALL when it was uploaded, else downloads.
-- Exit 3 means the host could not download (the caller then uploads it).
local INSTALL = PRELUDE
    .. [[
set -e
mkdir -p "$ROOT/nvim" "$ROOT/tmp"
tarball="$ROOT/tmp/nvim.tar.gz"
if [ -n "$TARBALL" ]; then
    tarball="$TARBALL"
elif command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 2 -o "$tarball" "$URL" || exit 3
elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$tarball" "$URL" || exit 3
else
    exit 3
fi
rm -rf "$ROOT/nvim/$VER.tmp"
mkdir -p "$ROOT/nvim/$VER.tmp"
tar -xzf "$tarball" -C "$ROOT/nvim/$VER.tmp" --strip-components=1
# running it proves the binary works here (libc new enough, right architecture)
"$ROOT/nvim/$VER.tmp/bin/nvim" --version | head -n 1
rm -rf "$ROOT/nvim/$VER"
mv "$ROOT/nvim/$VER.tmp" "$ROOT/nvim/$VER"
rm -rf "$ROOT/tmp"
echo "installed=1"
]]

local PREPARE = PRELUDE
    .. [[
set -e
mkdir -p "$HOME/.config/$APP" "$ROOT/bin" "$ROOT/runtime" "$ROOT/run" "$ROOT/sessions" "$ROOT/tmp"
# Closed to other users whatever the host's default permissions are: these
# hold programs and files that outpost's Neovim runs.
chmod 700 "$HOME/.local/share/$APP" "$ROOT" "$ROOT/run" "$ROOT/sessions" "$HOME/.config/$APP"
]]

-- Runs after a sync. rsync gives the config folder the permissions it has
-- locally, so it is closed again here.
local STAMP = PRELUDE
    .. [[
chmod 700 "$HOME/.config/$APP" 2>/dev/null
[ -d "$HOME/.local/state/$APP" ] && chmod 700 "$HOME/.local/state/$APP"
printf '%s' "$STAMP" > "$ROOT/stamp"
]]

-- Start the headless Neovim for a project directory, unless it already runs.
local START = PRELUDE
    .. [[
mkdir -p "$ROOT/run"
chmod 700 "$ROOT" "$ROOT/run" 2>/dev/null
# Links whose session socket is gone are of no use to anyone, and neither are
# very old ones. A cheap file test: asking each session would make connecting
# slower with every link a long-lived session has collected.
for l in "$ROOT"/run/link-*; do
    [ -L "$l" ] || continue
    [ -S "$l" ] || rm -f "$l" "$l.watch" "$l.back"
done
# what the watchers of links that are gone left behind
for w in "$ROOT"/run/link-*.watch; do
    [ -e "$w" ] || continue
    [ -L "${w%.watch}" ] || rm -f "$w"
done
find "$ROOT/run" -maxdepth 1 -name 'link-*' -mtime +30 -exec rm -f {} + 2>/dev/null
LINK=""
[ -n "$LINKID" ] && LINK="$ROOT/run/link-$LINKID"
# the way back to the display (see scripts/agent.lua) is set up anew with every
# tunnel; what an earlier one left at that path would be in its way
[ -n "$LINK" ] && rm -f "$LINK.back"
if [ -n "$LINK" ] && [ -L "$LINK" ] && alive "$LINK"; then
    # a display coming back through its old link: the session it was last
    # showing, which is not the one it first connected to if it switched
    SOCK=$(readlink "$LINK")
    NAME=$(basename "$SOCK" .sock)
elif [ -n "$WANT" ] && alive "$ROOT/run/$WANT.sock"; then
    # this exact session, whatever directory it is in by now
    NAME="$WANT"
    SOCK="$ROOT/run/$NAME.sock"
else
    SOCK=""
fi
if [ -n "$SOCK" ]; then
    abs=$(dir_of "$NAME")
    [ -n "$abs" ] || abs=$(field "$SOCK" dir)
    [ -n "$abs" ] || abs=$($T "$NVIM" --server "$SOCK" --remote-expr 'getcwd(-1, -1)' 2>/dev/null)
elif [ "$REATTACH" = "1" ]; then
    echo "error=ended"
    exit 6
else
    case "$DIR" in
        "~") DIR="$HOME" ;;
        "~/"*) DIR="$HOME/${DIR#\~/}" ;;
    esac
    cd -- "$DIR" 2>/dev/null || { echo "error=no such directory: $DIR"; exit 4; }
    abs=$(pwd -P)
    # The folder name is cut short: the name ends up in a socket path, and those
    # are limited to about 108 bytes. The checksum keeps the name unique.
    base=$(printf '%s' "$(basename -- "$abs")" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-24)
    NAME="$base-$(printf '%s' "$abs" | cksum | cut -d' ' -f1)"
    SOCK="$ROOT/run/$NAME.sock"
    if [ "${#SOCK}" -gt 100 ]; then
        echo "error=the path for the session's socket is too long ($SOCK)"
        exit 7
    fi
fi
LOG="$ROOT/run/$NAME.log"
state "$SOCK"
st=$?
if [ "$st" -eq 2 ]; then
    echo "state=running"
    echo "hung=1"
elif [ "$st" -eq 0 ]; then
    echo "state=running"
    # started before the last sync: it still runs the older config
    [ "$(field "$SOCK" stamp)" = "$(current_stamp)" ] || echo "stale=1"
else
    rm -f "$SOCK"
    # ssh runs this with a bare PATH. The session gets the one a login shell
    # has, so that what the user's profile adds (cargo, ~/.local/bin, ...) is
    # there for language servers, builds and terminals. The markers skip
    # whatever else the profile prints.
    login_path=$($T "${SHELL:-sh}" -lc 'printf "__OUTPOST__%s__OUTPOST__" "$PATH"' 2>/dev/null </dev/null |
        sed -n 's/.*__OUTPOST__\(.*\)__OUTPOST__.*/\1/p' | tail -n 1)
    [ -n "$login_path" ] && PATH="$login_path"
    detach=""
    command -v setsid >/dev/null 2>&1 && detach="setsid"
    PATH="$ROOT/bin:$PATH" NVIM_APPNAME="$APP" OUTPOST_SESSION="$NAME" OUTPOST_ROOT="$ROOT" \
        OUTPOST_DIR="$abs" OUTPOST_STAMP="$(current_stamp)" OUTPOST_RESTORE="$RESTORE" \
        nohup $detach "$NVIM" --headless --listen "$SOCK" \
        --cmd "luafile $ROOT/runtime/outpost.lua" >"$LOG" 2>&1 </dev/null &
    i=0
    while [ "$i" -lt 75 ]; do
        alive "$SOCK" && break
        i=$((i + 1))
        sleep 0.2
    done
    if alive "$SOCK"; then
        echo "state=started"
        # wait for startup to finish, so a restored layout is there on attach
        i=0
        while [ "$i" -lt 50 ] && [ "$(field "$SOCK" ready)" != "1" ]; do
            i=$((i + 1))
            sleep 0.2
        done
        echo "restored=$(field "$SOCK" restored)"
        echo "recovered=$(field "$SOCK" recovered)"
    else
        echo "error=the remote Neovim did not start: $(tail -n 3 "$LOG" 2>/dev/null | tr '\n' ' ')"
        exit 5
    fi
fi
if [ -n "$LINK" ]; then
    ln -sfn "$SOCK" "$LINK"
    echo "link=$LINK"
fi
echo "name=$NAME"
echo "dir=$abs"
echo "sock=$SOCK"
echo "nvim=$NVIM"
]]

-- List live sessions as
-- `session=<name>|<start dir>|<attached UIs>|<stale>|<not responding>`;
-- removes what dead sessions left behind.
local LIST = PRELUDE
    .. [[
[ -x "$NVIM" ] || NVIM=$(ls -d "$ROOT"/nvim/*/bin/nvim 2>/dev/null | tail -n 1)
for s in "$ROOT"/run/*.sock; do
    [ -e "$s" ] || continue
    name=$(basename "$s" .sock)
    state "$s"
    st=$?
    if [ "$st" -eq 0 ]; then
        dir=$(dir_of "$name")
        [ -n "$dir" ] || dir=$(field "$s" dir)
        # sessions from before outpost recorded the start directory
        [ -n "$dir" ] || dir=$($T "$NVIM" --server "$s" --remote-expr 'getcwd(-1, -1)' 2>/dev/null)
        uis=$($T "$NVIM" --server "$s" --remote-expr 'len(nvim_list_uis())' 2>/dev/null)
        stale=0
        [ "$(field "$s" stamp)" = "$(current_stamp)" ] || stale=1
        echo "session=$name|$dir|${uis:-0}|$stale|0"
    elif [ "$st" -eq 2 ]; then
        # stuck: report it from what it wrote down, without asking it again
        echo "session=$name|$(dir_of "$name")|0|0|1"
    else
        rm -f "$s" "$ROOT/run/$name.pid"
    fi
done
exit 0
]]

local STOP = PRELUDE
    .. [[
[ -x "$NVIM" ] || NVIM=$(ls -d "$ROOT"/nvim/*/bin/nvim 2>/dev/null | tail -n 1)
SOCK="$ROOT/run/$NAME.sock"
pid=$(pid_of "$NAME")
is_session "$pid" "$SOCK" || pid=""
running() { if [ -n "$pid" ]; then kill -0 "$pid" 2>/dev/null; else [ -S "$SOCK" ]; fi; }
state "$SOCK"
st=$?
if [ "$FORCE" != "1" ] && [ "$st" -ne 1 ]; then
    # What stopping would take with it.
    displays=0
    blocked=0
    if [ "$st" -eq 2 ]; then
        # It cannot be asked what it holds. Not answering is also what a
        # session does while it waits at a prompt in someone's display, so
        # say whether a display's tunnel is up (each tunnel's watcher records
        # its process id next to its link).
        blocked=1
        echo "hung=1"
        for l in "$ROOT"/run/link-*; do
            [ -L "$l" ] || continue
            [ "$(readlink "$l")" = "$SOCK" ] || continue
            w=$(cat "$l.watch" 2>/dev/null)
            [ -n "$w" ] && grep -qaF -- "$l" "/proc/$w/cmdline" 2>/dev/null && displays=$((displays + 1))
        done
    else
        displays=$($T "$NVIM" --server "$SOCK" --remote-expr 'len(nvim_list_uis())' 2>/dev/null)
        displays=${displays:-0}
        ask_list() { $T "$NVIM" --server "$SOCK" --remote-expr "luaeval('table.concat($1(), string.char(10))')" 2>/dev/null; }
        expr() { $T "$NVIM" --server "$SOCK" --remote-expr "$1" 2>/dev/null; }
        if [ "$(expr "luaeval('OutpostUnsaved and OutpostBusy and 1 or 0')")" = 1 ]; then
            unsaved=$(ask_list OutpostUnsaved)
            busy=$(ask_list OutpostBusy)
        else
            # a session from an older outpost: asked in plain Neovim terms,
            # and every terminal with something running in it counts
            unsaved=$(expr 'join(map(filter(getbufinfo({"bufloaded": 1}), {_, b -> b.changed && getbufvar(b.bufnr, "&buftype") ==# ""}), {_, b -> empty(b.name) ? "[No Name]" : fnamemodify(b.name, ":~:.")}), nr2char(10))')
            busy=$(expr 'join(map(filter(getbufinfo({"bufloaded": 1}), {_, b -> getbufvar(b.bufnr, "&buftype") ==# "terminal" && jobwait([getbufvar(b.bufnr, "&channel")], 0)[0] == -1}), {_, b -> "a terminal"}), nr2char(10))')
        fi
        if [ -n "$unsaved" ]; then
            blocked=1
            printf '%s\n' "$unsaved" | while IFS= read -r f; do [ -n "$f" ] && echo "unsaved=$f"; done
        fi
        if [ -n "$busy" ]; then
            blocked=1
            printf '%s\n' "$busy" | while IFS= read -r f; do [ -n "$f" ] && echo "busy=$f"; done
        fi
    fi
    [ "$displays" -gt 0 ] && blocked=1
    echo "displays=$displays"
    if [ "$blocked" -eq 1 ]; then
        echo "blocked=1"
        echo "stopped=0"
        exit 0
    fi
fi
if [ "$st" -eq 1 ] && [ -z "$pid" ]; then
    # nothing running under this name; clear what a dead session left behind
    rm -f "$SOCK" "$ROOT/run/$NAME.pid"
    echo "stopped=0"
    exit 0
fi
# ask it to quit (this saves its layout) and give it a moment, unless it
# cannot be asked
if [ "$st" -eq 0 ]; then
    $T "$NVIM" --server "$SOCK" --remote-send '<C-\><C-N>:qall!<CR>' >/dev/null 2>&1
    i=0
    while [ "$i" -lt 25 ] && running; do i=$((i + 1)); sleep 0.2; done
fi
if running && [ -n "$pid" ]; then
    # it did not quit by itself (stuck, or waiting on something): end the process
    kill "$pid" 2>/dev/null
    i=0
    while [ "$i" -lt 10 ] && running; do i=$((i + 1)); sleep 0.2; done
    running && kill -9 "$pid" 2>/dev/null
    i=0
    while [ "$i" -lt 10 ] && running; do i=$((i + 1)); sleep 0.2; done
fi
if [ -n "$pid" ] && running; then
    echo "stopped=0"
    echo "error=session $NAME could not be stopped"
elif [ -z "$pid" ] && alive "$SOCK"; then
    # still answering and no process id on record (a session from an older
    # outpost): leave its socket alone, or it would become unreachable
    echo "stopped=0"
    echo "error=session $NAME did not quit; it is from an older outpost, stop it from inside"
else
    rm -f "$SOCK" "$ROOT/run/$NAME.pid"
    echo "stopped=1"
fi
]]

---@param extra? table<string, string>
---@return table<string, string>
local function vars(extra)
    return vim.tbl_extend("force", { APP = config.options.appname, VER = config.nvim_version() }, extra or {})
end

---Run one of the scripts and parse its output.
---@param host string
---@param script string
---@param extra? table<string, string>
---@param ssh_opts? string[]
---@return table<string, string|string[]> kv, outpost.Result res
local function run(host, script, extra, ssh_opts)
    local bad = ssh.check_host(host)
    if bad then
        return {}, { code = 255, stdout = "", stderr = bad }
    end
    local res = ssh.script(host, script, vars(extra), ssh_opts)
    return util.parse_kv(res.stdout), res
end

---@class outpost.Probe
---@field home string
---@field os string
---@field arch string
---@field nvim boolean The wanted Neovim version is installed.
---@field stamp? string
---@field has table<string, boolean>

---@param host string
---@return outpost.Probe? probe, string? err
function M.probe(host)
    local kv, res = run(host, PROBE)
    if res.code ~= 0 or not kv.home then
        return nil, ("cannot reach %s: %s"):format(host, vim.trim(res.stderr ~= "" and res.stderr or res.stdout))
    end
    local has = {}
    for k in pairs(kv) do
        local tool = k:match("^has_(.+)$")
        if tool then
            has[tool] = true
        end
    end
    return {
        home = kv.home --[[@as string]],
        os = kv.os --[[@as string]],
        arch = kv.arch --[[@as string]],
        nvim = kv.nvim == "1",
        stamp = kv.stamp --[[@as string?]],
        has = has,
    }
end

---Release asset for a remote architecture.
---@param arch string `uname -m` output
---@return string? url
function M.nvim_url(arch)
    local names = { x86_64 = "x86_64", aarch64 = "arm64", arm64 = "arm64" }
    if not names[arch] then
        return nil
    end
    return config.options.nvim_download_url:format(config.nvim_version(), names[arch])
end

---Install the wanted Neovim on the host. Downloads there; if the host has no
---internet access, downloads locally and uploads.
---@param host string
---@param probe outpost.Probe
---@return boolean ok, string? err
function M.install_nvim(host, probe)
    if probe.os ~= "Linux" then
        return false, ("unsupported remote system %s (only Linux for now)"):format(probe.os)
    end
    local url = M.nvim_url(probe.arch)
    if not url then
        return false, ("no Neovim release for architecture %s"):format(probe.arch)
    end
    local kv, res = run(host, INSTALL, { URL = url, TARBALL = "" })
    if res.code == 3 then
        local cache = vim.fs.joinpath(vim.fn.stdpath("cache"), "outpost")
        vim.fn.mkdir(cache, "p")
        -- keyed by the whole URL: the same file name from another mirror or
        -- version is a different download
        local file = vim.fs.joinpath(cache, vim.fn.sha256(url):sub(1, 12) .. "-" .. vim.fs.basename(url))
        if not vim.uv.fs_stat(file) then
            local dl = util.system({ "curl", "-fsSL", "--retry", "2", "-o", file, url })
            if dl.code ~= 0 then
                os.remove(file)
                return false, "could not download Neovim on either side: " .. vim.trim(dl.stderr)
            end
        end
        M.prepare(host)
        local remote_tmp = (".local/share/%s/host/tmp/nvim-upload.tar.gz"):format(config.options.appname)
        local up = ssh.rsync({ file, host .. ":" .. remote_tmp })
        if up.code ~= 0 then
            return false, "could not upload Neovim: " .. vim.trim(up.stderr)
        end
        kv, res = run(host, INSTALL, { URL = url, TARBALL = probe.home .. "/" .. remote_tmp })
    end
    if res.code ~= 0 or kv.installed ~= "1" then
        return false, "installing Neovim failed: " .. vim.trim(res.stderr ~= "" and res.stderr or res.stdout)
    end
    return true
end

---Create the remote directories.
---@param host string
---@return boolean ok, string? err
function M.prepare(host)
    local _, res = run(host, PREPARE)
    if res.code ~= 0 then
        return false, vim.trim(res.stderr)
    end
    return true
end

---@param host string
---@param stamp string
function M.write_stamp(host, stamp)
    run(host, STAMP, { STAMP = stamp })
end

---@class outpost.Session
---@field name string
---@field dir string
---@field sock string Remote socket path.
---@field nvim? string Remote Neovim binary serving the session.
---@field uis? integer Displays attached to it (from list).
---@field stale? boolean It runs the config from before the last sync.
---@field hung? boolean It is running but does not respond.
---@field restored? integer Files reopened from the previous run (on start).
---@field recovered? integer Files that got unsaved changes back (on start).
---@field link? string Symlink on the host a tunnel should end at (see start).
---@field state? "running"|"started"

---@class outpost.StartOpts
---@field name? string Attach to this running session, wherever it is by now.
---@field link? string Id of the link the tunnel will end at. A display that
---  comes back with the id it had before returns to the session it was last
---  showing, which matters after it switched sessions on the host.
---@field reattach? boolean Only attach; do not start a session.

---Whether a string can be a session name (it becomes part of a file name on
---the host; names outpost makes itself only use these characters).
---@param name any
---@return boolean
function M.valid_name(name)
    -- no slash can appear, so "." and ".." are the only names that would escape
    return type(name) == "string" and name:match("^[%w._-]+$") ~= nil and name ~= "." and name ~= ".."
end

---Error reported when a session to reattach to is not running any more.
M.ENDED = "ended"

---Start (or find) the headless Neovim for `dir`.
---@param host string
---@param dir string
---@param opts? outpost.StartOpts
---@return outpost.Session? session, string? err
function M.start(host, dir, opts)
    opts = opts or {}
    -- both end up in file names on the host
    if opts.name and not M.valid_name(opts.name) then
        return nil, "invalid session name: " .. opts.name
    end
    if opts.link and not opts.link:match("^[%w_-]+$") then
        return nil, "invalid link id: " .. opts.link
    end
    local kv, res = run(host, START, {
        DIR = dir,
        WANT = opts.name or "",
        LINKID = opts.link or "",
        REATTACH = opts.reattach and "1" or "0",
        RESTORE = config.options.restore_layout and "1" or "0",
    })
    if res.code ~= 0 or not kv.sock then
        return nil, kv.error --[[@as string?]] or vim.trim(res.stderr ~= "" and res.stderr or res.stdout)
    end
    return {
        name = kv.name --[[@as string]],
        dir = kv.dir --[[@as string]],
        sock = kv.sock --[[@as string]],
        nvim = kv.nvim --[[@as string]],
        state = kv.state --[[@as "running"|"started"]],
        stale = kv.stale == "1",
        hung = kv.hung == "1",
        restored = tonumber(kv.restored) or 0,
        recovered = tonumber(kv.recovered) or 0,
        link = kv.link --[[@as string?]],
    }
end

-- Directories matching a path prefix, one per line with a trailing slash.
local DIRS = [[
case "$P" in
    "~") P="$HOME/" ;;
    "~/"*) P="$HOME/${P#\~/}" ;;
    "") P="$HOME/" ;;
esac
for d in "$P"*/; do
    [ -d "$d" ] && printf '%s\n' "$d"
done
exit 0
]]

---Run a short script on the host and return its output lines. Blocks, with a
---time limit, so it can be used where nothing may yield (completion).
---@param host string
---@param script string
---@return string[] lines Empty when the host cannot be reached.
local function quick(host, script)
    if ssh.check_host(host) then
        return {}
    end
    -- inside a coroutine this yields, so the editor is not held up
    local res = util.system(ssh.base({ "--", host, "sh -s" }), { stdin = script .. "\n", timeout = 4000 })
    if res.code ~= 0 then
        return {}
    end
    local out = {}
    for line in vim.gsplit(res.stdout or "", "\n", { plain = true, trimempty = true }) do
        table.insert(out, line)
    end
    return out
end

---Directories on the host that start with `prefix` (for completion and the
---directory browser). Blocks; keep the timeout short.
---@param host string
---@param prefix string
---@return string[] dirs Absolute paths with a trailing slash.
function M.dirs(host, prefix)
    return quick(host, "P=" .. util.shellquote(prefix) .. "\n" .. DIRS)
end

---The home directory on the host ("" when it cannot be asked). Blocks briefly.
---@param host string
---@return string
function M.home(host)
    return quick(host, [[printf '%s\n' "$HOME"]])[1] or ""
end

---@param host string
---@param quick? boolean Give up on an unreachable host after a few seconds.
---@return outpost.Session[]? sessions, string? err
function M.list(host, quick)
    local kv, res = run(host, LIST, nil, quick and { "-o", "ConnectTimeout=3" } or nil)
    if res.code ~= 0 then
        return nil, vim.trim(res.stderr)
    end
    local entries = kv.session
    if entries == nil then
        return {}
    end
    if type(entries) == "string" then
        entries = { entries }
    end
    local out = {}
    for _, e in ipairs(entries) do
        local name, dir, uis, stale, hung = e:match("^([^|]+)|(.*)|(%d+)|([01])|([01])$")
        if name then
            table.insert(out, {
                name = name,
                dir = dir,
                sock = "",
                uis = tonumber(uis),
                stale = stale == "1",
                hung = hung == "1",
            })
        end
    end
    return out
end

---@class outpost.StopBlock Why a session was not stopped without `force`.
---@field displays integer Displays attached to it.
---@field unsaved string[] Files with unsaved changes.
---@field busy string[] Programs running in its terminals.
---@field hung boolean It does not answer, so the above could not be asked.

---As a list, whatever parse_kv made of a key that can repeat.
---@param value string|string[]|nil
---@return string[]
local function as_list(value)
    if value == nil then
        return {}
    end
    return type(value) == "table" and value or { value }
end

---Stop a session. Without `force`, one that would take something with it is
---left running and described instead: a display that is attached, unsaved
---changes, programs running in its terminals, or (when it does not answer)
---the fact that none of that can be checked.
---@param host string
---@param name string
---@param opts? { force?: boolean }
---@return boolean stopped, string? err, outpost.StopBlock? blocked
function M.stop(host, name, opts)
    if not M.valid_name(name) then
        return false, "invalid session name: " .. tostring(name)
    end
    local kv = run(host, STOP, { NAME = name, FORCE = (opts and opts.force) and "1" or "0" })
    if kv.blocked == "1" then
        return false,
            nil,
            {
                displays = tonumber(kv.displays) or 0,
                unsaved = as_list(kv.unsaved),
                busy = as_list(kv.busy),
                hung = kv.hung == "1",
            }
    end
    return kv.stopped == "1", kv.error --[[@as string?]]
end

---Sentence saying why a session was not stopped, and how to stop it anyway.
---@param name string
---@param block outpost.StopBlock
---@param anyway string The command that stops it regardless.
---@return string
function M.describe_block(name, block, anyway)
    local parts = {}
    if block.hung then
        table.insert(parts, "it is not responding, so what it holds cannot be checked")
        if block.displays > 0 then
            table.insert(parts, "a display is attached (it may be waiting at a prompt there)")
        end
    else
        if block.displays > 0 then
            table.insert(
                parts,
                block.displays == 1 and "a display is attached" or (block.displays .. " displays are attached")
            )
        end
        if #block.unsaved > 0 then
            table.insert(parts, "unsaved changes in " .. table.concat(block.unsaved, ", "))
        end
        if #block.busy > 0 then
            table.insert(parts, "still running in its terminals: " .. table.concat(block.busy, ", "))
        end
    end
    return ("session %s was left running: %s. %s stops it anyway."):format(name, table.concat(parts, "; "), anyway)
end

-- Load the runtime file again in running sessions (after a sync brought a
-- newer one). The session and everything in it stay as they are.
local RELOAD = PRELUDE
    .. [[
[ -x "$NVIM" ] || NVIM=$(ls -d "$ROOT"/nvim/*/bin/nvim 2>/dev/null | tail -n 1)
for s in "$ROOT"/run/*.sock; do
    [ -S "$s" ] || continue
    name=$(basename "$s" .sock)
    [ -z "$NAME" ] || [ "$NAME" = "$name" ] || continue
    r=$($T "$NVIM" --server "$s" --remote-expr "luaeval('(function() local ok, err = pcall(dofile, vim.env.OUTPOST_ROOT .. \"/runtime/outpost.lua\") return ok and \"ok\" or tostring(err) end)()')" 2>/dev/null)
    if [ "$r" = "ok" ]; then
        echo "reloaded=$name"
    else
        echo "failed=$name"
    fi
done
exit 0
]]

---Reload outpost's runtime in the sessions running on a host.
---@param host string
---@param name? string Only this session.
---@return string[]? reloaded, string[]|string failed_or_err Sessions that did not answer, or why the host could not be asked.
function M.reload(host, name)
    if name and not M.valid_name(name) then
        return nil, "invalid session name: " .. tostring(name)
    end
    local kv, res = run(host, RELOAD, { NAME = name or "" })
    if res.code ~= 0 then
        return nil, vim.trim(res.stderr)
    end
    return as_list(kv.reloaded), as_list(kv.failed)
end

return M
