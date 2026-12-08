# Alertmap plan

## Goal

- Which alerts within my operational scope require attention?
- Native macOS app, based on Clustermap's treemap, reading a port-forwarded Alertmanager or PagerDuty.

## Decisions

- The app talks to the Alertmanager v2 API over HTTP, at the host and port of the scope. It only sends GET.
- PagerDuty is a second source, chosen per scope. Open incidents map onto the alert model. Filtering stays on the backend, so scopes only match `service_id`, `team_id`, and `urgency`.
- The PagerDuty API key lives in the keychain, never in the scopes file.
- No gcx or Grafana. A port-forward is the primary connection, and the app does not manage it.
- Scope is enforced in `AlertmapCore`: queries only accept a `ValidatedScope`, which cannot be created empty or unrestricted.
- Copy shared code between the three apps for now. Extract a framework only after the apps have settled.

## Steps

- [x] Scopes: model, validation, escaping, store, import and export.
- [x] Alertmanager query, decoding, aggregation, color scores.
- [x] Treemap, inspector, settings, and loading, empty, stale, and error states.
- [x] Unit tests, including scope enforcement. Demo mode (`--demo`).
- [x] Sparkle and release workflow, CI workflow, README, app icon.
- [x] First release (v0.1.0).
- [x] Replace gcx with a direct host and port connection.
- [ ] Validate against a live port-forwarded Alertmanager.
- [x] PagerDuty source, built against a mock (`--mock-pagerduty`).
- [ ] Validate against a real PagerDuty account.

## Open questions

- Alertmanager behind a path prefix (`--web.route-prefix`), HTTPS, or authentication is not supported.
- PagerDuty EU accounts (`api.eu.pagerduty.com`) are not supported.
