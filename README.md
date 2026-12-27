<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="resources/logo/maglane-logo-on-dark.svg">
    <img src="resources/logo/maglane-logo-on-light.svg" alt="Maglane logo" width="120">
  </picture>
  <h3>Self-hosted proxy scraper, checker and rotator for you and your team</h3>
</div>

<p align="center">
  <a href="https://maglane.io"><img src="https://img.shields.io/badge/Website-maglane.io-348566?style=flat-square" alt="Website"></a>
  <a href="https://maglane.io/docs/"><img src="https://img.shields.io/badge/Docs-maglane.io%2Fdocs-1f2937?style=flat-square&logo=gitbook&logoColor=white" alt="Docs"></a>
  <a href="https://discord.gg/7FWAGXzhkC"><img src="https://img.shields.io/badge/Discord-Join-5865F2?style=flat-square&logo=discord&logoColor=white" alt="Discord"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/maglane-io/maglane.svg?style=flat-square" alt="License"></a>
  <a href="https://hub.docker.com/r/maglane/backend"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fmaglane-io%2Fmaglane%2Fbadges%2Fdocker-pulls.json&style=flat-square&logo=docker" alt="Docker pulls"></a>
</p>

<p align="center">
  <img src="resources/screenshots/dashboard.png" alt="Maglane dashboard">
</p>

## Overview

Maglane scrapes public proxy lists on a schedule, imports your own proxies, keeps
checking which ones work, and serves them through stable rotating endpoints. You
get a usable proxy pool without running a separate proxy scraper and proxy
checker, sorting through stale lists, or replacing dead proxies by hand.

Run it on your own infrastructure with Docker Compose, manage it in the web
dashboard, and connect your applications through the API or a rotating proxy.

## What it does

<table>
<tr>
<td width="50%" valign="top">

**Collection and import**

- Scrapes public proxy lists on a schedule over HTTP, or with Chromium for JavaScript pages
- Imports proxy lists and provider endpoints for IPv4, IPv6, and hostnames with credentials
- Optional bundled SearXNG integration discovers new scrape sources and prunes dead ones
- Automatic per-source tagging, `robots.txt` checks, and website or IP blacklists

</td>
<td width="50%" valign="top">

**Checking and reputation**

- Continuously checks HTTP, HTTPS, SOCKS4, and SOCKS5 proxies against custom judges
- Default and priority-ordered tag rules for protocols, transport, timeouts, and retries
- Tracks health, latency, uptime, check history, and reputation (`good`, `neutral`, `poor`)
- Automatically pauses or deletes routes after consecutive failed checks
- Optional IP enrichment through GeoLite, AbuseIPDB, and IPGeolocation.io

</td>
</tr>
<tr>
<td width="50%" valign="top">

**Rotating proxies**

- Stable rotating endpoints with upstream filters for location, ISP, tags, proxy type, anonymity, credentials, ports, latency, check age, uptime, and reputation
- HTTP, HTTPS, SOCKS4, and SOCKS5 listeners over TCP, plus QUIC and HTTP/3 for HTTP/HTTPS
- Filters eligible upstreams by protocol, reputation labels, and minimum or maximum uptime
- Optional per-listener credentials and port allocation across multiple backend instances

</td>
<td width="50%" valign="top">

**Workspaces and teams**

- Multi-user workspaces with `owner`, `admin`, `operator`, and `viewer` roles
- Account-bound invitations via the in-app inbox, with optional SMTP notifications
- Isolated proxies, tags, checker settings, scrape sources, rotators, and alert rules per workspace
- Active, paused, and archived route lifecycle states with workspace check and scrape allowances

</td>
</tr>
<tr>
<td width="50%" valign="top">

**Alerts, API and dashboard**

- Pool-health and workspace alerts on usable routes, checker success rate, or latency
- Delivers opening and recovery alerts by email, Slack, Discord, or signed webhooks
- REST (`/api`) and GraphQL (`/api/graphql`) APIs with workspace-scoped access
- Search, filters, inline tagging, check history, and templated text exports in the web dashboard

</td>
<td width="50%" valign="top">

**Self-hosting and operations**

