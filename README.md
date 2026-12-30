# ItsMyCPU

ItsMyCPU is a local macOS menu bar utility for observing processes and applying background scheduling requests to eligible processes owned by the current user.

## Requirements and release

- Native Swift app for macOS 14 or later.
- GitHub Release `v0.2.0` provides an Apple Silicon ZIP signed with a Developer ID. This release is not notarized.
- Install by unpacking the ZIP and moving `ItsMyCPU.app` to `/Applications`. If Gatekeeper prompts, open System Settings → Privacy & Security and choose **Open Anyway** for ItsMyCPU.

## What it shows

Click the icon-only menu bar item to open the app. The window has Processes, Rules, and Settings tabs. **System** and **Important** are separate process flags. Typical and current CPU values use one core as 100%. Host CPU is shown on a 0–100% scale and includes kernel time. The process Average column keeps about one minute of samples, and Freeze List holds the visible table while sampling continues.

Process identity follows the same user, executable path, and running-instance start identity. Each instance is handled independently, including respawns. Observation defaults to **Off** with an empty selection.

## Scheduling

**Always** applies requests continuously. **Auto** uses a 30-second rolling average by default, enters at 95, exits at 30, and observes a configurable cooldown. `taskpolicy -b` and `taskpolicy -B` are used. ItsMyCPU does not renice processes, promise guaranteed priority, or require root.

Turning scheduling **Off** or quitting clears requests made by the app. It cannot guarantee undoing unrelated system state.

## Custom automation rules

Rules are empty by default and are created in the Rules tab. A rule matches an exact executable path, optionally a process name, and can watch CPU percentage or resident memory. Conditions support a sustained duration and cooldown. Actions are deprioritize, terminate, or restart a validated same-user launchd target. Process identity is rechecked immediately before an action, and ItsMyCPU never silently escalates privileges. Rules can be exported and imported as JSON from Settings.

## Launch agents

Selected mapped, nonessential user or GUI launch agents can be disabled for future loads after confirmation. This persists until re-enabled. Disabling does not promise an immediate stop, and macOS may deny the request.

Startup registration uses `SMAppService` and asks for consent from the first window. No argv collection is performed. Data stays local.

## Build, test, and package

```sh
swift build
swift test
VERSION=0.2.0 CODE_SIGN_IDENTITY="Developer ID Application: ..." ./Scripts/package-app.sh
```

The package script writes `dist/ItsMyCPU.app` and `dist/ItsMyCPU-0.2.0.zip`, then verifies the app signature before creating the ZIP.
