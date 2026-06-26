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
Create a `proxies.txt` file in the same directory as the script (included in release archives). Add one proxy URL per line. Supported proxy types: HTTP, HTTPS, and SOCKS5.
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
| `use_proxies` | `false` | Enable or disable the use of upstream proxies. |
| `proxy_rotation_enabled` | `false` | Enable proxy rotation when a proxy is blocked. |
| `auto_restart_on_failure` | `false` | On failure, automatically restart with the next proxy available. |
| `cooldown_hours` | `16` | How long to block a proxy after a bot challenge. |
| `fallback_to_direct` | `false` | Use a direct connection if all proxies are blocked. |
| `ytdl_extractor_profile` | `none` | YouTube extractor profile to use. Disabled by default; set to `android_vr` or `ios_m3u8` to enable. |
| `max_resolution` | `2160` | Maximum video resolution for the `ios_m3u8` extractor profile. |
| `debug` |  `false` | Enable debug output. |

## Usage

The script automatically starts and configures the proxy whenever you open a URL that triggers `yt-dlp` in mpv.

- **Check Status**: Press `P` (Shift+p) in mpv to show the current proxy status, port, and upstream.

## License

MIT
