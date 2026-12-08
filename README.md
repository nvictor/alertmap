# Alertmap

Alertmanager alerts and PagerDuty incidents at a glance.

Every alert group is a tile in a treemap. Tile size shows how many alerts are in the group. Color shows severity, state, duration, or volume.

![Alertmap showing alert groups by severity](docs/demo.png)

- Group alerts by label and inspect individual alert instances.
- Read-only. Alertmap connects to Alertmanager at a host and port you choose (normally a port-forward), or to the PagerDuty REST API.

Requires macOS 15.5 or later and Apple Silicon.

## Connect

1. Forward the Alertmanager port:

   ```bash
   kubectl port-forward -n monitoring svc/alertmanager 9093:9093
   ```

2. In **Settings → Scopes**, create a scope with that host and port, and at least one matcher.

## PagerDuty

1. In **Settings → Scopes**, create a scope and set **Source** to PagerDuty.
2. Save a read-only REST API key.
3. Add at least one `service_id` or `team_id` matcher.

Only open incidents are shown. To add those resolved in a recent window, from 15 minutes to 7 days, use **Include Resolved** in the toolbar. An incident opened more than 30 days before the window is not found. Resolved incidents count toward tile size but do not raise severity or duration.

To try it without an account, run with a built-in mock. Your saved scopes are not touched.

```bash
open -n Alertmap.app --args --mock-pagerduty
```

The PagerDuty client has only been tested against the mock, not a real account.
