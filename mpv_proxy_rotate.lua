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
    enable_reliability_monitoring = false,
    slow_monitor_delay = 30,
    slow_monitor_duration = 30,
    slow_pause_threshold = 3,
    slow_cache_duration_min = 10,
    debug = false
}
options.read_options(opts, "mpv_proxy_rotate")

-- Clamp monitoring thresholds to sane floors.
if type(opts.slow_pause_threshold) ~= "number" or opts.slow_pause_threshold < 1 then
    opts.slow_pause_threshold = 1
end
if type(opts.slow_cache_duration_min) ~= "number" or opts.slow_cache_duration_min < 0 then
    opts.slow_cache_duration_min = 0
end
if type(opts.slow_monitor_delay) ~= "number" or opts.slow_monitor_delay < 0 then
    opts.slow_monitor_delay = 0
end
if type(opts.slow_monitor_duration) ~= "number" or opts.slow_monitor_duration < 1 then
    opts.slow_monitor_duration = 1
end

-- Restore defaults on invalid input; clamp negatives to a sane floor.
if type(opts.cooldown_hours) ~= "number" then
    opts.cooldown_hours = 16
elseif opts.cooldown_hours < 0 then
    opts.cooldown_hours = 0  -- 0: no cooldown
end
if type(opts.max_resolution) ~= "number" then
    opts.max_resolution = 2160
elseif opts.max_resolution < 1 then
    opts.max_resolution = 1
end

-- Maximum auto-rotation attempts before giving up.
local MAX_ROTATION_ATTEMPTS = 5

-- Sampling interval (seconds) for demuxer-cache-duration.
local SAMPLE_INTERVAL_SECS = 2

-- Consecutive low samples required to flag slow on cache duration. A single
-- dip (refill cycle, keyframe, decoder spike) is normal on a fast proxy;
-- a slow proxy stays low. Run length, not minimum, is the right signal.
local SLOW_CACHE_RUN = 2

-- Protocols that bypass yt-dlp entirely.
local non_ytdl_protos = { "rtsp://", "rtmp://", "mms://", "dvb://" }

-- Preset builders for ytdl_extractor_profile values that need extra
-- extractor args beyond the player_client name. Any other value is passed
-- through as a plain player_client (see apply_proxy_settings), so new
-- yt-dlp clients work without script changes.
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
local current_proxy_index = 0  -- used only by sequential round-robin selection
local current_proxy_url = nil
local proxy_stats = {}  -- url -> stats record (blocked_at, block_count, slow_count, last_good_at)
local rotating = false
local preserve_proxy_on_reload = false  -- keep the rotated proxy across its own reload
local recent_load_attempts = 0
local proxy_domains = {}

-- Reliability monitoring state.
local monitor = {
    active = false,       -- a monitoring window is open
    url = nil,            -- proxy being monitored (nil when inactive)
    pause_count = 0,      -- paused-for-cache transitions this window
    low_run = 0,          -- consecutive samples below the slow threshold
    max_low_run = 0,      -- longest run of consecutive low samples this window
}
local warmup_timer = nil  -- one-shot timer that arms the window
local finish_timer = nil  -- one-shot timer that closes the window
local sample_timer = nil  -- periodic timer for cache-duration samples

local is_windows = package.config:sub(1, 1) == "\\"
local path_sep = is_windows and "\\" or "/"

-- mp.get_script_directory() is nil for single-file installs; fall back to
-- the config directory (where proxies.txt will be found) instead of the CWD.
local script_dir = mp.get_script_directory()
if not script_dir then
    local found = mp.find_config_file("proxies.txt")
    if found then
        script_dir = utils.split_path(found)
    end
end
script_dir = script_dir or "."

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
        local trimmed = domain:match("^%s*(.-)%s*$")
        if trimmed ~= "" then
            table.insert(proxy_domains, trimmed:lower())
        end
    end
end

----------------------------------------------------------------------
-- Cooldown helpers
----------------------------------------------------------------------

local function cooldown_seconds()
    return opts.cooldown_hours * 3600
end

