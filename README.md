# revyl-rex

A Revyl cloud iPhone, Android device or cloud Mac, live and touchable in a [Rex](https://www.superlogical.com/rex) pane beside your agent.

- **Live pane.** The session opens in Revyl's own workspace view over a Rex pane, the same view the Revyl app shows in ChatGPT and Claude: the live device and its controls, then the recording once the session ends. Sign in to Revyl in the pane once. `s` switches to the bare stream, which needs no sign-in (click to tap, drag to swipe, `i` to type, `h` home); `REVYL_REX_VIEW=stream` starts there. If a cloud Mac's screen stalls on "Connecting to screen" or fails to connect, the pane reconnects on a new connection up to 5 times (1, 2, 4, 8 and 16 s apart), then shows the error with a Retry button; `r` reconnects at any time. Each reconnect is logged to `~/.local/state/revyl-rex/pane.log`. Quitting the pane leaves the device running.
- **Actions and keys.** Shift-Cmd-R, then `r` picker, `i` cloud iPhone, `a` Android, `m` cloud Mac, `v` view a running session, `d` `revyl dev` for this folder, `p` the session replay, `t` Atlas, `s` stop everything revyl-rex started. Every action is also in the Rex command palette.
- **Dev loop.** `revyl-rex dev` attaches the focused folder's `revyl dev` loop to the device in the pane, so a saved edit hot-reloads (Expo, React Native) or rebuilds (`revyl dev rebuild`) where you can see it.
- **Replay and Atlas.** `revyl-rex replay [ID] [--public]` opens the session's recording, and `revyl-rex atlas [ID]` opens the app's Atlas filtered to that session, each in a new Rex tab and in the same workspace view (`revyl-rex web URL` opens any page). The tab opens in the background, so the one you're looking at stays put. The web pane keeps its own sign-in; `r` reload, `b` back, `o` open in browser, `q` quit.
- **Agent skill.** `skills/revyl-rex/SKILL.md` teaches Claude Code, Codex and other agents to open a device beside them, run the dev loop and verify changes on the device. `revyl-rex mcp claude|codex` adds Revyl's hosted MCP server.

## Install

Needs macOS, [Rex](https://www.superlogical.com/rex), the [Revyl CLI](https://docs.revyl.ai) signed in, and Xcode command-line tools for the live pane.

```sh
curl -fsSL https://revyl.com/install.sh | sh && revyl auth login          # the Revyl CLI, if you don't have it
curl -fsSL https://raw.githubusercontent.com/RevylAI/revyl-rex/main/install.sh | sh
revyl-rex doctor
```

Or with [rexd](https://github.com/tornikegomareli/rexd): `rexd install RevylAI/revyl-rex`. From a checkout: `sh install.sh`.

`install.sh` copies the plugin to `~/.local/share/revyl-rex`, builds the pane into `~/.local/bin/revyl-rex-pane`, installs `~/.local/bin/revyl-rex`, adds one `setup{}` line to `~/.config/rex/init.lua` (reverted if `rex config check` fails) and copies the skill to `~/.claude/skills` and `~/.agents/skills` when those exist. `revyl-rex update` reinstalls. With rexd, `rex-plugin.toml` is the manifest instead.

## Use

- In Rex, press Shift-Cmd-R, then `i`. A cloud iPhone opens in a pane beside the focused one.
- In a project folder with `.revyl/config.yaml`, Shift-Cmd-R then `d` runs `revyl dev` on that device, so saved edits hot-reload in the pane.
- Ask your agent: "Fix it and verify on the cloud iPhone in the Revyl pane." The skill tells it to screenshot, run `revyl device validation`, then open the replay (`revyl-rex replay`) and Atlas (`revyl-rex atlas`).
- Shift-Cmd-R then `s` stops everything revyl-rex started.

From a shell: `revyl-rex ios`, `revyl-rex android`, `revyl-rex mac`, `revyl-rex list`, `revyl-rex stop [ID|--all]`, `revyl-rex help`.

Options:

```lua
require("revyl-rex").setup{
  width = 0.42,                         -- the device pane's share of the row
  keys = { ios = "ctrl+alt+i" },        -- override single keys, or keys = false for none
  models = { ios = "iPhone 16" },       -- device model per platform
  dev_flags = { "--no-build" },         -- extra revyl dev flags
}
```

## How it works

`bin/revyl-rex` wraps the Revyl CLI (`revyl device start`, `revyl computer`, `revyl dev attach`) and records what it started in `~/.local/state/revyl-rex/sessions`, so `revyl-rex stop` never touches other people's sessions. `pane/` is a small Swift program that runs in the pane's terminal: it opens a borderless window over the pane and loads the session's workspace page (`app.revyl.ai/workspace/sessions/ID`) in a WebView with its own sign-in. The bare stream view plays the session's WebRTC stream instead and sends clicks and keys to Revyl's device API. It tracks the pane through Rex's `session.view` layout. Without Swift the pane falls back to `revyl device view --terminal`.

The overlay-window approach follows [rexweb](https://github.com/acoyfellow/rexweb) (MIT) and [duorex](https://github.com/tornikegomareli/duorex) (MIT).

## Limits

- Portrait devices only; landscape input mapping is not handled yet.
- Atlas filters to a session only when the session belongs to an app; otherwise it shows the whole app map.
- The pane is macOS-only (Rex is too).
