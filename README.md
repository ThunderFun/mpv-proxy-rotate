# Proxy rotation script for mpv

A lua script to rotate proxies on failure for mpv.

> **Requires mpv above v0.41.0.**

## Installation

First, locate your mpv `scripts` directory:
- **Linux/macOS**: `~/.config/mpv/scripts/`
- **Windows**: `%APPDATA%\mpv\scripts\`

### Install from a release
1. Download the latest `mpv-proxy-rotate.zip` from the [releases page](../../releases).
2. Extract the archive. It contains a `mpv-proxy-rotate/` folder with `main.lua` and `proxies.txt` inside.
3. Move the `mpv-proxy-rotate` folder into your mpv `scripts` directory.

After installing, the layout should look like:

```
mpv/scripts/mpv-proxy-rotate/
├── main.lua
└── proxies.txt
```

### Manual install
1. Create a new folder named `mpv-proxy-rotate` inside your mpv `scripts` directory:
   - **Linux/macOS**: `~/.config/mpv/scripts/mpv-proxy-rotate/`
   - **Windows**: `%APPDATA%\mpv\scripts\mpv-proxy-rotate\`
2. Copy the Lua script (`mpv_proxy_rotate.lua`) into that folder and rename it to `main.lua`.
3. Copy `proxies.txt` into the same folder.

### Proxy List (`proxies.txt`)
Create a `proxies.txt` file in the same directory as the script (included in release archives). Add one proxy URL per line. Supported proxy schemes: `http`, `https`, `socks5`, and `socks5h`. Invalid entries are skipped and reported in the terminal at startup.
```text
socks5://127.0.0.1:1080
http://proxy.example.com:8080
https://proxy.example.com:8443
# Lines starting with # are ignored
```

### Script Options
The following options are defined in the Lua script with default values. You can modify them directly in `mpv_proxy_rotate.lua`, or override them via `script-opts/mpv_proxy_rotate.conf` or the command line:

| Option | Default | Description |
| :--- | :--- | :--- |
| `use_proxies` | `false` | Enable or disable the use of proxies. |
| `proxy_rotation_enabled` | `false` | Enable proxy rotation when a proxy is blocked. |
| `auto_restart_on_failure` | `false` | On failure, automatically restart with the next proxy available. |
| `cooldown_hours` | `16` | How long to block a proxy after a bot challenge. |
| `fallback_to_direct` | `false` | Use a direct connection if all proxies are blocked. |
| `ytdl_extractor_profile` | `none` | YouTube extractor profile to use. Disabled by default. Set to any yt-dlp YouTube player client name (e.g. `visionos`, `web_embedded`, `android`, `tv`), or to one of the presets: `ios_m3u8` (m3u8 formats, respects `max_resolution`) or `android_vr` (excludes the sdkless client). |
| `max_resolution` | `2160` | Maximum video resolution for the `ios_m3u8` extractor profile. |
| `proxy_domains` | domains | Comma-separated list of domains that trigger the proxy. Use `*` to proxy all yt-dlp URLs. |
| `enable_reliability_monitoring` | `false` | Master toggle for the reliability features (tiered selection, block/slow counts, cache monitoring). When disabled, the script uses simple sequential round-robin selection and cooldown-only blocking. |
| `slow_monitor_delay` | `30` | Seconds of playback before reliability monitoring begins (warmup). |
| `slow_monitor_duration` | `30` | Length of the reliability monitoring window in seconds. |
| `slow_pause_threshold` | `3` | Number of `paused-for-cache` transitions during the window that flag a proxy slow. |
| `slow_cache_duration_min` | `10` | Flag the proxy slow if `demuxer-cache-duration` stays below this (seconds) for consecutive samples. A single dip does not count. |
| `debug` |  `false` | Enable debug output. |

## Usage

The script automatically starts and configures the proxy whenever you open a yt-dlp URL matching one of the configured `proxy_domains` (or all yt-dlp URLs if set to `*`).

- **Check Status**: Press `P` (Shift+p) in mpv to show the current proxy status.

### Proxy selection

Proxies are used in round-robin order. With `enable_reliability_monitoring`, selection is least-bad: fewest `block_count`, then fewest `slow_count`, then oldest `last_good_at` — with a rotating cursor so fresh, equally-ranked proxies spread evenly.

Proxies in cooldown are skipped in both modes; slow proxies are never skipped, they only rank lower.

### Reliability monitoring

Disabled by default; set `enable_reliability_monitoring=yes`. After `slow_monitor_delay` seconds of playback (pauses don't count), the current proxy is watched for `slow_monitor_duration` seconds, counting `paused-for-cache` transitions and sampling `demuxer-cache-duration`. At window close, the proxy is flagged slow if the pause count reached `slow_pause_threshold` or the cache stayed below `slow_cache_duration_min` for consecutive samples. A clean window decays `block_count` and `slow_count` by 1.

Notes:
- Requires mpv caching (e.g. `--cache=yes`) for the pause signal; cache-duration detection works without it.
- A file ending before its window closes (short, skipped, or bot-blocked) gets no verdict.
- `demuxer-cache-duration` is often unavailable; if it never samples, slow detection falls back to pause counts. A single low sample is ignored — only consecutive lows count.
- Fast `paused-for-cache` transitions may be undercounted, so `slow_pause_threshold` is a lower bound on stalls.

### Persistence

Stats persist to `proxy_cooldowns.json` next to the script via atomic writes; proxies removed from `proxies.txt` are dropped on save. Counts carry across sessions and mode switches; delete the file to reset.

## License

MIT
