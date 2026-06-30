local mp = require 'mp'
local options = require 'mp.options'
local utils = require 'mp.utils'

local opts = {
    use_proxies = false,
    proxy_rotation_enabled = false,
    auto_restart_on_failure = false,
    cooldown_hours = 16,
    fallback_to_direct = false,
    ytdl_extractor_profile = "none",
    max_resolution = 2160,
    proxy_domains = "youtube.com,youtu.be",
    debug = false
}
options.read_options(opts, "mpv_proxy_rotate")

-- Maximum auto-rotation attempts before giving up.
local MAX_ROTATION_ATTEMPTS = 5

-- Protocols that bypass yt-dlp entirely.
local non_ytdl_protos = { "rtsp://", "rtmp://", "mms://", "dvb://" }

-- Maps ytdl_extractor_profile name to a function that builds the
-- ytdl-raw-options string given the proxy URL.
local profile_builders = {
    ios_m3u8 = function(px)
        return 'proxy=' .. px .. ',extractor-args="youtube:player_client=ios,formats=missing_pot",format="bv[protocol=m3u8_native][height<=' .. opts.max_resolution .. ']+ba/b"'
    end,
    android_vr = function(px)
        return 'proxy=' .. px .. ',extractor-args="youtube:player_client=android_vr,-android_sdkless"'
    end,
}

----------------------------------------------------------------------
-- State & paths
----------------------------------------------------------------------

local proxies = {}
local proxy_index = {}
local current_proxy_index = 0
local current_proxy_url = nil
local blocked_proxies = {}
local rotating = false
local recent_load_attempts = 0
local proxy_domains = {}

local is_windows = package.config:sub(1, 1) == "\\"
local path_sep = is_windows and "\\" or "/"
local script_dir = mp.get_script_directory() or "."

local function join_path(...)
    return table.concat({...}, path_sep)
end

local proxy_file = join_path(script_dir, "proxies.txt")
local cooldown_file = join_path(script_dir, "proxy_cooldowns.json")

----------------------------------------------------------------------
-- Logging helpers
----------------------------------------------------------------------

local function dprint(...)
    if opts.debug then
        print("[mpv_proxy_rotate]", ...)
    end
end

