# <img src="Assets/AppIcon.png" alt="Dose icon" width="48" height="48" align="center"> Dose

A macOS menu bar monitor for Codex, Claude Code and OpenCode. One icon shows the remaining quota on two concentric tracks.

| Track | Quota shown |
| --- | --- |
| Outer, blue | Codex, weekly when available |
| Inner, orange | Claude Code subscription, the tightest weekly limit when available |

The center counts down to the nearest weekly reset among the displayed tracks. If only shorter windows have reset times, it shows the nearest of those. The menu bar shows available tracks and a white countdown on a transparent background. The panel keeps both positions and uses the selected track’s color for the countdown. Use **Settings → Center countdown** to pin a client. An expired window or missing snapshot leaves the track unfilled. The panel distinguishes expired, unavailable and genuinely exhausted quotas.

**Usage by chat** ranks all three clients together over a rolling 24 hours or 7 days. The first five are visible immediately. **Show all** expands the list. Each badge identifies the client. The total for the selected period is broken down by client. Each subtotal includes chats outside the top five. Only clients with recorded token usage appear. Bar length compares token totals, including cache reads and writes. Within each bar, segments run from earliest to latest and their widths reflect tokens used. Light green indicates lighter models, teal standard models, blue higher tiers or high effort, and violet max/xhigh effort. Gray means unrecognized metadata. These are qualitative tiers, independent of provider billing.

## Run

Requires macOS 13+ and Apple Command Line Tools. The first build downloads a checksum-verified zstd source archive and statically links the decoder. Later builds reuse the local copy. Any subset of the three clients can be present.

~~~sh
./test.sh
./build.sh
open dist/Dose.app
~~~

Local data refreshes every 15 seconds. Launch at login is optional under the gear button.

Claude Desktop cache responses can be plain JSON, zstd or gzip. Dose accepts changing query flags on the exact account usage endpoint and uses the newest decoded snapshot. Reset timestamps with fractional seconds and explicit timezones retain their reset boundary; an invalid reset timestamp cannot create an indefinitely valid quota. After a reset, the previous snapshot is shown as expired until Claude saves new usage data.

## Connect the quotas

- **Codex** reads limits from local sessions. **Refresh** on the Codex row under **Available limit resets** uses its existing CLI sign-in to fetch account-wide limits and available reset credits. Dose only displays reset credits.
- **Claude Desktop** caches quota snapshots from its plan usage popover and **Settings → Usage**. The panel shows the percentages remaining for the 5-hour, weekly all-model and reported model-specific weekly limits. The Claude ring shows the weekly limit with the least remaining: the all-model window, or a model-specific one when it is closer to running out. The row beside the ring names that model, and the all-model window moves to the list below. Dose checks the desktop cache every 15 seconds, selects only the account usage response, and uses its observation time. **Refresh** on the Claude row under **Available limit resets** rereads the local cache in the background and shows when Claude saved the reset data. The reset count, next expiry and freshness come from the reset offers returned for the same organization. A missing offer report leaves the count unknown. Dose only displays these offers.
- **Claude Code** can also report subscription quota in its [status line input](https://code.claude.com/docs/en/statusline). In Dose settings, copy the Claude status line command and put it in Claude Code’s user settings as shown below. Keep the app at that path. After Claude Code receives a model response with quota data, Dose picks up its snapshot. Dose displays the newer of the Desktop and terminal snapshots.

Example Claude Code user setting in `~/.claude/settings.json`, using your actual app path. Merge the setting into the existing object.

~~~json
{
  "statusLine": {
    "type": "command",
    "command": "'/absolute/path/to/Dose.app/Contents/MacOS/Dose' --claude-statusline"
  }
}
~~~

If you have a custom status line, keep it. Pass a copy of the same stdin to the Dose command from your existing script and discard Dose’s stdout. For example, in Bash or Zsh, pipe the input through `tee >('/absolute/path/to/Dose.app/Contents/MacOS/Dose' --claude-statusline >/dev/null)` before your usual formatter. Remove the Dose invocation to disconnect the quota feed.

## Privacy and coverage

Dose processes titles and token counts locally. Codex and Claude Code session journals are read from their local data directories. OpenCode’s SQLite database is opened read-only and only chat identifiers, titles, timestamps, model/variant and token counters are selected. The Claude status line helper writes only the two numeric quota windows to `~/Library/Caches/local.melkikh.dose/claude.json`.

Dose has no analytics, stores no credentials, and makes no automatic network requests. Only a manual Codex refresh uses the client’s signed-in session. Claude refreshes read local files. It sends no chats or local usage statistics. Local chat totals exclude activity on other devices and cannot be converted to subscription quota percentages.

Dose honors `CODEX_HOME`, `CLAUDE_CONFIG_DIR` and `XDG_DATA_HOME` / `OPENCODE_DB` when set in its process environment.
