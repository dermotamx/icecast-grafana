<h1 align="center">icecast-grafana</h1>

<p align="center">
  Real-time Grafana dashboard for Icecast. One URL in, every mount out.<br>
  Built for networks running one stream or hundreds.
</p>

<p align="center">
  <a href="https://github.com/dermotamx/icecast-grafana/releases/latest"><img alt="release" src="https://img.shields.io/github/v/release/dermotamx/icecast-grafana?sort=semver&cacheSeconds=3600"></a>
  <a href="https://github.com/dermotamx/icecast-grafana/actions/workflows/ci.yml"><img alt="ci" src="https://github.com/dermotamx/icecast-grafana/actions/workflows/ci.yml/badge.svg"></a>
  <img alt="platforms" src="https://img.shields.io/badge/platforms-Windows%20%7C%20Linux%20%7C%20Docker-blue">
  <img alt="license" src="https://img.shields.io/badge/license-MIT-green">
</p>

![Dashboard](docs/dashboard.jpg)

## Features

- **Live metadata for every mount**: station, artist, current title, genre, listeners, peak, bitrate, uptime, stream health, in one sortable, filterable table
- **Audience**: listeners over time (total and top 10), top 15 stations, players (VLC, Android, iOS, browser), unique IPs
- **Behaviour**: arrivals and departures per minute, average listening time, share of listeners leaving within a minute, distribution of listening durations
- **Delivery**: outgoing bandwidth per mount, slow listeners, optional active probe (time to first byte, measured bitrate vs announced bitrate)
- **Zero config**: mounts are discovered automatically, new streams show up on their own
- **Safe by default**: everything bound to 127.0.0.1, random Grafana password, read-only use of the Icecast admin API

![Charts](docs/charts.jpg)

## Install

Grab the archive for your system from the **[latest release](https://github.com/dermotamx/icecast-grafana/releases/latest)**.

### Windows

Unzip, double-click **`INSTALL.bat`**, answer 3 questions.

### Linux

```sh
tar xzf icecast-grafana-linux-amd64.tar.gz
cd icecast-grafana-linux-amd64
sudo ./install.sh
```

Works without `sudo` too (installs in your home folder). `arm64` archives are available for Raspberry Pi and ARM servers.

### Docker

```sh
git clone https://github.com/dermotamx/icecast-grafana
cd icecast-grafana
./install-docker.sh http://my-icecast:8000 admin ICECAST_ADMIN_PASSWORD
```

### What the installer does

1. Asks whether to **install Grafana on this machine** or **connect a Grafana you already have** (it then adds a data source and imports the dashboard through the Grafana API).
2. Asks for the Icecast address and, optionally, the Icecast admin login, and tests both.
3. Downloads Prometheus (and Grafana if needed), configures everything, optionally starts it at boot.
4. Runs a self-check and prints the result:

```
== 5/5  Checking everything ==
  [ OK ] Exporter reads your Icecast
  [ OK ] Icecast admin API (departures, durations, players)
         24 mount(s) detected.
  [ OK ] Prometheus stores the data
  [ OK ] Grafana is running
  [ OK ] Grafana can query Prometheus
  [ OK ] Icecast dashboard is installed

  ALL GOOD.

  Dashboard : http://127.0.0.1:3000
  Login     : admin
  Password  : (generated, also saved in credentials.txt)
```

### Unattended install

Every question has a flag:

```sh
./install.sh --unattended --mode local --icecast-url http://host:8000 --admin-user admin --admin-password xxx
./install.sh --unattended --mode connect --icecast-url http://host:8000 --grafana-url https://grafana.example --grafana-token glsa_xxx
```

```powershell
.\setup.ps1 -Unattended -Mode local -IcecastUrl http://host:8000 -AdminUser admin -AdminPassword xxx
```

Uninstall: `uninstall.bat` on Windows, `./install.sh --uninstall` on Linux.

## Public stats vs admin login

| | without admin login | with admin login |
|---|:-:|:-:|
| Listeners, peak, metadata, bitrate, uptime | ✓ | ✓ |
| Arrivals / departures, listening time | | ✓ |
| Players, unique IPs, slow listeners | | ✓ |
| Bytes sent | | ✓ |

The admin login is only used for read requests (`/admin/stats`, `/admin/listclients`).

## Large networks

- Client lists are only fetched for mounts that have listeners, in parallel (`WORKERS`).
- The probe opens one real connection per probed mount: limit it with `PROBE_MOUNTS`. It is off by default.
- One exporter per Icecast server: run several and add them as extra Prometheus targets.

## Exporter settings

| Variable | Default | |
|---|---|---|
| `ICECAST_URL` | `http://localhost:8000` | Icecast base URL |
| `ICECAST_ADMIN_USER` / `ICECAST_ADMIN_PASSWORD` | empty | enables admin metrics |
| `SCRAPE_INTERVAL` | `2` | seconds between polls |
| `PROBE` / `PROBE_INTERVAL` / `PROBE_MOUNTS` | `false` / `60` / `.*` | active stream probe |
| `WORKERS` | `16` | parallel admin requests |
| `EXPORTER_PORT` / `EXPORTER_BIND` | `9146` / `0.0.0.0` | metrics endpoint |

Metrics are exposed in Prometheus format under the `icecast_` prefix, so the exporter also fits an existing Prometheus setup.

## Build from source

```sh
pip install requests prometheus-client pyinstaller
pyinstaller --onefile --name icecast-exporter exporter/exporter.py
```

Pushing a `v*` tag builds the Windows and Linux (amd64, arm64) archives and publishes a release.

## License

MIT