-- True when a blocked-at timestamp is old enough to reuse.
local function is_expired(timestamp, now)
    return (now - timestamp) >= cooldown_seconds()
end

-- Returns the stats record for url, creating a fresh one if missing.
local function get_stats(url)
    local s = proxy_stats[url]
    if not s then
        s = { blocked_at = 0, block_count = 0, slow_count = 0, last_good_at = 0 }
        proxy_stats[url] = s
    end
    return s
end

----------------------------------------------------------------------
-- Proxy list & cooldown persistence
----------------------------------------------------------------------

-- Returns ok, message. ok is true for valid (msg is nil or a warning);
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
    rest = rest:match("@([^/]*)") or rest  -- strip userinfo (user:pass@)
    rest = rest:gsub("/.*$", "")           -- strip trailing path
    -- IPv6 literals are bracketed; handle separately to avoid splitting on
    -- the address's own colons.
    local v6 = rest:match("^%[([%x:]+)%]")
    if v6 then
        if rest:match("^%[[%x:]+%]:(%d+)$") then
            return true
        end
        return true, "no explicit port"
    end
    local host = rest:match("^([^:]+)")    -- host or host:port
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
        if opts.use_proxies then
            mp.msg.warn("proxies.txt not found at " .. proxy_file)
        end
        return
    end
    for line in f:lines() do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" and not trimmed:find("^#") then
            local ok, msg = validate_proxy(trimmed)
            if ok then
                table.insert(proxies, trimmed)
                proxy_index[trimmed] = #proxies
                if msg then dprint("proxy '" .. trimmed .. "': " .. msg) end
            else
                mp.msg.warn("invalid proxy entry '" .. trimmed .. "': " .. msg)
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
    if type(data) ~= "table" then return end
    local now = os.time()
    for url, entry in pairs(data) do
        -- Legacy {url: number} shape: preserve cooldown, drop counts.
        if type(entry) == "number" then
            if not is_expired(entry, now) then
                get_stats(url).blocked_at = entry
            end
        elseif type(entry) == "table" then
            local s = get_stats(url)
            s.block_count = tonumber(entry.block_count) or 0
            s.slow_count = tonumber(entry.slow_count) or 0
            s.last_good_at = tonumber(entry.last_good_at) or 0
            local ba = tonumber(entry.blocked_at) or 0
            if ba ~= 0 and not is_expired(ba, now) then
                s.blocked_at = ba
            else
                s.blocked_at = 0  -- cooldown elapsed or never blocked
            end
        end
    end
end

-- Persist proxy stats as full records in every mode, so a prior monitoring
-- run's counts survive a simple-mode session. Atomic (temp + rename) and
-- skips proxies removed from proxies.txt.
local function save_cooldowns()
    local to_write = {}
    for url, s in pairs(proxy_stats) do
        if proxy_index[url] then
            to_write[url] = s
        end
    end
    local ok, json = pcall(utils.format_json, to_write)
    if not ok or not json then return end

    local tmp = cooldown_file .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return end
    f:write(json)
    f:close()

    -- Fall back to a direct write if rename fails (e.g. target open on Windows).
    if not os.rename(tmp, cooldown_file) then
        f = io.open(cooldown_file, "w")
        if f then f:write(json); f:close() end
        os.remove(tmp)
    end
end

----------------------------------------------------------------------
-- Stats helpers
----------------------------------------------------------------------

-- True when a proxy URL is not blocked or its cooldown has elapsed.
local function is_proxy_available(url, now)
    local s = proxy_stats[url]
    if not s or not s.blocked_at or s.blocked_at == 0 then return true end
    return is_expired(s.blocked_at, now)
end

-- Mark url as bot-blocked now. Always sets cooldown; bumps block_count only
-- when reliability monitoring is enabled.
local function mark_blocked(url)
    if not url then return end
    local s = get_stats(url)
    s.blocked_at = os.time()
    if opts.enable_reliability_monitoring then
        s.block_count = s.block_count + 1
    end
    save_cooldowns()
end

