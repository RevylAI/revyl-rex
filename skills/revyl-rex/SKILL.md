---
name: revyl-rex
description: Use in a Rex terminal when you build, run, show or check a mobile or Mac app. Opens a Revyl cloud iPhone, Android device or cloud Mac in a pane beside you, runs the app on it with the revyl dev loop, and verifies changes on the device.
---

# Revyl in Rex

You are in a Rex terminal when `REX_BLOCK` is set. `revyl-rex` puts a Revyl cloud
device in a pane beside your own, live, and the person can click, swipe and type on it
there. Use it whenever you run, show or check an iOS, Android or Mac app, so the person
watches what you do. "Run it", "show me" or "try it on a phone" is enough.

## Before you start

- `revyl-rex doctor` checks the revyl CLI, credentials, Rex and the live pane.
- Sign-in: `revyl auth status`. If it fails, ask the person to run `revyl auth login`, or
  to set `REVYL_API_KEY`. Never print a key.
- Pass `--intent "<what you are doing>"` on `revyl` commands. It is recorded in usage
  analytics only; keep secrets and app data out of it.

## Open a device beside you

```sh
revyl-rex open ios          # a cloud iPhone, in a new pane to your right; focus stays with you
revyl-rex open android      # a cloud Android device
revyl-rex open mac          # a cloud Mac; add --name NAME to reuse a persistent one
revyl-rex list              # what revyl-rex started, with session IDs and state
```

The pane starts the device from your current folder, so its `.revyl/config.yaml` picks
the app. Starting takes up to a minute; the pane shows progress. Run `revyl-rex list` for
the session ID, and pass it as `-s <session-id>` to every `revyl device` command.

## Run the app and iterate (revyl dev)

From the app's folder (the one with `.revyl/config.yaml`; run `revyl init --detect` if
there is none):

```sh
revyl-rex dev               # in Rex: attaches this folder's revyl dev loop to the revyl-rex device
```

Run it in its own pane so it keeps running: `rex split --split=below --focus=false -- revyl-rex dev`,
or ask the person to press Shift-Cmd-R then D. It builds, installs and launches the app,
and opens a device pane if there is none. Then for each change:

1. Edit the code.
2. Expo and React Native hot-reload on save. For native iOS, Android, Flutter and Mac
   builds, run `revyl dev rebuild --wait` and wait for "Rebuilt".
3. Verify on the device, as below, before you say the change works.

`revyl dev status --json` reports the loop. `revyl dev stop` ends it.

## Verify on the device

```sh
revyl device screenshot -s <session-id> --out /tmp/revyl.png      # then read the PNG
revyl device validation "The title reads Welcome to Revyl" -s <session-id>
revyl device tap -s <session-id> --target "the Continue button"
revyl device type -s <session-id> --target "the email field" --text "user@example.com"
revyl device swipe -s <session-id> --direction up
```

Look at the screenshot yourself and compare it with what you changed. The person sees
your taps in the pane as they happen. For a cloud Mac use `revyl computer screenshot`,
`revyl computer click`, `revyl computer type` and `revyl computer exec <id> -- <program>`.

## Show what Revyl recorded

Once a change is verified, show the person the evidence without leaving Rex:

```sh
revyl device validation "The Get started button is fully visible" -s <session-id>
revyl-rex replay <session-id>   # a new Rex window: the session's recording and step list
revyl-rex atlas <session-id>    # a new Rex window: the app's Atlas, filtered to this session's screens
```

Both open revyl.com pages in a Rex window. The first time, the person signs in to Revyl in
that window once; never type their password yourself. `revyl-rex replay --public` makes a
24-hour public link instead, which needs no sign-in; only use it when the person asks.
To keep the verified flow as a test: `revyl test create --from-session <session-id> <name>`.

## Revyl's hosted MCP server (optional)

Revyl also serves its tools over MCP at `https://backend.revyl.ai/api/v1/mcp`, with OAuth
or `Authorization: Bearer <REVYL_API_KEY>`. `revyl-rex mcp claude` or
`revyl-rex mcp codex` adds it (the key form when `REVYL_API_KEY` is set, else OAuth).
Its `start_device_session`, `screenshot`, `device_instruction` and `device_validation`
tools act on the same sessions; pass the session ID from `revyl-rex list`. Prefer the CLI
for the dev loop: the hosted server has no local build.

## Finish

- Leave the device running while the person is still looking at it.
- `revyl-rex stop <session-id>` stops one; `revyl-rex stop` stops everything revyl-rex
  started (a persistent Mac keeps its disk). It never stops other people's sessions.
- Report what you changed and what you saw on the device, with the screenshot.
