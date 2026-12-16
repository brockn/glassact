# This fork

`brockn/glassact` is Glass Act with a Viewer that opens several sessions at
once, one window per host (branch `feat/multi-session-viewer`). Upstream is
`brianmario/glassact`.

## What the fork changes

Mostly new files, so merges stay small:

- `Sources/GlassActSession/MultiSession.swift` and
  `Tests/SessionTests/MultiSessionTests.swift`: the rules (duplicates, focus,
  agents, titles, session switching), the session-log filter and the
  clipboard gate.
- `Apps/Viewer/SessionWindowController.swift`: one per session. This is most
  of what was `ViewerAppDelegate`'s session code, so upstream changes to the
  session code in `Apps/Viewer/ViewerApp.swift` need carrying over by hand.

It also edits a few upstream files: `ViewerApp.swift`, `ConnectModel.swift`,
`SettingsView.swift`, `ViewerController.swift`, `ViewerSession.swift`,
`SystemAudioPlayer.swift`, `GlassActCanvasView+Mac.swift`,
`AgentLauncher.swift`, `AgentSocket.swift`, `MCPServer.swift`,
`Sources/glassact/main.swift` and `docs/DESIGN.md`. There are no wire
changes, so a Viewer built from the fork works with upstream Hosts.

## Taking an upstream release

```sh
git fetch upstream
git switch feat/multi-session-viewer
git merge upstream/main          # or the release tag, e.g. upstream/v1.2.3
```

Conflicts are most likely in `ViewerApp.swift`. Upstream's single-session
code there now lives in `SessionWindowController.swift`. Port a change to the
session it belongs to: use `target.…` instead of `model.…` for the dial's
settings, and `app.…` for the app's shared state. Then run `just test` and
build the Viewer before pushing.
