# noctalia-plugin-timed

[Timed](https://github.com/adfinis/timed) activity tracking for the
[Noctalia](https://noctalia.dev) shell (v5), ported from
the Timed GNOME Shell extension.

## Features

- Start and stop activities, with a comment
- Detect activities started elsewhere
- Today's activities, with resume
- Today's worked time against your daily target, and your worktime balance
- Your most frequently reported tasks, ready to start
- Stop or resume with a right click on the bar widget, or from a control-center tile
- Reminders for missing and long-running activities, with snooze
- Saved tasks for quick selection
- Activities running past midnight are split into one per day

## Requirements

- Noctalia with plugin API 56 or newer
- A Timed server whose SSO offers the OAuth 2.0 device authorization grant (used with PKCE)
- `secret-tool` (libsecret) and a running Secret Service keyring
- `xdg-open`
- `openssl` (PKCE challenge for the login)

## Installation

```sh
noctalia msg plugins source add jon4hz git https://github.com/jon4hz/noctalia-plugin-timed
noctalia msg plugins enable jon4hz/timed
```

For development, add the checkout as a path source instead:

```sh
noctalia msg plugins source add timed-dev path ~/path/to/noctalia-plugin-timed
```

Then add the **Timed** widget to a bar. The **Timed** tile can be added under
Settings → Control Center shortcuts.

## Setup

1. Open **Settings → Plugins → Timed** and set the backend URL, the SSO URL and the client ID.
2. Click the bar widget, open **Manage** (the gear) and click **Login**. Your
   browser opens with a code to confirm.
3. Add tasks for quick selection in the same view.
4. Start tracking.

The login is stored in the keyring under the same attributes the GNOME
extension uses, so the two share a login on the same machine.

## Commands

```sh
noctalia msg panel-toggle jon4hz/timed:panel
noctalia msg plugin jon4hz/timed:service all check   # check for a running activity now
noctalia msg plugin jon4hz/timed:service all stop    # stop the running activity
noctalia msg plugin jon4hz/timed:service all toggle  # stop it, or resume the latest one
noctalia msg plugin jon4hz/timed:service all login
```

## Development

The tests run the service against a stubbed host with a plain
[Luau](https://luau.org) interpreter:

```sh
tests/run.sh
```

## License

GPL-3.0-or-later, see [LICENSE](LICENSE).
