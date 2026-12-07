# Alertmap

Alertmanager alerts at a glance.

Every alert group is a tile in a treemap. Tile size shows how many alerts are in the group. Color shows severity, state, duration, or volume.

![Alertmap showing alert groups by severity](docs/demo.png)

- Group alerts by label and inspect individual alert instances.
- Read-only. Alertmap connects to Alertmanager at a host and port you choose, normally a port-forward.

Requires macOS 15.5 or later and Apple Silicon.

## Connect

1. Forward the Alertmanager port:

   ```bash
   kubectl port-forward -n monitoring svc/alertmanager 9093:9093
   ```

2. In **Settings → Scopes**, create a scope with that host and port, and at least one matcher.
