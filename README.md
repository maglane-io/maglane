<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="resources/logo/maglane-logo-on-dark.svg">
  <img src="resources/logo/maglane-logo-on-light.svg" alt="" width="96">
</picture>

# Maglane

**Self-hosted proxy scraper, checker and rotator**

[Website](https://maglane.io) •
[Documentation](https://maglane.io/docs/) •
[Quick start](#quick-start) •
[Local demo](#local-demo) •
[Discord](https://discord.gg/7FWAGXzhkC)

[![Latest release](https://img.shields.io/github/v/release/maglane-io/maglane?style=flat-square&color=348566)](https://github.com/maglane-io/maglane/releases)
[![Docker pulls](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fmaglane-io%2Fmaglane%2Fbadges%2Fdocker-pulls.json&style=flat-square)](https://hub.docker.com/r/maglane/backend)
[![License: AGPL-3.0](https://img.shields.io/github/license/maglane-io/maglane?style=flat-square)](LICENSE)

</div>

![The Maglane dashboard: alive proxies over 24 hours, open alerts, request traffic and rotating proxy addresses](resources/screenshots/dashboard.png)

Maglane collects proxies from public lists and your own imports, keeps checking
which ones work, and serves the healthy ones through one stable address. Your
code never has to deal with a proxy list again:

```bash
# Same address every time, a different working proxy behind it
curl -x http://localhost:20000 https://example.com
```

When a proxy fails its check, new requests stop using it. When it recovers, it
goes back into rotation.

## Features

<table>
<tr>
<td width="50%" valign="top">

### Collect

- Scrape public proxy lists on a schedule
- Render JavaScript pages with Chromium
- Import your own lists and provider endpoints
- Discover new sources with SearXNG (optional)

</td>
<td width="50%" valign="top">

### Check

- Test HTTP, HTTPS, SOCKS4 and SOCKS5
- Track uptime, latency, anonymity and location
- Score every proxy's reputation from 0 to 100
- Pause or delete proxies that keep failing

</td>
</tr>
<tr>
<td width="50%" valign="top">

### Rotate

- One fixed address per pool, with optional login
- Filter by country, ISP, type, tag, latency or uptime
- HTTP and SOCKS listeners, plus QUIC and HTTP/3
- See the traffic and failures of every pool

</td>
<td width="50%" valign="top">

### Share and monitor

- Separate workspaces with four member roles
- Alerts by email, Slack, Discord or webhook
- REST and GraphQL APIs, text exports
- Prometheus metrics and health endpoints

</td>
</tr>
</table>

<table>
<tr>
<td width="50%"><img src="resources/screenshots/proxyDetails.png" alt="Proxy details with status per protocol, response time, availability and reputation score"></td>
<td width="50%"><img src="resources/screenshots/proxyList.png" alt="Proxy list with tags, latency, type, country and reputation"></td>
</tr>
</table>

<details>
<summary><strong>More screenshots</strong></summary>

<br>

**Alerts and open incidents**

![Alerts page with two open incidents and five alert rules](resources/screenshots/alerts.png)

**Workspace usage and forecast**

![Usage page with checks, scrapes and active proxies this month, and a forecast](resources/screenshots/workspace.png)

</details>

## Quick start

You need [Docker](https://docs.docker.com/get-started/get-docker/) with Docker Compose.

```bash
curl -fsSL https://maglane.io/install.sh | bash
```

<details>
<summary>Windows (PowerShell)</summary>

```powershell
irm https://maglane.io/install.ps1 | iex
```

</details>

Open [localhost:5050](http://localhost:5050) and create your account. The first
account becomes the administrator. Then:

1. Add a proxy list under **Scrape sources**, or import your own under **Proxies**.
2. Create a listener under **Rotating proxies**. Only HTTPS is checked at first. To
   use HTTP or SOCKS proxies, turn them on under **Settings → Checker**.
3. Point your application at the address it shows.

> [!IMPORTANT]
> The installer asks for a `PROXY_ENCRYPTION_KEY`. Back it up and keep it
> unchanged. Without it, stored proxy credentials cannot be decrypted.

You can read [the install script](scripts/install.sh) first, or
[set it up by hand](https://maglane.io/docs/getting-started/installation/).
For a public server, follow the [deployment guide](https://maglane.io/docs/operations/deployment/).

### Local demo

No proxies at hand? The demo brings two local ones and a ready-made listener, so
you can watch requests rotate and fail over. It runs next to a normal install and
is only reachable from your machine.

```bash
curl -fsSL https://maglane.io/install.sh | bash -s -- --demo
```

<details>
<summary>Windows (PowerShell)</summary>

```powershell
& ([scriptblock]::Create((irm https://maglane.io/install.ps1))) -Demo
```

</details>

It prints the login and a `curl` command to try. Run that a few times, and each
response names the proxy it came through:

```text
Served through: demo-upstream-a
Served through: demo-upstream-b
Served through: demo-upstream-a
```

The [demo guide](https://maglane.io/docs/getting-started/demo/) covers failover and cleanup.

## Use it from your code

Anything that supports an HTTP or SOCKS proxy works. With Python:

```python
import requests

proxy = "http://localhost:20000"  # shown under Rotating proxies
response = requests.get(
    "https://example.com",
    proxies={"http": proxy, "https": proxy},
    timeout=30,
)
```

There is a tested [Scrapy recipe](https://maglane.io/docs/integrations/scrapy/),
and the [API reference](https://maglane.io/docs/api/rest-overview/) covers
everything else.

> [!NOTE]
> Public proxies are run by strangers. Don't send passwords or private data
> through them.

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="resources/architecture/architecture-dark.svg">
  <img src="resources/architecture/architecture-light.svg" alt="Maglane architecture: your browser opens the Angular dashboard on port 5050, which forwards /api to the Go core. The core uses PostgreSQL, Redis and optional SearXNG. Your applications connect on ports 20000 to 20100, and the core rotates and checks the upstream proxies.">
</picture>

One Go process runs the API, scraper, checker and rotating listeners. PostgreSQL
stores your data with proxy credentials encrypted, and Redis holds the check
queue. More in the [architecture reference](https://maglane.io/docs/reference/architecture/).

<details>
<summary><strong>Common settings</strong></summary>

<br>

The installer writes these to `maglane/.env`.

| Variable | Default | Description |
| --- | --- | --- |
| `PROXY_ENCRYPTION_KEY` | asked by the installer | Encrypts stored proxy credentials and alert secrets. Never change it. |
| `CORS_ALLOWED_ORIGINS` | localhost | Add your dashboard URL to open it from another machine or domain. |
| `MAGLANE_ENV` | `development` | `production` enforces strong secrets. Use it with `docker-compose.production.yml`. |
| `BACKEND_BIND_ADDRESS` | `127.0.0.1` | Host interface for the API on port `5656`. |
| `TRUSTED_PROXY_CIDRS` | empty | Reverse proxies allowed to set `X-Forwarded-For`. |
| `REDIS_PASSWORD` | empty | Password for the bundled Redis. |
| `SMTP_HOST`, `MAIL_FROM_ADDRESS`, `PUBLIC_APP_URL` | empty | Turn on email for invitations, password resets and alerts. |
| `COMPOSE_PROFILES` | empty | `searxng` starts the bundled SearXNG. |

See [all environment variables](https://maglane.io/docs/reference/environment-variables/).

</details>

## Help and contributing

- **Questions:** ask in [Discussions](https://github.com/maglane-io/maglane/discussions/categories/q-a)
  or on [Discord](https://discord.gg/7FWAGXzhkC). We're happy to help you with the setup.
- **Bugs and ideas:** [open an issue](https://github.com/maglane-io/maglane/issues).
- **Code:** start with [CONTRIBUTING.md](CONTRIBUTING.md). This repository holds Docker Compose
  and the installers. The rest lives in [maglane-backend](https://github.com/maglane-io/maglane-backend) (Go),
  [maglane-frontend](https://github.com/maglane-io/maglane-frontend) (Angular),
  [maglane-docs](https://github.com/maglane-io/maglane-docs) and
  [maglane-website](https://github.com/maglane-io/maglane-website).

## License

[AGPL-3.0](LICENSE). The [AbuseIPDB](https://www.abuseipdb.com/) logo is used with permission.
