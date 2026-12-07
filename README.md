# Alertmap

Alertmanager alerts at a glance.

Every alert group is a tile in a treemap. Size is how many alert instances it has, color is how bad they are. Pick a scope, and Alertmap shows where the alerts in that scope concentrate.

- Answers one question: Which alerts within my operational scope require attention?
- Read-only. Alertmap never changes anything in Grafana, Alertmanager, or gcx.
- Uses the [gcx](https://github.com/grafana/gcx) CLI you already have. No separate login.

Requires macOS 15.5 or later, Apple Silicon, and gcx 1.7.x.

## Philosophy

- One screen, one question. Not a dashboard builder, not a query editor.
- Scope first. Nothing is queried until you pick a named scope, and every query carries it.
- Honest colors. Missing data is shown as unknown, never as healthy.
- The map shows where to look. Grafana is where you investigate.

## Reading the map

- **Tile**: one alert group (alerts sharing `alertname` plus the grouping labels you choose).
- **Size**: number of alert instances in the group.
- **Color**: depends on the mode.
  - **Severity**: highest severity among unsuppressed alerts (info, warning, critical).
  - **State**: Alertmanager state: active, unprocessed, suppressed.
  - **Duration**: how long the oldest unsuppressed alert has been firing.
  - **Volume**: number of alert instances.
- **Gray**: unknown. See below.
- Group tiles by any label found in the data. Click a group to zoom in.
- Click a tile to inspect its instances with state, severity, start time, summary, and the labels that differ between instances.
- The toolbar shows the scope, how fresh the data is, and whether it is stale, partial, or failed.

## What unknown means

- An alert with no severity label, or an unmapped value, is `unknown`, not `info`.
- Suppressed (silenced or inhibited) is not resolved. It is shown as suppressed.
- A group with only suppressed alerts has no severity color.

## Prerequisites

- Install [gcx](https://github.com/grafana/gcx), then log in:

```bash
gcx login
```

- Alertmap finds gcx on your `PATH`, in Homebrew, and in `~/.local/bin`. Set another path in Settings, General.
- Alertmap reuses your gcx contexts. It never reads or stores gcx credentials and never switches the current context.
- When a session expires, the app says so. Run `gcx login --context <name>` and refresh.

## Scopes

- A scope is a name, a gcx context, a Alertmanager datasource, and at least one matcher, for example `namespace = "payments"`.
- Create scopes in Settings, Scopes. They are saved in `~/Library/Application Support/Alertmap/scopes.json`.
- Import or export them as JSON from the ⋯ button. [Write a JSON import file](docs/import-file.md) to create or edit scopes outside the app.
- Rules the app enforces below the UI:
  - No scope, no query.
  - Every call passes `--context` and the datasource explicitly.
  - Every query includes all scope matchers. They cannot be removed or overridden by settings.
  - Empty scopes and match-everything matchers (such as `=~ ".*"`) are rejected.
  - Matcher values are escaped.
  - Changing scope cancels running queries and discards late results. Cached data is kept per scope.

## How it queries

- `gcx api /api/alertmanager/<datasource>/api/v2/alerts?active=true&silenced=true&inhibited=true&unprocessed=true&filter=<matcher>...` with one `filter` per scope matcher.
- Only a fixed list of read-only gcx commands can run. The UI cannot run arbitrary gcx commands.
- Configurable in Settings, Mapping: severity label name and which values mean info, warning, critical; grouping labels.
- Settings, General has a diagnostics list of recent gcx calls with secrets redacted.

## Limitations

- The Grafana Alertmanager proxy route and its handling of `filter` have not been checked against a live Grafana. No authenticated gcx context was available during development.
- If gcx cannot reach scoped Alertmanager alerts, the app reports the error. It never falls back to organization-wide alert rules.
- Read-only: no silencing, acknowledgment, deletion, or rule editing.
- Matchers are applied by Alertmanager. The app also drops any returned alert that does not satisfy the scope.
- The app is not sandboxed, because it has to run gcx.

## Try it without Grafana

```bash
open -a Alertmap --args --demo
```

Demo mode shows synthetic data and does not run gcx.

## Development

```bash
cd AlertmapCore && swift test
```

```bash
xcodebuild -project Alertmap/Alertmap.xcodeproj -scheme Alertmap -configuration Debug build
```

- Tests use a mocked gcx runner and synthetic fixtures. They need no Grafana access.
- Scope enforcement is tested on the exact gcx arguments and query expressions.

## Layout

- `AlertmapCore/Sources/AlertmapCore/GCX`: locating and running gcx, error classification, redaction.
- `AlertmapCore/Sources/AlertmapCore/Scope`: scopes, validation, escaping, storage.
- `AlertmapCore/Sources/AlertmapCore/Tree`: treemap layout and tree model.
- `AlertmapCore/Sources/AlertmapCore/Alerts`: Alertmanager queries, decoding, aggregation, color scores.
- `Alertmap/Alertmap`: SwiftUI app, state, treemap canvas, inspector, settings, Sparkle updater.

## Shared between Alertmap, Logmap, and Tracemap

The three apps copy these parts instead of sharing a framework. They are the candidates for a later extraction:

- `GCX` (runner, locator, errors, redaction, contexts and datasources).
- `Scope` (model, validation, store).
- `Tree` (treemap layout, tree node, formatting).
- App shell: `AppModel`, `MainView`, `TreemapCanvas`, `Palette`, `InspectorView`, `SettingsView`, `AppUpdater`.

## Releases

- `git tag v0.1.0 && git push origin v0.1.0` runs `.github/workflows/release.yml`.
- It signs, notarizes, and publishes a DMG and Sparkle appcast to `nvictor/macos-releases`.
