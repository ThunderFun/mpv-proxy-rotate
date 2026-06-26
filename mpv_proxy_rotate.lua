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
    debug = false
}
options.read_options(opts, "mpv_proxy_rotate")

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

local proxies = {}
local current_proxy_index = 0
local blocked_proxies = {}
local rotating = false
local current_proxy_url = nil
local recent_load_attempts = 0

local is_windows = package.config:sub(1, 1) == "\\"
local path_sep = is_windows and "\\" or "/"
local script_dir = mp.get_script_directory() or "."

local function join_path(...)
    local parts = {...}
    return table.concat(parts, path_sep)
end

local proxy_file = join_path(script_dir, "proxies.txt")
local cooldown_file = join_path(script_dir, "proxy_cooldowns.json")

local function load_proxies()
    proxies = {}
    local f = io.open(proxy_file, "r")
    if f then
        for line in f:lines() do
            line = line:gsub("%s+", "")
            if line ~= "" and not line:find("^#") then
                table.insert(proxies, line)
            end
        end
        f:close()
    end
    dprint("loaded " .. #proxies .. " proxies: " .. dump_table(proxies))
end

local function load_cooldowns()
    local f = io.open(cooldown_file, "r")
    if f then
        local content = f:read("*all")
        f:close()
        local data = utils.parse_json(content)
        if data then
            local now = os.time()
            local cooldown_sec = opts.cooldown_hours * 3600
            for url, timestamp in pairs(data) do
                if now - timestamp < cooldown_sec then
                    blocked_proxies[url] = timestamp
                end
            end
        end
    end
end

local function save_cooldowns()
    local f = io.open(cooldown_file, "w")
    if f then
        local success, json = pcall(utils.format_json, blocked_proxies)
        if success then f:write(json) end
        f:close()
    end
end

local function get_next_proxy()
    if #proxies == 0 then return nil end
    local now = os.time()
    local cooldown_sec = opts.cooldown_hours * 3600
    for i = 1, #proxies do
        current_proxy_index = (current_proxy_index % #proxies) + 1
        local url = proxies[current_proxy_index]
        if not blocked_proxies[url] or (now - blocked_proxies[url] >= cooldown_sec) then
            blocked_proxies[url] = nil
            return url
        end
    end
    return nil
end

local function count_proxies_left()
    if #proxies == 0 then return 0 end
    local now = os.time()
    local cooldown_sec = opts.cooldown_hours * 3600
    local count = 0
    for _, url in ipairs(proxies) do
        if not blocked_proxies[url] or (now - blocked_proxies[url] >= cooldown_sec) then
            count = count + 1
        end
    end
    return count
end

local function proxy_label(url)
    if not url then return "direct" end
    for i, u in ipairs(proxies) do
        if u == url then return "proxy " .. i end
    end
    return "unknown"
end

local function is_ytdl_applicable()
    local path = mp.get_property("path")
    if not path then return false end
    if not (path:find("://") or path:find("^[a-zA-Z0-9.-]+:[0-9]+")) then
        return false
    end
    if mp.get_property_native("ytdl") == false then
        return false
    end

    local lower_path = path:lower()
    local is_youtube = lower_path:find("youtube%.com") or
                       lower_path:find("youtu%.be") or
                       lower_path:find("googlevideo%.com") or
                       lower_path:find("ytimg%.com")

    if not is_youtube then
        return false
    end

    local non_ytdl_protos = {"rtsp://", "rtmp://", "mms://", "dvb://"}
    for _, proto in ipairs(non_ytdl_protos) do
        if lower_path:find(proto, 1, true) == 1 then
            return false
        end
    end
    return true
end

local function apply_proxy_settings()
    if not current_proxy_url then
        mp.set_property("file-local-options/proxy", "")
        mp.set_property("file-local-options/ytdl-raw-options", "")
        return
    end
    local px = current_proxy_url
    mp.set_property("file-local-options/proxy", px)

    local ytdl_opts
    if opts.ytdl_extractor_profile == "ios_m3u8" then
        -- iOS player client with m3u8_native format selection and resolution cap.
        ytdl_opts = 'proxy=' .. px .. ',extractor-args="youtube:player_client=ios,formats=missing_pot",format="bv[protocol=m3u8_native][height<=' .. opts.max_resolution .. ']+ba/b"'
    elseif opts.ytdl_extractor_profile == "android_vr" then
        -- Android VR player client.
        ytdl_opts = 'proxy=' .. px .. ',extractor-args="youtube:player_client=android_vr,-android_sdkless"'
    else
        -- No extractor profile (default, "none"): apply only the proxy.
        ytdl_opts = "proxy=" .. px .. ","
    end

    mp.set_property("file-local-options/ytdl-raw-options", ytdl_opts)
end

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

local function on_load_hook()
    dprint("on_load_hook triggered")
    if not is_ytdl_applicable() then
        return
    end
    if not current_proxy_url then
        select_proxy()
    end
    apply_proxy_settings()
end

local function on_start_file()
    dprint("on_start_file triggered")
    if not is_ytdl_applicable() then
        return
    end
    if not current_proxy_url then
        select_proxy()
    end
    apply_proxy_settings()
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
    dprint("rotating proxy, current: " .. tostring(blocked_url or "none") .. ", blocked count: " .. tostring(#blocked_proxies))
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

mp.add_hook("on_load", -1, on_load_hook)
mp.register_event("start-file", on_start_file)
mp.register_event("shutdown", save_cooldowns)

if opts.proxy_rotation_enabled and opts.use_proxies then
    mp.enable_messages("info")
else
    mp.enable_messages("warn")
end

mp.register_event("log-message", function(e)
    if not opts.use_proxies or not opts.proxy_rotation_enabled then return end
    if e.prefix == "ytdl_hook" then
        local msg = e.text:lower()
        if msg:find("sign in") and msg:find("bot") then
            if opts.auto_restart_on_failure then
                if recent_load_attempts >= 5 then
                    mp.msg.warn("Too many rotation attempts, giving up")
                    mp.osd_message("All proxies blocked!", 5)
                    return
                end
                recent_load_attempts = recent_load_attempts + 1
                mp.msg.warn("Bot detection detected, auto-rotating (attempt " .. tostring(recent_load_attempts) .. "/5)")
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
    end
end)

mp.register_event("file-loaded", function()
    recent_load_attempts = 0
end)

local function show_status()
    if not opts.use_proxies then
        mp.osd_message("⚪ Proxy rotation disabled", 3)
        return
    end
    local available = count_proxies_left()
    local total = #proxies
    local status = current_proxy_url and "🟢" or "🔴"
    local upstream = current_proxy_url and proxy_label(current_proxy_url) or "direct"
    local msg = status .. " Upstream: " .. upstream .. "\nAvailable: " .. available .. "/" .. total
    if opts.ytdl_extractor_profile ~= "none" then
        msg = msg .. "\n📋 Profile: " .. opts.ytdl_extractor_profile
    end
    if not opts.auto_restart_on_failure then
        msg = msg .. "\n⛔ Auto-rotate disabled"
    end
    if opts.fallback_to_direct then
        msg = msg .. "\n↩️ Fallback to direct: on"
    end
    mp.osd_message(msg)
end

mp.add_key_binding("P", "proxy-status", show_status)

load_proxies()
load_cooldowns()
save_cooldowns()