local function dump_table(t)
    local parts = {}
    for k, v in pairs(t) do
        local kstr = type(k) == "string" and k or tostring(k)
        local vstr = type(v) == "string" and ('"' .. v .. '"') or tostring(v)
        parts[#parts + 1] = kstr .. "=" .. vstr
    end
    return "{" .. table.concat(parts, ", ") .. "}"
end

local function parse_proxy_domains()
    proxy_domains = {}
    local raw = opts.proxy_domains or ""
    raw = raw:match("^%s*(.-)%s*$")
    if raw == "*" then
        proxy_domains = { "*" }
        return
    end
    for domain in raw:gmatch("[^,]+") do
        domain = domain:match("^%s*(.-)%s*$")
        if domain ~= "" then
            table.insert(proxy_domains, domain:lower())
        end
    end
end

----------------------------------------------------------------------
-- Proxy availability
----------------------------------------------------------------------

local function cooldown_seconds()
    return opts.cooldown_hours * 3600
end

-- True when a blocked-at timestamp is old enough to reuse.
local function is_expired(timestamp, now)
    return (now - timestamp) >= cooldown_seconds()
end

-- True when a proxy URL is not blocked or its cooldown has elapsed.
local function is_proxy_available(url, now)
    local blocked_at = blocked_proxies[url]
    return not blocked_at or is_expired(blocked_at, now)
end

local function get_next_proxy()
    if #proxies == 0 then return nil end
    local now = os.time()
    for _ = 1, #proxies do
        current_proxy_index = (current_proxy_index % #proxies) + 1
        local url = proxies[current_proxy_index]
        if is_proxy_available(url, now) then
            blocked_proxies[url] = nil
            return url
        end
    end
    return nil
end

local function count_proxies_left()
    if #proxies == 0 then return 0 end
    local now = os.time()
    local count = 0
    for _, url in ipairs(proxies) do
        if is_proxy_available(url, now) then
            count = count + 1
        end
    end
    return count
end

local function proxy_label(url)
    if not url then return "direct" end
    local i = proxy_index[url]
    if i then return "proxy " .. i end
    return "unknown"
end

----------------------------------------------------------------------
-- Proxy list & cooldown persistence
----------------------------------------------------------------------

-- Returns ok, message. ok is true for valid (including missing-port warnings);
-- false for entries that should be skipped.
local function validate_proxy(url)
    local scheme = url:match("^([a-zA-Z0-9+.-]+)://")
    if not scheme then
        return false, "missing scheme (expected http://, https://, or socks5://)"
    end
    scheme = scheme:lower()
    if not (scheme == "http" or scheme == "https" or scheme == "socks5" or scheme == "socks5h") then
        return false, "unsupported scheme '" .. scheme .. "'"
    end
    local rest = url:match("://(.+)$")
    if not rest or rest == "" then
        return false, "missing host"
    end
    -- strip optional userinfo (user:pass@)
    rest = rest:match("@([^/]*)") or rest
    -- strip any trailing path
    rest = rest:gsub("/.*$", "")
    -- require a host (allow host:port or bare host)
    local host = rest:match("^([^:]+)")
    if not host or host == "" then
        return false, "could not parse host from '" .. rest .. "'"
    end
    if not rest:match(":%d+$") then
        return true, "no explicit port (will use scheme default)"
    end
    return true
end

local function load_proxies()
    proxies = {}
    proxy_index = {}
    local f = io.open(proxy_file, "r")
    if not f then
        dprint("proxy file not found:", proxy_file)
        return
    end
    for line in f:lines() do
        line = line:match("^%s*(.-)%s*$")
        if line ~= "" and not line:find("^#") then
            local ok, msg = validate_proxy(line)
            if ok then
                table.insert(proxies, line)
                proxy_index[line] = #proxies
                if msg then dprint("proxy '" .. line .. "': " .. msg) end
            else
                mp.msg.warn("invalid proxy entry '" .. line .. "': " .. msg)
            end
        end
    end
    f:close()
    dprint("loaded " .. #proxies .. " proxies: " .. dump_table(proxies))
end

local function load_cooldowns()
    local f = io.open(cooldown_file, "r")
    if not f then return end
    local content = f:read("*all")
    f:close()
    local data = utils.parse_json(content)
    if not data then return end
    local now = os.time()
    for url, timestamp in pairs(data) do
        if not is_expired(timestamp, now) then
            blocked_proxies[url] = timestamp
        end
    end
end

local function save_cooldowns()
    local f = io.open(cooldown_file, "w")
    if not f then return end
    local ok, json = pcall(utils.format_json, blocked_proxies)
    if ok and json then f:write(json) end
    f:close()
end

----------------------------------------------------------------------
-- Detection
----------------------------------------------------------------------

local function is_ytdl_applicable()
    local path = mp.get_property("path")
    if not path then return false end
    if not (path:find("://") or path:find("^[a-zA-Z0-9.-]+:[0-9]+")) then
        return false
    end
    if mp.get_property_native("ytdl") == false then
        return false
    end

    local lower = path:lower()
    local domain_ok = false
    for _, domain in ipairs(proxy_domains) do
        if domain == "*" then
            domain_ok = true
            break
        end
        if lower:find(domain, 1, true) then
            domain_ok = true
            break
        end
    end
    if not domain_ok then
        return false
    end

    for _, proto in ipairs(non_ytdl_protos) do
        if lower:find(proto, 1, true) == 1 then
            return false
        end
    end
    return true
end

----------------------------------------------------------------------
-- Proxy selection & application
----------------------------------------------------------------------

local function select_proxy()
    if not opts.use_proxies then
        current_proxy_url = nil
        return false
    end

    local url = get_next_proxy()
    if url then
        current_proxy_url = url
        dprint("selected " .. proxy_label(url))
        return true
    end

    if opts.fallback_to_direct then
        current_proxy_url = nil
        dprint("all proxies blocked, falling back to direct")
        return true
    end

    mp.osd_message("All proxies are blocked!", 5)
    mp.msg.warn("All proxies are blocked and fallback_to_direct is disabled")
    current_proxy_url = nil
    return false
end

local function apply_proxy_settings()
    if not current_proxy_url then
        mp.set_property("file-local-options/proxy", "")
        mp.set_property("file-local-options/ytdl-raw-options", "")
        return
    end

    local px = current_proxy_url
    mp.set_property("file-local-options/proxy", px)

    local builder = profile_builders[opts.ytdl_extractor_profile]
    local ytdl_opts
    if builder then
        ytdl_opts = builder(px)
    else
        -- No extractor profile (default, "none"): apply only the proxy.
        ytdl_opts = "proxy=" .. px .. ","
    end

    mp.set_property("file-local-options/ytdl-raw-options", ytdl_opts)
end

----------------------------------------------------------------------
-- Event handlers
----------------------------------------------------------------------

local function ensure_proxy()
    if not is_ytdl_applicable() then return end
    if not current_proxy_url then
        select_proxy()
    end
    apply_proxy_settings()
end

local function on_load_hook()
    dprint("on_load triggered")
    ensure_proxy()
end

local function on_start_file()
    dprint("start-file triggered")
    ensure_proxy()
end

-- Mark the current proxy as blocked, select the next available proxy,
-- apply its settings, and reload the current file so yt-dlp re-runs with the
-- new proxy applied. Settings are applied before the reload so there is no
-- window where the file loads without a proxy.
local function rotate_proxy()
    if rotating then
        dprint("Rotation already in progress, ignoring duplicate request")
        return
    end
    rotating = true

    local blocked_url = proxies[current_proxy_index]
    dprint("rotating proxy, current: " .. (blocked_url or "none") .. ", blocked count: " .. #blocked_proxies)
    if blocked_url then
        blocked_proxies[blocked_url] = os.time()
        save_cooldowns()
        mp.osd_message("Proxy blocked, rotating...", 3)
        mp.msg.warn("Proxy " .. proxy_label(blocked_url) .. " blocked, rotating...")
    end

    current_proxy_url = nil

    if not select_proxy() then
        rotating = false
        return
    end

    apply_proxy_settings()
    rotating = false

    local path = mp.get_property("path")
    if path then
        mp.commandv("loadfile", path, "replace")
    end
end

local function on_log_message(e)
    if not opts.use_proxies or not opts.proxy_rotation_enabled then return end
    if e.prefix ~= "ytdl_hook" then return end

    local msg = e.text:lower()
    if not (msg:find("sign in") and msg:find("bot")) then return end

    if opts.auto_restart_on_failure then
        if recent_load_attempts >= MAX_ROTATION_ATTEMPTS then
            mp.msg.warn("Too many rotation attempts, giving up")
            mp.osd_message("All proxies blocked!", 5)
            return
        end
        recent_load_attempts = recent_load_attempts + 1
        mp.msg.warn("Bot detection detected, auto-rotating (attempt " .. recent_load_attempts .. "/" .. MAX_ROTATION_ATTEMPTS .. ")")
        rotate_proxy()
    else
        local blocked_url = proxies[current_proxy_index]
        if blocked_url then
            blocked_proxies[blocked_url] = os.time()
            save_cooldowns()
            mp.msg.warn("Blocking " .. proxy_label(blocked_url))
        end
        mp.osd_message("Proxy blocked! Reload to rotate.", 5)
        mp.msg.warn("Bot detection detected, proxy marked as blocked. Reload to use a different proxy.")
    end
end

local function on_file_loaded()
    recent_load_attempts = 0
end

local function show_status()
    if not opts.use_proxies then
        mp.osd_message("⚪ Proxy rotation disabled", 3)
        return
    end

    local available = count_proxies_left()
    local total = #proxies
    local status = current_proxy_url and "🟢" or "🔴"
    local upstream = current_proxy_url and proxy_label(current_proxy_url) or "direct"

    local lines = {
        status .. " Upstream: " .. upstream,
        "Available: " .. available .. "/" .. total,
    }
    if opts.ytdl_extractor_profile ~= "none" then
        lines[#lines + 1] = "📋 Profile: " .. opts.ytdl_extractor_profile
    end
    if not opts.auto_restart_on_failure then
        lines[#lines + 1] = "⛔ Auto-rotate disabled"
    end
    if opts.fallback_to_direct then
        lines[#lines + 1] = "↩️ Fallback to direct: on"
    end

    -- Blocked proxies summary.
    local now = os.time()
    local cd = cooldown_seconds()
    local blocked_count = 0
    local soonest_remaining = nil  -- seconds, shortest cooldown left
    for url, ts in pairs(blocked_proxies) do
        if proxy_index[url] and (now - ts) < cd then
            blocked_count = blocked_count + 1
            local remaining = cd - (now - ts)
            if not soonest_remaining or remaining < soonest_remaining then
                soonest_remaining = remaining
            end
        end
    end
    if blocked_count > 0 then
        if available == 0 then
            -- All blocked: show a compact summary.
            local hours = math.floor(soonest_remaining / 3600)
            lines[#lines + 1] = "⛔ All blocked (next free in " .. hours .. "h)"
        else
            lines[#lines + 1] = "Blocked: " .. blocked_count .. "/" .. total
        end
    end

    mp.osd_message(table.concat(lines, "\n"))
end

----------------------------------------------------------------------
-- Registration & initialization
----------------------------------------------------------------------

if opts.proxy_rotation_enabled and opts.use_proxies then
    mp.enable_messages("info")
else
    mp.enable_messages("warn")
end

mp.add_hook("on_load", -1, on_load_hook)
mp.register_event("start-file", on_start_file)
mp.register_event("shutdown", save_cooldowns)
mp.register_event("log-message", on_log_message)
mp.register_event("file-loaded", on_file_loaded)
mp.add_key_binding("P", "proxy-status", show_status)

parse_proxy_domains()
load_proxies()
load_cooldowns()
save_cooldowns()
