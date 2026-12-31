import os
import re
import threading
import time
import xml.etree.ElementTree as ET
from bisect import bisect_left
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from urllib.parse import urlparse

import requests
from prometheus_client import start_http_server
from prometheus_client.core import REGISTRY, CounterMetricFamily, GaugeMetricFamily, HistogramMetricFamily

URL = os.environ.get("ICECAST_URL", "http://localhost:8000").rstrip("/")
ADMIN_USER = os.environ.get("ICECAST_ADMIN_USER", "")
ADMIN_PASSWORD = os.environ.get("ICECAST_ADMIN_PASSWORD", "")
AUTH = (ADMIN_USER, ADMIN_PASSWORD) if ADMIN_USER else None
INTERVAL = float(os.environ.get("SCRAPE_INTERVAL", "2"))
PROBE = os.environ.get("PROBE", "false").lower() in ("1", "true", "yes")
PROBE_INTERVAL = float(os.environ.get("PROBE_INTERVAL", "60"))
PORT = int(os.environ.get("EXPORTER_PORT", "9146"))
PROBE_UA = "icecast-grafana-probe"
PROBE_MOUNTS = re.compile(os.environ.get("PROBE_MOUNTS", ".*"))
BUCKETS = [10, 30, 60, 300, 600, 1800, 3600, 7200, 14400, 43200]

WORKERS = int(os.environ.get("WORKERS", "16"))

http = requests.Session()
http.mount("http://", requests.adapters.HTTPAdapter(pool_maxsize=64))
http.mount("https://", requests.adapters.HTTPAdapter(pool_maxsize=64))
pool = ThreadPoolExecutor(WORKERS)


