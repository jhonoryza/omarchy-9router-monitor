# 9Router Monitor for Omarchy

A compact icon-only bar widget for the [9Router](https://github.com/decolua/9router) dashboard (Omarchy / Quickshell bar widget).

![preview](preview.png)

One 27px slot, the same width as the shell's other bar icons: a custom
four-point spark mark that stays calm while idle, lights up in the theme
accent with a pulsing glow and a thin orbiting arc while a request is in
flight, turns urgent when the session expires, and dims while
connecting/offline. Click for a panel with live requests, total token usage
over the last 30 days (with a per-model breakdown), and dashboard login when
the session expires.

## What it does

- **Icon-only bar widget** — a custom `RouterIcon.qml` spark in a compact
  27px slot (no model label, no fixed-width pill), leaving the bar room for
  other widgets. Hover tooltip still names the last model and state.
- **In-flight animation** — when a request arrives the spark turns the theme
  accent with a breathing glow behind it and a thin orbiting arc (respects
  reduced-motion); idle is a calm static icon, an expired session shows the
  urgent colour, and connecting/offline dims the mark.
- **Live updates** — follows the dashboard SSE stream
  (`/api/usage/stream`), so the widget flips instantly on request
  start/finish instead of waiting for a poll boundary. A slow heartbeat
  poll stays as a safety net and revives a dead stream.
- **Busy detection that actually works** — 9Router only records requests on
  completion, so its `activeRequests` field is effectively always empty.
  The widget treats each newly arrived request as activity and holds the
  busy look for 12s, refreshed by further arrivals.
- **30-day token usage popup** — the panel shows the dashboard's last-30-days
  total tokens (input + output, with cached input, requests, success rate and
  estimated cost) and a per-model breakdown sorted by total tokens (top 6
  rows plus a "+N more models" summary). Totals come from
  `/api/usage/stats?period=30d` on a slower 60s cadence, refreshed when the
  popup opens and on Refresh; cached tokens are a subset of input, matching
  the dashboard's own totals.
- **Login UI with persistent session** — password prompt panel when the
  session expires (restarts log the dashboard out). Optional remember via
  the login keyring (`secret-tool`) for silent auto re-login. The password
  travels over process stdin, never argv; cookies live `0600` under
  `~/.local/state/omarchy/9router/`.
- **Click actions** — left: panel · right: open dashboard · middle: refresh.

## Requirements

- Omarchy with the Quickshell shell (`omarchy-shell`)
- Python 3 (stdlib only — no pip packages)
- `secret-tool` (libsecret) — optional, only for remembered passwords
- A reachable 9Router dashboard (default `http://localhost:20128`)

## Install

```bash
omarchy plugin add https://github.com/jhonoryza/omarchy-9router-monitor --enable --section right
```

Or clone manually and validate:

```bash
git clone https://github.com/jhonoryza/omarchy-9router-monitor ~/.config/omarchy/plugins/jhonoryza.9router
omarchy plugin validate ~/.config/omarchy/plugins/jhonoryza.9router
omarchy plugin enable jhonoryza.9router --section right
```

Point it at your dashboard in the widget settings (`baseUrl`) if it is not
on `http://localhost:20128`.

## Remove

```bash
omarchy plugin remove jhonoryza.9router
rm -rf ~/.local/state/omarchy/9router   # session cookies + last-model cache
secret-tool clear service omarchy-9router account dashboard-password  # remembered password
```

## Files

| File           | Role                                                      |
|----------------|-----------------------------------------------------------|
| `manifest.json`| Plugin metadata + settings schema                         |
| `Service.qml`  | Singleton: polling, SSE tail, login/keyring, shared state |
| `BarWidget.qml`| Compact 27px icon widget: idle/in-flight states, glow + orbit animation |
| `RouterIcon.qml`| Custom four-point spark mark drawn as an SVG path        |
| `Panel.qml`    | Popup: live requests, 30-day token usage + per-model breakdown, login form |
| `monitor.py`   | Stdlib fetcher: cookie login, one-shot, `--stream` and `--usage` modes |

## Settings

| Key                | Default                 | Meaning                                              |
|--------------------|-------------------------|------------------------------------------------------|
| `dashboardHost`    | `localhost`             | Dashboard host — editable from the panel (CONNECTION section) |
| `dashboardPort`    | `20128`                 | Dashboard listening port — editable from the panel   |
| `baseUrl`          | `http://localhost:20128`| Full URL, legacy fallback when host/port are empty   |
| `refreshSeconds`   | `5`                     | Heartbeat poll interval (stream carries live updates)|
| `rememberPassword` | `true`                  | Store password in keyring for auto re-login          |

## License

MIT — see [LICENSE](LICENSE).

## Security notes

- All dashboard responses are hard-capped (512 KiB, streamed with an
  overflow check) so a faulty or compromised server cannot exhaust the
  shell's memory. Collection sizes and string lengths are capped before
  anything reaches QML state.
- Redirects are restricted to the configured dashboard origin; the cookie
  jar never follows a redirect off-origin.
- The dashboard password is sent over process stdin (never argv) and only
  stored in the login keyring when remember-password is on.