----------------------------------------------------------------------
-- Proxy selection
----------------------------------------------------------------------

-- Sequential round-robin among available proxies.
-- Used when enable_reliability_monitoring is disabled.
local function get_next_proxy_sequential()
    if #proxies == 0 then return nil end
    local now = os.time()
    for _ = 1, #proxies do
        current_proxy_index = (current_proxy_index % #proxies) + 1
        local url = proxies[current_proxy_index]
        if is_proxy_available(url, now) then
            -- Clear any expired cooldown on the chosen proxy.
            local s = proxy_stats[url]
            if s then s.blocked_at = 0 end
            return url
        end
    end
    return nil
end

-- Least-bad selection (monitoring mode): fewest block_count, then fewest
-- slow_count, then oldest last_good_at (LRU). A rotating cursor breaks the
-- last_good_at tie so fresh proxies spread instead of clustering on #1.
-- Proxies in cooldown are skipped entirely.
local tiered_lru_cursor = 0
local function get_next_proxy_tiered()
    if #proxies == 0 then return nil end
    local now = os.time()
    local n = #proxies
    local best_url, best_bc, best_sc, best_lg, best_tb = nil, nil, nil, nil, nil
    for i, url in ipairs(proxies) do
        if is_proxy_available(url, now) then
            local s = proxy_stats[url] or {}
            local bc = s.block_count or 0
            local sc = s.slow_count or 0
            local lg = s.last_good_at or 0
            local tb = (i - tiered_lru_cursor - 1) % n
            if not best_url
               or bc < best_bc
               or (bc == best_bc and sc < best_sc)
               or (bc == best_bc and sc == best_sc and lg < best_lg)
               or (bc == best_bc and sc == best_sc and lg == best_lg and tb < best_tb)
            then
                best_url, best_bc, best_sc, best_lg, best_tb = url, bc, sc, lg, tb
            end
        end
    end
    if best_url then
        local s = proxy_stats[best_url]
        if s then s.blocked_at = 0 end
        tiered_lru_cursor = proxy_index[best_url] % n
    end
    return best_url
end

-- Select the next proxy to use. Sequential round-robin when
-- enable_reliability_monitoring is disabled, tiered least-bad selection
-- when enabled.
local function get_next_proxy()
    if opts.enable_reliability_monitoring then
        return get_next_proxy_tiered()
    end
    return get_next_proxy_sequential()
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
-- Detection
----------------------------------------------------------------------

local function is_ytdl_applicable()
    local path = mp.get_property("path")
    if not path then return false end
    if not path:find("://") then return false end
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
        -- Match the URL's host, anchored to a boundary so "youtube.com"
        -- matches itself and subdomains but not "notyoutube.com".
        local authority = lower:match("://([^/]*)") or ""
        local host_part = authority:match("@(.*)") or authority
        host_part = host_part:match("^([^:]+)") or host_part
        host_part = host_part:gsub("^%[(.*)%]$", "%1")
        if host_part == domain
           or host_part:sub(-#domain - 1) == "." .. domain
        then
            domain_ok = true
            break
        end
    end
    if not domain_ok then return false end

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
        mp.msg.info("Using " .. proxy_label(url) .. " of " .. #proxies)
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

    local profile = opts.ytdl_extractor_profile
    if type(profile) ~= "string" then profile = "none" end

    local builder = profile_builders[profile]
    local ytdl_opts
    if builder then
        ytdl_opts = builder(px)
    elseif profile ~= "none" and profile ~= "" then
        -- Treat any other value as a player_client list. Commas are
        -- allowed and stay safe inside the quoted extractor-args value;
        -- quotes are rejected to keep the option string intact.
        profile = profile:gsub(",,", ","):gsub("^,", ""):gsub(",$", "")
        if profile ~= "" and profile:match("^[%w_%-,]+$") then
            ytdl_opts = 'proxy=' .. px .. ',extractor-args="youtube:player_client=' .. profile .. '"'
        else
            mp.msg.warn("ytdl_extractor_profile '" .. profile
                .. "' contains invalid characters, using proxy only")
            ytdl_opts = "proxy=" .. px .. ","
        end
    else
        ytdl_opts = "proxy=" .. px .. ","  -- no profile: proxy only
    end

    mp.set_property("file-local-options/ytdl-raw-options", ytdl_opts)
end

----------------------------------------------------------------------
-- Reliability monitoring
----------------------------------------------------------------------
-- One monitoring window is in flight at most (monitor.active). The timers
-- {warmup_timer, sample_timer, finish_timer} and the warmup_callback
-- observer are non-nil iff scheduled. finish_monitoring is the only path
-- that judges a proxy; the reset routines are neutral.

-- Stored so cancel_warmup can unobserve it (unobserve matches by identity).
local warmup_callback = nil

local function cancel_warmup()
    if warmup_timer then warmup_timer:kill(); warmup_timer = nil end
    if warmup_callback then
        mp.unobserve_property(warmup_callback)
        warmup_callback = nil
    end
end

local function kill_window_timers()
    if sample_timer then sample_timer:kill(); sample_timer = nil end
    if finish_timer then finish_timer:kill(); finish_timer = nil end
end

-- Neutral reset of all monitor state. Called on end-file and shutdown.
local function reset_monitor_state()
    cancel_warmup()
    kill_window_timers()
    monitor.active = false
    monitor.url = nil
    monitor.pause_count = 0
    monitor.low_run = 0
    monitor.max_low_run = 0
end

-- Close the window and judge the proxy: bump slow_count if a threshold was
-- crossed, else decay counts and stamp last_good_at. No-op if inactive.
local function finish_monitoring()
    if not monitor.active then return end
    monitor.active = false

    if sample_timer then sample_timer:kill() end
    sample_timer = nil
    if finish_timer then finish_timer:kill() end
    finish_timer = nil

    local url = monitor.url
    monitor.url = nil
    if not url then return end

    local flagged_slow = false
    if monitor.pause_count >= opts.slow_pause_threshold then
        flagged_slow = true
        mp.msg.warn("Proxy " .. proxy_label(url) .. " slow: "
            .. monitor.pause_count .. " cache pauses during monitoring")
    end
    -- Flag slow only if the cache stayed below the threshold for a sustained
    -- run, not a single dip. A fast proxy fluctuates; a slow one stays low.
    if monitor.max_low_run >= SLOW_CACHE_RUN then
        flagged_slow = true
        mp.msg.warn("Proxy " .. proxy_label(url) .. " slow: cache duration below "
            .. opts.slow_cache_duration_min .. "s for "
            .. (monitor.max_low_run * SAMPLE_INTERVAL_SECS) .. "s")
    end

    local s = get_stats(url)
    if flagged_slow then
        s.slow_count = s.slow_count + 1
    else
        if s.block_count > 0 then s.block_count = s.block_count - 1 end
        if s.slow_count > 0 then s.slow_count = s.slow_count - 1 end
        s.last_good_at = os.time()
    end
    save_cooldowns()
end

-- Open the monitoring window for current_proxy_url. Closes any in-flight
-- window first so a stale one can't bleed into the new one.
local function begin_monitoring()
    if monitor.active then finish_monitoring() end
    cancel_warmup()
    kill_window_timers()

    monitor.url = current_proxy_url
    if not monitor.url then return end
    monitor.pause_count = 0
    monitor.low_run = 0
    monitor.max_low_run = 0
    monitor.active = true
    sample_timer = mp.add_periodic_timer(SAMPLE_INTERVAL_SECS, function()
        if not monitor.active then return end
        -- Skip nil and <1s samples: the property reads 0 during load,
        -- seek, and decoder-stall states unrelated to proxy throughput.
        local dur = mp.get_property_number("demuxer-cache-duration")
        if not dur or dur < 1 then return end
        -- Track consecutive low samples; a single dip doesn't flag slow.
        if dur < opts.slow_cache_duration_min then
            monitor.low_run = monitor.low_run + 1
            if monitor.low_run > monitor.max_low_run then
                monitor.max_low_run = monitor.low_run
            end
        else
            monitor.low_run = 0
        end
    end)
    finish_timer = mp.add_timeout(opts.slow_monitor_duration, finish_monitoring)
end

-- Arm the warmup: start the window after slow_monitor_delay seconds of
-- playback (via playback-time, so pausing doesn't advance it). A wall-clock
-- backstop covers streams that never report playback-time.
local function arm_warmup()
    cancel_warmup()
    if not opts.enable_reliability_monitoring then return end
    if not opts.use_proxies or not current_proxy_url then return end

    local armed = false
    local function start_window(name, value)
        if armed then return end
        -- observe_property delivers an initial notification, so only arm
        -- once playback-time reaches the delay; the backstop timer (called
        -- with no arguments) covers streams that never report it.
        if name == "playback-time" then
            if type(value) ~= "number" or value < opts.slow_monitor_delay then
                return
            end
        end
        armed = true
        cancel_warmup()
        begin_monitoring()
    end
    warmup_callback = start_window
    mp.observe_property("playback-time", "number", start_window)
    warmup_timer = mp.add_timeout(opts.slow_monitor_delay * 3, start_window)
end

----------------------------------------------------------------------
-- Event handlers
----------------------------------------------------------------------

local function ensure_proxy()
    if not is_ytdl_applicable() then return end
    if not current_proxy_url then
        -- Only apply settings on a successful selection; on failure leave
        -- the prior proxy in place rather than silently going direct.
        if not select_proxy() then return end
    end
    apply_proxy_settings()
end

local function on_load_hook()
    dprint("on_load triggered")
    ensure_proxy()
end

-- Reset proxy selection for the new file. Monitoring teardown happens on
-- end-file, not here, so advancing the playlist doesn't kill the window
-- of a file still playing. A rotation reload keeps the proxy that
-- rotate_proxy just selected; other new files pick a fresh one.
local function on_start_file()
    dprint("start-file triggered")
    if not preserve_proxy_on_reload then
        current_proxy_url = nil
    end
    preserve_proxy_on_reload = false
    ensure_proxy()
end

-- Mark the current proxy blocked, select and apply the next available one,
-- and reload so yt-dlp re-runs with the new proxy.
local function rotate_proxy()
    if rotating then
        dprint("Rotation already in progress, ignoring duplicate request")
        return
    end
    rotating = true

    local blocked_url = current_proxy_url
    dprint("rotating proxy, current: " .. (blocked_url or "none"))

    -- Judge the in-flight window before recording the block, so the slow
    -- signal is never lost to a race with window close.
    if monitor.active then finish_monitoring() end
    cancel_warmup()

    if blocked_url then
        mark_blocked(blocked_url)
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
        -- Keep the proxy we just selected through the reload; without this,
        -- the reload's start-file would re-select and skip it entirely.
        preserve_proxy_on_reload = true
        mp.commandv("loadfile", path, "replace")
    end
end

-- Bot detection is inferred from ytdl_hook's error output. mpv advises
-- against parsing log messages, but no structured signal exists; a missed
-- match just means no rotation for that file.
local function on_log_message(e)
    if not opts.use_proxies or not opts.proxy_rotation_enabled then return end
    -- Match the ytdl_hook prefix loosely, so a renamed hook still triggers.
    if not e.prefix or not e.prefix:find("ytdl_hook", 1, true) then return end

    local msg = e.text:lower()
    if not (msg:find("sign in") and msg:find("bot")) then return end

    if opts.auto_restart_on_failure then
        if recent_load_attempts >= MAX_ROTATION_ATTEMPTS then
            mp.msg.warn("Too many rotation attempts, giving up")
            mp.osd_message("All proxies blocked!", 5)
            return
        end
        recent_load_attempts = recent_load_attempts + 1
        mp.msg.warn("Bot detection triggered, auto-rotating (attempt "
            .. recent_load_attempts .. "/" .. MAX_ROTATION_ATTEMPTS .. ")")
        rotate_proxy()
    else
        local blocked_url = current_proxy_url
        if blocked_url then
            mark_blocked(blocked_url)
            mp.msg.warn("Blocking " .. proxy_label(blocked_url))
        end
        mp.osd_message("Proxy blocked! Reload to rotate.", 5)
        mp.msg.warn("Bot detection triggered, proxy marked as blocked. "
            .. "Reload to use a different proxy.")
    end
end

local function on_file_loaded()
    recent_load_attempts = 0
    arm_warmup()
end

-- end-file: the monitored file ended. Neutral-reset any in-flight window
-- (short/skipped files get no verdict), so playlist advance doesn't kill
-- the window of a file still playing.
local function on_end_file()
    reset_monitor_state()
end

local function show_status()
    if not opts.use_proxies then
        mp.osd_message("Proxy rotation disabled", 3)
        return
    end

    local available = count_proxies_left()
    local total = #proxies
    local upstream = current_proxy_url and proxy_label(current_proxy_url) or "direct"

    -- Upstream line, with per-proxy counts appended when non-zero (monitoring only).
    local upstream_line = "Upstream: " .. upstream
    if opts.enable_reliability_monitoring and current_proxy_url then
        local s = proxy_stats[current_proxy_url]
        if s and (s.block_count > 0 or s.slow_count > 0) then
            upstream_line = upstream_line
                .. " (blocks=" .. (s.block_count or 0)
                .. ", slow=" .. (s.slow_count or 0) .. ")"
        end
    end

    local lines = {
        upstream_line,
        "Available: " .. available .. "/" .. total,
    }
    if opts.ytdl_extractor_profile ~= "none" then
        lines[#lines + 1] = "Profile: " .. opts.ytdl_extractor_profile
    end
    if not opts.auto_restart_on_failure then
        lines[#lines + 1] = "Auto-rotate: disabled"
    end
    if opts.fallback_to_direct then
        lines[#lines + 1] = "Fallback to direct: on"
    end

    -- Blocked + slow summaries.
    local now = os.time()
    local cd = cooldown_seconds()
    local blocked_count = 0
    local slow_count = 0
    local soonest_remaining = nil  -- shortest cooldown left (seconds)
    for url, s in pairs(proxy_stats) do
        if proxy_index[url] then  -- only proxies still in proxies.txt
            if s.blocked_at and s.blocked_at ~= 0 and (now - s.blocked_at) < cd then
                blocked_count = blocked_count + 1
                local remaining = cd - (now - s.blocked_at)
                if not soonest_remaining or remaining < soonest_remaining then
                    soonest_remaining = remaining
                end
            else
                if (s.slow_count or 0) > 0 then  -- not in cooldown: count as slow
                    slow_count = slow_count + 1
                end
            end
        end
    end
    if blocked_count > 0 then
        if available == 0 then
            local hours = math.floor(soonest_remaining / 3600)
            lines[#lines + 1] = "All blocked (next free in " .. hours .. "h)"
        else
            lines[#lines + 1] = "Blocked: " .. blocked_count .. "/" .. total
        end
    end
    if opts.enable_reliability_monitoring and slow_count > 0 then
        lines[#lines + 1] = "Slow: " .. slow_count .. "/" .. total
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
mp.register_event("end-file", on_end_file)
mp.register_event("shutdown", function()
    reset_monitor_state()
    save_cooldowns()  -- lossless in every mode; only the startup save is gated
end)
mp.register_event("log-message", on_log_message)
mp.register_event("file-loaded", on_file_loaded)
mp.add_key_binding("P", "proxy-status", show_status)

-- Count false->true paused-for-cache transitions while a window is active.
-- The monitor.active guard makes this a no-op when monitoring is disabled.
mp.observe_property("paused-for-cache", "native", function(_, value)
    if monitor.active and value == true then
        monitor.pause_count = monitor.pause_count + 1
    end
end)

parse_proxy_domains()
load_proxies()
load_cooldowns()
-- Startup save is monitoring-only: it prunes dropped and expired entries, and
-- skipping it in simple mode leaves a prior monitoring run's file untouched.
if opts.enable_reliability_monitoring then
    save_cooldowns()
end