def num(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return 0.0


def player(user_agent):
    ua = (user_agent or "").lower()
    if "vlc" in ua:
        return "vlc"
    if "android" in ua or "exoplayer" in ua:
        return "android"
    if "iphone" in ua or "ipad" in ua or "cfnetwork" in ua or "applecoremedia" in ua:
        return "ios"
    if "mozilla" in ua:
        return "navigateur"
    return "autre"


def get_json(path):
    r = http.get(URL + path, timeout=5)
    r.raise_for_status()
    return r.json()["icestats"]


def get_xml(path):
    r = http.get(URL + path, auth=AUTH, timeout=5)
    r.raise_for_status()
    return ET.fromstring(r.content)


def uptime_from(iso):
    try:
        return max(0.0, time.time() - datetime.strptime(iso, "%Y-%m-%dT%H:%M:%S%z").timestamp())
    except (TypeError, ValueError):
        return 0.0


def probe_mount(mount):
    started = time.time()
    now = started
    try:
        with http.get(URL + mount, stream=True, timeout=10, headers={"User-Agent": PROBE_UA}) as r:
            r.raise_for_status()
            chunks = r.iter_content(4096)
            next(chunks)
            ttfb = time.time() - started
            window_start = None
            received = 0
            for chunk in chunks:
                now = time.time()
                if now - started >= 3:
                    if window_start is None:
                        window_start = now
                    else:
                        received += len(chunk)
                if now - started >= 9:
                    break
            kbps = received * 8 / 1000 / (now - window_start) if window_start and now > window_start else 0.0
            return ttfb, kbps
    except Exception:
        return None


class IcecastCollector:
    def __init__(self):
        self.lock = threading.Lock()
        self.data = {}
        self.sessions = {}
        self.joined = defaultdict(int)
        self.left = defaultdict(int)
        self.probes = defaultdict(int)
        self.total_joined = 0
        self.total_left = 0
        self.hist = {}
        self.probe = {}
        self.errors = 0

    def record_departure(self, mount, duration):
        counts, total = self.hist.setdefault(mount, ([0] * (len(BUCKETS) + 1), 0.0))
        counts[bisect_left(BUCKETS, duration)] += 1
        self.hist[mount] = (counts, total + duration)

    def poll(self):
        started = time.time()
        try:
            status = get_json("/status-json.xsl")
        except ValueError:
            if not AUTH:
                raise
            root = get_xml("/admin/stats")
            status = {c.tag: c.text for c in root if c.tag != "source"}
            status["source"] = [{c.tag: c.text for c in s} for s in root.findall("source")]
        sources = status.get("source") or []
        if isinstance(sources, dict):
            sources = [sources]
        mounts = {(urlparse(s.get("listenurl", "")).path or "/"): s for s in sources}
        admin_global, admin_sources, clients, admin_ok = {}, {}, {}, False
        if AUTH:
            try:
                root = get_xml("/admin/stats")
                admin_global = {c.tag: c.text for c in root if c.tag != "source"}
                for s in root.findall("source"):
                    admin_sources[s.get("mount")] = {c.tag: c.text for c in s}
                wanted = [m for m, s in mounts.items() if num(s.get("listeners")) > 0 or self.sessions.get(m)]
                fetched = pool.map(lambda m: (m, [{c.tag: c.text for c in l} for l in get_xml("/admin/listclients?mount=" + m).iter("listener")]), wanted)
                clients = dict(fetched)
                admin_ok = True
            except Exception:
                self.errors += 1
        players, unique_ips = {}, {}
        with self.lock:
            if admin_ok:
                for m in set(self.sessions) | set(clients):
                    previous = self.sessions.get(m, {})
                    current = {
                        l["ID"]: (num(l.get("Connected")), l.get("IP", ""), l.get("UserAgent", ""))
                        for l in clients.get(m, [])
                        if "ID" in l and l.get("UserAgent") != PROBE_UA
                    }
                    for listener_id, (duration, _, _) in previous.items():
                        if listener_id not in current:
                            self.record_departure(m, duration)
                    self.joined[m] += len(current.keys() - previous.keys())
                    self.left[m] += len(previous.keys() - current.keys())
                    if current or m in mounts:
                        self.sessions[m] = current
                    else:
                        self.sessions.pop(m, None)
                    players[m] = Counter(player(ua) for _, _, ua in current.values())
                    unique_ips[m] = len({ip for _, ip, _ in current.values()})
            if admin_ok:
                total = int(num(admin_global.get("listener_connections"))) - sum(self.probes.values())
                self.total_joined = max(self.total_joined, total)
                self.total_left = max(self.total_left, total - sum(len(v) for v in self.sessions.values()))
            self.data = {
                "server_id": status.get("server_id", ""),
                "server_uptime": uptime_from(status.get("server_start_iso8601")),
                "mounts": mounts,
                "admin_global": admin_global,
                "admin_sources": admin_sources,
                "admin_ok": admin_ok,
                "players": players,
                "unique_ips": unique_ips,
                "scrape_seconds": time.time() - started,
            }

    def poll_loop(self):
        while True:
            try:
                self.poll()
                up = 1
            except Exception:
                self.errors += 1
                up = 0
            with self.lock:
                self.data["up"] = up
            time.sleep(INTERVAL)

    def probe_loop(self):
        while True:
            with self.lock:
                mounts = list(self.data.get("mounts", {}))
            wanted = [m for m in mounts if PROBE_MOUNTS.search(m)]
            results = dict(zip(wanted, pool.map(probe_mount, wanted)))
            with self.lock:
                for m in wanted:
                    self.probes[m] += 1
            with self.lock:
                self.probe = results
            time.sleep(PROBE_INTERVAL)

    def collect(self):
        with self.lock:
            d = dict(self.data)
            joined, left = dict(self.joined), dict(self.left)
            total_joined, total_left = self.total_joined, self.total_left
            hist = {m: (list(c), s) for m, (c, s) in self.hist.items()}
            probe = dict(self.probe)
            errors = self.errors
        if not d:
            return

        def gauge(name, doc, labels=()):
            return GaugeMetricFamily("icecast_" + name, doc, labels=list(labels))

        def counter(name, doc, labels=()):
            return CounterMetricFamily("icecast_" + name, doc, labels=list(labels))

        up = gauge("up", "Icecast joignable")
        up.add_metric([], d.get("up", 0))
        yield up
        scrape = gauge("scrape_duration_seconds", "Duree du scrape")
        scrape.add_metric([], d.get("scrape_seconds", 0))
        yield scrape
        err = counter("exporter_errors", "Erreurs de scrape")
        err.add_metric([], errors)
        yield err
        uptime = gauge("server_uptime_seconds", "Uptime du serveur")
        uptime.add_metric([], d["server_uptime"])
        yield uptime
        admin = gauge("admin_up", "API admin utilisable")
        admin.add_metric([], 1 if d["admin_ok"] else 0)
        yield admin

        server_fields = [
            ("clients", "gauge", "clients", "Clients connectes (auditeurs + sources)"),
            ("sources", "gauge", "sources", "Sources connectees"),
            ("outgoing_kbitrate", "gauge", "outgoing_kbitrate", "Debit sortant reel kbit/s"),
            ("connections", "counter", "connections", "Connexions totales"),
            ("client_connections", "counter", "client_connections", "Connexions clients totales"),
            ("source_total_connections", "counter", "source_total_connections", "Connexions sources totales"),
            ("stream_kbytes_sent", "counter", "stream_kbytes_sent", "Ko envoyes"),
            ("stream_kbytes_read", "counter", "stream_kbytes_read", "Ko recus"),
        ]
        for name, kind, key, doc in server_fields:
            if key in d["admin_global"]:
                fam = gauge("server_" + name, doc) if kind == "gauge" else counter("server_" + name, doc)
                fam.add_metric([], num(d["admin_global"][key]))
                yield fam

        listeners = gauge("listeners", "Auditeurs", ["mount"])
        peak = gauge("listeners_peak", "Pic d'auditeurs depuis le debut du flux", ["mount"])
        bitrate = gauge("bitrate_kbps", "Bitrate de la source", ["mount"])
        stream_uptime = gauge("stream_uptime_seconds", "Duree de connexion de la source", ["mount"])
        info = gauge("mount_info", "Infos du mount", ["mount", "name", "description", "genre", "url", "server_type", "samplerate", "channels"])
        playing = gauge("now_playing_info", "Titre en cours", ["mount", "artist", "title"])
        unique = gauge("unique_ips", "IP uniques", ["mount"])
        by_player = gauge("listeners_by_player", "Auditeurs par type de lecteur", ["mount", "player"])
        slow = gauge("slow_listeners", "Auditeurs lents", ["mount"])
        sent = counter("bytes_sent", "Octets envoyes aux auditeurs", ["mount"])
        read = counter("bytes_read", "Octets recus de la source", ["mount"])
        conns = counter("listener_connections", "Connexions auditeurs", ["mount"])
        for m, s in d["mounts"].items():
            listeners.add_metric([m], num(s.get("listeners")))
            peak.add_metric([m], num(s.get("listener_peak")))
            bitrate.add_metric([m], num(s.get("bitrate") or s.get("audio_bitrate")))
            stream_uptime.add_metric([m], uptime_from(s.get("stream_start_iso8601")))
            info.add_metric([m] + [str(s.get(k) or "") for k in ("server_name", "server_description", "genre", "server_url", "server_type", "samplerate", "channels")], 1)
            artist, title = str(s.get("artist") or ""), str(s.get("title") or "")
            if not artist and " - " in title:
                artist, title = title.split(" - ", 1)
            playing.add_metric([m, artist, title], 1)
            extra = d["admin_sources"].get(m)
            if extra:
                slow.add_metric([m], num(extra.get("slow_listeners")))
                sent.add_metric([m], num(extra.get("total_bytes_sent")))
                read.add_metric([m], num(extra.get("total_bytes_read")))
                conns.add_metric([m], num(extra.get("listener_connections")))
            if m in d["unique_ips"]:
                unique.add_metric([m], d["unique_ips"][m])
                for p, n in d["players"][m].items():
                    by_player.add_metric([m, p], n)
        for fam in (listeners, peak, bitrate, stream_uptime, info, playing, unique, by_player, slow, sent, read, conns):
            yield fam

        arrivals = counter("listener_arrivals", "Arrivees d'auditeurs", ["mount"])
        departures = counter("listener_departures", "Departs d'auditeurs", ["mount"])
        for m, n in joined.items():
            arrivals.add_metric([m], n)
        for m, n in left.items():
            departures.add_metric([m], n)
        yield arrivals
        every = counter("server_listener_arrivals", "Arrivees exactes, tous mounts")
        every.add_metric([], total_joined)
        yield every
        gone = counter("server_listener_departures", "Departs exacts, tous mounts")
        gone.add_metric([], total_left)
        yield gone
        yield departures
        duration = HistogramMetricFamily("icecast_session_duration_seconds", "Duree d'ecoute des auditeurs partis", labels=["mount"])
        for m, (counts, total) in hist.items():
            running, buckets = 0, []
            for le, c in zip(BUCKETS, counts):
                running += c
                buckets.append((str(le), running))
            buckets.append(("+Inf", running + counts[-1]))
            duration.add_metric([m], buckets, total)
        yield duration

        if PROBE:
            ok = gauge("probe_success", "Le flux repond", ["mount"])
            ttfb = gauge("probe_ttfb_seconds", "Delai avant le premier octet", ["mount"])
            measured = gauge("probe_bitrate_kbps", "Debit mesure en ecoute", ["mount"])
            for m, result in probe.items():
                ok.add_metric([m], 1 if result else 0)
                if result:
                    ttfb.add_metric([m], result[0])
                    measured.add_metric([m], result[1])
            yield ok
            yield ttfb
            yield measured


if __name__ == "__main__":
    collector = IcecastCollector()
    REGISTRY.register(collector)
    start_http_server(PORT, addr=os.environ.get("EXPORTER_BIND", "0.0.0.0"))
    threading.Thread(target=collector.poll_loop, daemon=True).start()
    if PROBE:
        threading.Thread(target=collector.probe_loop, daemon=True).start()
    while True:
        time.sleep(3600)
