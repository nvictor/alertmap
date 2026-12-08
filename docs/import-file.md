# Write a JSON import file

Create a `.json` file to load scopes into Alertmap. Start with the example below, or edit a file from **Settings → Scopes → ⋯ → Export Scopes…**.

Importing replaces all your scopes. Alertmap asks you to confirm and backs up the existing file before replacing it. Export first if you want a backup you can choose yourself.

## Create and import scopes

1. Save the example below as `Alertmap Scopes.json`.
2. Replace the host, port, and matchers with your own.
3. Give each scope a unique UUID. Run `uuidgen` in Terminal to generate one.
4. Choose **Settings → Scopes → ⋯ → Import Scopes…**, select the file, and confirm **Replace**.

```json
{
  "version": 1,
  "scopes": [
    {
      "id": "D74453B8-06B6-4AD8-870F-9A10B8FA9AA1",
      "name": "Payments Production",
      "host": "localhost",
      "port": 9093,
      "matchers": [
        {
          "label": "namespace",
          "operator": "=",
          "value": "payments"
        }
      ]
    },
    {
      "id": "854CE85C-F6CE-4C4A-A293-8201089B79BF",
      "name": "Checkout, all regions",
      "host": "localhost",
      "port": 9093,
      "matchers": [
        {
          "label": "namespace",
          "operator": "=~",
          "value": "checkout|cart"
        },
        {
          "label": "severity",
          "operator": "!=",
          "value": "test"
        }
      ]
    }
  ]
}
```

These matchers depend on labels in your data. A valid import does not guarantee that a scope returns results.

## File fields

All fields are required. Field names are case-sensitive.

| Field | JSON type | Accepted values |
| --- | --- | --- |
| `version` | Integer | Must be `1`. |
| `scopes` | Array of scope objects | An empty array is valid and removes every scope. |

## Scope fields

Every scope field is required except `host`, `port`, and `source`.

| Field | JSON type | Accepted values |
| --- | --- | --- |
| `id` | String | A valid UUID, unique within the file. Keep it when editing a scope, so a selected scope stays selected. |
| `name` | String | Shown in the scope menu. Must not be blank. |
| `host` | String | Optional. A host name or IP address, without `http://`, port, or path. Defaults to `localhost`. |
| `port` | Integer | Optional. 1 to 65535. Defaults to `9093`. |
| `source` | String | Optional. `"alertmanager"` (default) or `"pagerduty"`. PagerDuty ignores `host` and `port`. |
| `matchers` | Array of matcher objects | At least one. All of them are sent with every query. |

## Matcher fields

| Field | JSON type | Accepted values |
| --- | --- | --- |
| `label` | String | A label name: letters, digits, and `_`, not starting with a digit. |
| `operator` | String | `"="`, `"!="`, `"=~"`, or `"!~"`. |
| `value` | String | The value or regular expression. No control characters. |

At least one matcher must narrow the data: an `=` with a value, or an `=~` that does not match everything. `!=` and `!~` alone are refused, and so is `=~ ".*"`.

For `"pagerduty"` scopes, `label` is `service_id`, `team_id`, or `urgency` (`high` or `low`), `operator` is `"="`, and at least one `service_id` or `team_id` is required. Values of the same label add up.

The file contains scope definitions only. It does not contain credentials, query results, or mapping settings. Unknown fields are ignored and are not retained when scopes are saved or exported.

## Fix import problems

- **Not a scopes file:** Include every required field with the type listed above, and no comments or trailing commas.
- **Unsupported version:** Set `version` to `1`.
- **Same id:** Give each scope its own UUID.
- **A scope cannot be imported:** The message names the scope and the rule it breaks. One bad scope refuses the whole file.
- **Import succeeds but loading fails:** Check that the port-forward is running, and the host, port, and labels. Import validates the file without contacting Alertmanager.

A refused file leaves your scopes unchanged. A successful replacement stores a backup named `scopes-backup-<UUID>.json` beside `scopes.json` in `~/Library/Application Support/Alertmap`.
