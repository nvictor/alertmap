# Alertmap

Alertmanager alerts at a glance.

Every alert group is a tile in a treemap. Tile size shows how many alerts are in the group. Color shows severity, state, duration, or volume.

![Alertmap showing alert groups by severity](docs/demo.png)

- Group alerts by label and inspect individual alert instances.
- Read-only. Alertmap uses your existing [gcx](https://github.com/grafana/gcx) context.

Requires macOS 15.5 or later, Apple Silicon, and gcx 1.7.x.