- Runs with Docker Compose on PostgreSQL and Redis, with optional Redis Sentinel support
- Encrypts proxy credentials and alert destination secrets at rest in PostgreSQL
- Explicit schema migrations (`--migrate-only`), production Compose overlay, and update helpers
- Built-in `/healthz`, `/readyz`, and Prometheus `/metrics` endpoints

</td>
</tr>
</table>

## Quick start

Maglane requires [Docker Desktop](https://www.docker.com/) or Docker Engine with Docker Compose.

macOS/Linux:

```bash
curl -fsSL https://maglane.io/install.sh | bash
```

Windows PowerShell:

```powershell
irm https://maglane.io/install.ps1 | iex
```

The installer asks for a proxy encryption key, creates a `maglane/` deployment
directory, generates the remaining credentials, runs database migrations, and
starts the stack.

Open [http://localhost:5050](http://localhost:5050) and register your first
account. The first registered account becomes the administrator in the default
local configuration. Keep `PROXY_ENCRYPTION_KEY` unchanged across restarts and
upgrades.

For manual Compose setup, production hardening, or upgrades, see the
[installation guide](https://maglane.io/docs/getting-started/installation/),
[deployment guide](https://maglane.io/docs/operations/deployment/), and
[upgrade guide](https://maglane.io/docs/getting-started/updating/).

### Local demo

Run an isolated `maglane-demo` Compose project bound to `127.0.0.1` alongside a
normal install (requires Docker Compose 2.24.4+). It starts the dashboard at
`http://127.0.0.1:5150`, one authenticated rotating HTTP listener on
`127.0.0.1:21000`, two local upstream proxies, and an internal echo target.

macOS/Linux:

```bash
curl -fsSL https://maglane.io/install.sh | bash -s -- --demo
```

Windows PowerShell:

```powershell
& ([scriptblock]::Create((irm https://maglane.io/install.ps1))) -Demo
```

See the [local demo guide](https://maglane.io/docs/getting-started/demo/) for
walkthrough and cleanup commands.

## Configuration

The installer writes `.env` inside `maglane/`; for a cloned repository, copy
`.env.example` to `.env`. Common settings:

| Variable | Default | Description |
| --- | --- | --- |
| `PROXY_ENCRYPTION_KEY` | *(asked by the installer)* | Encrypts stored proxy credentials and alert secrets. Keep it unchanged and backed up: without it, stored credentials cannot be decrypted. |
| `JWT_SECRET` | *(generated)* | Signs dashboard and API sessions. Multiple backend instances must share one key. |
| `DB_USERNAME`, `DB_PASSWORD` | *(generated)* | Credentials for the bundled PostgreSQL. Replace the `.env.example` placeholder when setting up by hand. |
| `MAGLANE_ENV` | `development` | `production` turns on strict secret checks. `docker-compose.production.yml` sets it together with other production defaults, such as closed registration. |
| `CORS_ALLOWED_ORIGINS` | localhost on `:5050` and `:4200` | Browser origins allowed to call the API. Add your dashboard URL for LAN or domain access. |
| `MAGLANE_INSTANCE_ID` | *(generated once)* | Identifies this backend as the owner of its rotating proxies. Changing it closes their listeners. Give each backend instance its own ID. |
| `BACKEND_BIND_ADDRESS` | `127.0.0.1` | Host interface for the backend API on port `5656`. |
| `TRUSTED_PROXY_CIDRS` | *(empty)* | Reverse proxies trusted for `X-Forwarded-For` and `X-Real-IP`. |
| `REDIS_PASSWORD` | *(empty)* | Password for the bundled Redis. |
| `PROXY_QUEUE_ENCRYPT_CREDENTIALS` | `false` | Also encrypts credentials in Redis queue payloads. Off by default: Redis is treated as trusted runtime infrastructure, and encryption adds work to every check. |
| `SMTP_HOST`, `MAIL_FROM_ADDRESS`, `PUBLIC_APP_URL` | *(empty)* | Turn on email for password resets, invitations, and email alerts (`SMTP_PORT` defaults to `587`). |
| `COMPOSE_PROFILES` | *(empty)* | `searxng` starts the optional SearXNG service for source discovery. |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, `error`, or `fatal`. |

See the [environment variable reference](https://maglane.io/docs/reference/environment-variables/)
for the full list, including database pooling, retention, timeouts, and worker limits.

## Architecture

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="resources/architecture/architecture-dark.svg">
  <img src="resources/architecture/architecture-light.svg" alt="Maglane architecture: your browser connects over HTTP to the Angular dashboard on port 5050, which proxies /api to the single Go Maglane core process inside Docker Compose, backed by PostgreSQL, Redis, and optional SearXNG. Client applications connect on ports 20000 to 20100 and traffic is rotated and checked through upstream proxies.">
</picture>

The frontend container serves the Angular dashboard and proxies `/api` to a
single Go backend process that runs the REST/GraphQL API, scraper, continuous
checker, and rotating listeners. PostgreSQL is the encrypted system of record
for routes, workspaces, and check history; Redis handles the check queue and
statistics stream.

This repository holds Docker Compose, the installers, the local demo, and
release validation. The Go implementation and design decisions live in
[maglane-backend](https://github.com/maglane-io/maglane-backend)
([architecture walkthrough](https://github.com/maglane-io/maglane-backend/blob/main/docs/architecture.md),
[ADRs](https://github.com/maglane-io/maglane-backend/tree/main/docs/adr)),
alongside the [system architecture reference](https://maglane.io/docs/reference/architecture/).

| Repository | Content |
| --- | --- |
| [maglane](https://github.com/maglane-io/maglane) | Docker Compose, installers, local demo, updates, and release validation |
| [maglane-backend](https://github.com/maglane-io/maglane-backend) | Go API, checker, scraper, background jobs, and rotating proxy listeners ([architecture](https://github.com/maglane-io/maglane-backend/blob/main/docs/architecture.md), [ADRs](https://github.com/maglane-io/maglane-backend/tree/main/docs/adr)) |
| [maglane-frontend](https://github.com/maglane-io/maglane-frontend) | Angular web dashboard |
| [maglane-docs](https://github.com/maglane-io/maglane-docs) | User guides, crawler recipes, API reference, and operations docs |
| [maglane-website](https://github.com/maglane-io/maglane-website) | Public website and [blog](https://maglane.io/blog/) at maglane.io |

## Screenshots

<table>
<tr>
<td width="50%" align="center">
  <img src="resources/screenshots/proxyList.png" alt="Proxy list"><br>
  <sub>Proxy list</sub>
</td>
<td width="50%" align="center">
  <img src="resources/screenshots/proxyDetails.png" alt="Proxy details"><br>
  <sub>Proxy details</sub>
</td>
</tr>
<tr>
<td width="50%" align="center">
  <img src="resources/screenshots/workspace.png" alt="Workspace usage and forecast"><br>
  <sub>Workspace usage and forecast</sub>
</td>
<td width="50%" align="center">
  <img src="resources/screenshots/alerts.png" alt="Alerts and open incidents"><br>
  <sub>Alerts and open incidents</sub>
</td>
</tr>
</table>

## Documentation and blog

- [Try the local demo](https://maglane.io/docs/getting-started/demo/) to test rotation and failover with two local upstreams.
- Follow [your first proxy](https://maglane.io/docs/learn/first-proxy/) and the [Scrapy recipe](https://maglane.io/docs/integrations/scrapy/) to wire up a crawler.
- Configure [rotating proxies](https://maglane.io/docs/user-guide/rotating-proxies/), [checker settings and tag rules](https://maglane.io/docs/user-guide/checker-and-judges/), [SearXNG discovery](https://maglane.io/docs/user-guide/searxng/), and [alerts](https://maglane.io/docs/user-guide/alerts/).
- Browse the [full documentation](https://maglane.io/docs/) for the REST/GraphQL API, configuration, security, and upgrades.
- Read the [Maglane blog](https://maglane.io/blog/) for migration guides (Scrapoxy, mubeng).

## Need help setting up?

Get 15 minutes of setup help by opening a
[setup-help discussion](https://github.com/maglane-io/maglane/discussions/new?category=setup-help)
and sharing what you want to route.

For quick questions, join [Discord](https://discord.gg/7FWAGXzhkC). To report a
bug, [open an issue](https://github.com/maglane-io/maglane/issues).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) and the
[contributing guide](https://maglane.io/docs/contributing/) for repository
ownership, local development, and validation checks.

## License

Maglane is licensed under the GNU Affero General Public License v3.0.
See [LICENSE](LICENSE).

The [AbuseIPDB](https://www.abuseipdb.com/) logo is used with permission.
