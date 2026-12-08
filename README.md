# rootless-containers-traefik

[Traefik](https://traefik.io/) on `scratch` — the release binary, a CA bundle
and nothing else, plus an optional exporter that ships the access log to
[CrowdSec](https://www.crowdsec.net/).

## How it differs from `traefik`

| | official image | this image |
| --- | --- | --- |
| Base | Alpine | `scratch` |
| User | `root` | uid/gid `65532` |
| Ports 80/443 | bound as root | bound via `cap_net_bind_service` on the binary |
| Working dir | `/` | `/home/nonroot` |
| PID 1 | Traefik | `container-supervisor` |
| Configuration | flags or `TRAEFIK_*` env vars | `TRAEFIK_*` env vars only |
| Shell, package manager, `/etc/passwd` | present | none |

Everything else is stock Traefik: same `TRAEFIK_*` env vars, same static and
dynamic configuration files.

### Traefik flags do not work as container arguments

The entrypoint is `container-supervisor`, not Traefik, so anything appended to
`docker run` (or a compose `command:`) goes to the supervisor and never reaches
Traefik. Every Traefik flag has an environment equivalent — uppercase it, drop
the leading dashes and replace `.` with `_`:

```yaml
# does nothing
command:
  - --entrypoints.web.address=:80

# use this instead
environment:
  TRAEFIK_ENTRYPOINTS_WEB_ADDRESS: ":80"
```

A static configuration file is `TRAEFIK_CONFIGFILE`, not `--configFile`.

## What's inside

| Component | Repo | Pinned by |
| --- | --- | --- |
| Traefik | [traefik/traefik](https://github.com/traefik/traefik) | `TRAEFIK_VERSION` |
| container-supervisor | [container-supervisor](https://github.com/M-S-Software-Engineering-AG/container-supervisor) | `SUPERVISOR_VERSION` |
| access-log-exporter | `access-log-exporter/` in this repo | built from source with the image |
| crowdsec-bouncer plugin | [maxlerebourg/crowdsec-bouncer-traefik-plugin](https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin) | `CROWDSEC_PLUGIN_VERSION` |
| env2yml | [env2yml](https://github.com/M-S-Software-Engineering-AG/env2yml) | `ENV2YML_VERSION` — renders dynamic config from env, [off by default](#generating-dynamic-config-from-env-vars) |

## Usage

```sh
docker run --rm -p 80:80 -p 443:443 \
  -v ./dynamic.yml:/home/nonroot/config/dynamic.yml:ro \
  -e TRAEFIK_ENTRYPOINTS_WEB_ADDRESS=:80 \
  -e TRAEFIK_PROVIDERS_FILE_FILENAME=config/dynamic.yml \
  ghcr.io/m-s-software-engineering-ag/rootless-containers-traefik:v3.7.9-1.0
```

Traefik takes its whole static configuration from `TRAEFIK_*` environment
variables, so nothing has to be mounted for a basic run. To use a config file
instead, mount it and point Traefik at it — it is not read from
`/etc/traefik/traefik.yml` by default here, because that path does not exist in
the image:

```sh
docker run --rm -p 80:80 \
  -v ./traefik.yml:/home/nonroot/config/traefik.yml:ro \
  -e TRAEFIK_CONFIGFILE=/home/nonroot/config/traefik.yml \
  ghcr.io/m-s-software-engineering-ag/rootless-containers-traefik:v3.7.9-1.0
```

`/home/nonroot` is the working directory, so relative paths in the
configuration (ACME storage, dynamic config files, plugin storage) resolve
there. `/home/nonroot/config` is an empty directory owned by uid 65532 to mount
those into; `/home/nonroot/config/dynamic` is a second one, empty unless
the [`config` process](#generating-dynamic-config-from-env-vars) is enabled. Mounting over `/home/nonroot` itself hides the binary
and the container will not start.

ACME storage has to be a writable, mounted path owned by uid 65532 — the image
has no writable layer worth persisting:

```sh
docker run --rm -p 80:80 -p 443:443 \
  -v acme:/home/nonroot/config \
  -e TRAEFIK_CERTIFICATESRESOLVERS_LE_ACME_STORAGE=config/acme.json \
  ...
```

### access-log-exporter — access logs to CrowdSec

`access-log-exporter` ships Traefik's access log to CrowdSec's
[`http` datasource](https://docs.crowdsec.net/docs/data_sources/http/) — the
[crowdsec](../crowdsec/) image in this repo, or any other: every 5
seconds it reads the lines added since the last run and POSTs them as
newline-delimited JSON. CrowdSec's `crowdsecurity/traefik-logs` parser reads
them as-is.

It is **disabled by default**, and pushing over HTTP rather than letting
CrowdSec acquire the log itself is deliberate: `source: docker` needs the Docker
socket, which is Swarm-only and not something this image will mount, and
`source: file` needs a shared volume whose topology differs between Swarm and
Kubernetes. A POST to a service address is byte-for-byte the same deployment on
both, needs no volume, and several Traefik replicas need no coordination —
each keeps its own offset beside its own log file.

| Variable | Default | Meaning |
| --- | --- | --- |
| `SUPERVISOR_PROCESSES__ACCESSLOG__ENABLED` | `false` | set to `true` to run access-log-exporter at all |
| `SUPERVISOR_PROCESSES__ACCESSLOG__TICKER` | `@every 5s` | how often it runs. The `@every` prefix is mandatory |
| `ACCESSLOGEXPORTER_URL` | — | POST target. `http://user:pass@host:8081/traefik` sends basic auth. Required once enabled; without it the process aborts |
| `ACCESSLOGEXPORTER_FILE` | `/home/nonroot/logs/access.log` | access log to read. Must match `TRAEFIK_ACCESSLOG_FILEPATH` |
| `ACCESSLOGEXPORTER_STATE` | `<FILE>.offset` | where the byte offset is kept |
| `ACCESSLOGEXPORTER_BATCH` | `1000` | lines per request; one run loops until it reaches the end of the file |
| `ACCESSLOGEXPORTER_MAX_SIZE` | `67108864` (64 MiB) | truncate the log above this many bytes; `0` truncates every run, `-1` never truncates |
| `ACCESSLOGEXPORTER_HEADER_KEY` | — | header name for `auth_type: headers`, e.g. `x-api-key` |
| `ACCESSLOGEXPORTER_HEADER_VALUE` | — | header value; pair with `_KEY` — see [Header auth from a secret](#header-auth-from-a-secret) |
| `ACCESSLOGEXPORTER_CONTENT_TYPE` | `application/x-ndjson` | request content type |
| `ACCESSLOGEXPORTER_ECHO` | `false` | also print the lines it reads to stdout |

Every variable above also honours a `_FILE` twin: set
`ACCESSLOGEXPORTER_HEADER_VALUE_FILE=/run/secrets/api-key` and the value is read
from that path (trailing whitespace trimmed) instead of the environment, so
secrets never sit in the process environment. The `_FILE` form wins when both
are set.

Traefik has to write the access log to a **file** in **JSON**: stdout belongs to
container-supervisor, so a sibling process cannot read it, and the CrowdSec
parser only accepts lines starting with `{`.

```yaml
services:
  traefik:
    image: ghcr.io/m-s-software-engineering-ag/rootless-containers-traefik:v3.7.9-1.0
    environment:
      SUPERVISOR_PROCESSES__ACCESSLOG__ENABLED: "true"
      ACCESSLOGEXPORTER_URL: http://traefik:change-me@crowdsec:8081/traefik
      TRAEFIK_ACCESSLOG_FILEPATH: /home/nonroot/logs/access.log
      TRAEFIK_ACCESSLOG_FORMAT: json
      TRAEFIK_ENTRYPOINTS_WEB_ADDRESS: ":80"
    ports:
      - 80:80

  crowdsec:
    image: ghcr.io/basecrusher/rootless-containers/crowdsec:v1.7.8-1.0
    environment:
      SUPERVISOR_PROCESSES__CSCLI__ENABLED: "true"
      SUPERVISOR_PROCESSES__CSCLI__ARGUMENTS: collections install crowdsecurity/traefik
    volumes:
      - ./acquis.yaml:/etc/crowdsec/acquis.d/traefik.yaml:ro
      - csdata:/var/lib/crowdsec/data

volumes:
  csdata:
```

```yaml
# acquis.yaml
source: http
listen_addr: 0.0.0.0:8081
path: /traefik
auth_type: basic_auth
basic_auth:
  username: traefik
  password: change-me
labels:
  type: traefik
```

Authentication is mandatory on CrowdSec's side. `basic_auth` needs nothing here
beyond the userinfo in `ACCESSLOGEXPORTER_URL`, as above; for
`auth_type: headers` set `ACCESSLOGEXPORTER_HEADER_KEY: x-api-key` and
`ACCESSLOGEXPORTER_HEADER_VALUE: change-me`, and drop the userinfo from the URL.
A `Content-Type` set this way is overwritten by `ACCESSLOGEXPORTER_CONTENT_TYPE`.
The `http` source needs a port of its own — `8080` is CrowdSec's own LAPI.

#### Header auth from a secret

Keep the key out of the environment with the `_FILE` twin. In compose, mount a
secret and point `ACCESSLOGEXPORTER_HEADER_VALUE_FILE` at it:

```yaml
    environment:
      ACCESSLOGEXPORTER_HEADER_KEY: x-api-key
      ACCESSLOGEXPORTER_HEADER_VALUE_FILE: /run/secrets/crowdsec-api-key
    secrets:
      - crowdsec-api-key

secrets:
  crowdsec-api-key:
    file: ./crowdsec-api-key
```

On Kubernetes, mount the `Secret` and read the value from the file, or inject it
straight into `ACCESSLOGEXPORTER_HEADER_VALUE` with a `secretKeyRef`:

```yaml
        env:
          - name: ACCESSLOGEXPORTER_HEADER_KEY
            value: x-api-key
          - name: ACCESSLOGEXPORTER_HEADER_VALUE
            valueFrom:
              secretKeyRef:
                name: crowdsec-api-key
                key: value
```

The variables are read from the container environment, which every process
inherits. container-supervisor can also scope them to this one process, but only
from a config file mounted over `/container-supervisor/config.yml` — and that
file replaces the one in the image, so it has to declare `traefik` and
`config` again as well:

```yaml
processes:
  accesslog:
    path: /home/nonroot/access-log-exporter
    type: ticker
    ticker: "@every 5s"
    on_failure: continue
    environment:
      ACCESSLOGEXPORTER_HEADER_KEY: x-api-key
      ACCESSLOGEXPORTER_HEADER_VALUE: change-me
```

The `SUPERVISOR_PROCESSES__ACCESSLOG__ENVIRONMENT__*` override form does
**not** work for this: container-supervisor lowercases the whole key path, so the
process is handed `accesslogexporter_header_key` and nothing reads it. Set the
variables on the container instead.

On Kubernetes only the URL changes — no volume, no host path, no sidecar:

```yaml
        env:
          - name: SUPERVISOR_PROCESSES__ACCESSLOG__ENABLED
            value: "true"
          - name: ACCESSLOGEXPORTER_URL
            value: http://traefik:change-me@crowdsec.crowdsec.svc:8081/traefik
          - name: TRAEFIK_ACCESSLOG_FILEPATH
            value: /home/nonroot/logs/access.log
          - name: TRAEFIK_ACCESSLOG_FORMAT
            value: json
        volumeMounts:
          - name: config
            mountPath: /home/nonroot/config
      volumes:
        - name: config
          emptyDir: {}
```

With `readOnlyRootFilesystem: true` that `emptyDir` is required: Traefik writes
the log and access-log-exporter writes `access.log.offset` next to it.

#### Access logs leave stdout

Traefik only writes the access log to stdout when no `filePath` is set, so
pointing it at a file to ship it takes those lines off the console.
`ACCESSLOGEXPORTER_ECHO: "true"` puts them back — access-log-exporter prints
every line it reads, so `docker logs` and `kubectl logs` still show them. They
arrive up to
one tick late and out of order with Traefik's own output, and carry the
`[accesslog   ]` supervisor prefix like every other process — strip it to parse
them as stock Traefik output. Traefik's application log (errors, ACME, routing)
stays on stdout either way.

#### Failure handling

The offset on disk is the only state and it advances only on a `200`, so the log
file is the buffer: a failed POST is resent on the next tick and a container
restart resumes where it left off. `on_failure: continue` keeps a failing
exporter from taking Traefik down with it.

A `400` is the exception. CrowdSec answers `400` for malformed JSON, and since
the offset never advances past bytes that were not accepted, one bad line would
otherwise be retried every 5 seconds forever and shipping would stop dead. So a
rejected batch is resent one line at a time; the lines that still `400` are
logged and skipped. A whole batch failing that way means the log is not JSON —
almost always `TRAEFIK_ACCESSLOG_FORMAT` left at `common`, which the log line
says outright. `401`, `413`, `5xx`, timeouts and connection refused are treated
as transient and simply retried.

A half-written line at the end of the file is left alone: only bytes up to the
last newline are ever shipped.

#### Rotation

Nothing else rotates this file, so access-log-exporter truncates it once it has
shipped everything and the file is over `ACCESSLOGEXPORTER_MAX_SIZE`. Traefik
opens the access
log in append mode, so the next line it writes lands at the start of the empty
file — no signal or restart needed. Lines written in the instant between the
last read and the truncate are lost; CrowdSec decides over many requests, so
that window does not matter in practice.

Truncation only ever happens after a run shipped everything, so a CrowdSec
outage can never drop unsent lines. `MAX_SIZE=0` truncates on every run, which
keeps the file at 5 seconds of traffic and is the cheapest setting when nothing
persists the log anyway. `MAX_SIZE=-1` disables it, for a mounted volume with
its own rotation.

### crowdsec-bouncer plugin — baked in, offline

The [crowdsec-bouncer-traefik-plugin](https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin)
source is shipped inside the image under
`/home/nonroot/plugins-local/src/github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin`,
so it loads with **no runtime download**. Traefik's remote `experimental.plugins`
config fetches sources into a writable `plugins-storage` at startup, which a
`scratch` image with no writable layer and no guaranteed network cannot do — the
equivalent that works here is `localPlugins`, which reads that baked-in tree. The
plugin version is pinned by the `CROWDSEC_PLUGIN_VERSION` bake variable, not by
runtime config.

Register it as a local plugin and use it in a middleware. Static config is
`TRAEFIK_*` env vars here, so:

```yaml
    environment:
      TRAEFIK_EXPERIMENTAL_LOCALPLUGINS_crowdsec_MODULENAME: github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin
```

`crowdsec` is the reference name — keep it dash-free so it survives the env-var
key path. Then configure a middleware in dynamic configuration, e.g.:

```yaml
http:
  middlewares:
    crowdsec:
      plugin:
        crowdsec:
          crowdsecLapiKey: <bouncer-key>
          crowdsecLapiHost: crowdsec:8080
```

See the plugin's own README for the full option set. To use a different plugin
version, rebuild with `CROWDSEC_PLUGIN_VERSION=vX.Y.Z docker buildx bake`.

### Generating dynamic config from env vars

When mounting a dynamic config file is awkward, `supervisor.yml` ships a `config`
process that runs [`env2yml`](https://github.com/M-S-Software-Engineering-AG/env2yml) to build
`/home/nonroot/config/dynamic/config.yml` from `TRAEFIKCONFIG_`-prefixed
variables before Traefik starts. It is **disabled by default**; enable it, point
the file provider at the dynamic directory, and set the values:

```yaml
    environment:
      SUPERVISOR_PROCESSES__CONFIG__ENABLED: "true"
      TRAEFIK_PROVIDERS_FILE_DIRECTORY: /home/nonroot/config/dynamic
      TRAEFIKCONFIG_tls__options__default__sniStrict: "true"
      TRAEFIKCONFIG_tls__options__default__minVersion: VersionTLS12
      TRAEFIKCONFIG_tls__options__default__cipherSuites__0: TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256
      TRAEFIKCONFIG_tls__options__default__cipherSuites__1: TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256
      TRAEFIKCONFIG_tls__options__default__cipherSuites__2: TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384
```

writes `/home/nonroot/config/dynamic/config.yml`:

```yaml
tls:
  options:
    default:
      sniStrict: true
      minVersion: VersionTLS12
      cipherSuites:
        - TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256
        - TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256
        - TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384
```

env2yml's rules: `__` becomes nesting, a numeric segment becomes a list index
(`…cipherSuites__0`), and the key is taken **verbatim** — write the Traefik keys
in their own case under the uppercase `TRAEFIKCONFIG_` prefix. It writes the file
directly (`-out`), and `traefik` `depends_on` it `exit: any`, so when enabled
Traefik waits for the file and when disabled the step is skipped and startup
proceeds. The output lands under `/home/nonroot/config` — if you mount that
read-only, the write fails and, as a `one_shot` left at `on_failure: fail`,
aborts the start rather than running against a stale file.

### The Docker provider requires a socket proxy

Do not mount `/var/run/docker.sock` into this image. It is `root:root`, so uid
65532 cannot read it and `--providers.docker` fails with *permission denied* on
every retry — and the only ways to fix that directly (`--group-add` the socket's
gid, or running as root) hand the container root-equivalent control of the host,
which is the entire thing this image exists to avoid.

Put a read-only socket proxy in front of it instead and point Traefik at the
proxy over TCP. Use
[docker-socket-proxy-go](https://github.com/M-S-Software-Engineering-AG/docker-socket-proxy-go) —
the companion image to this one, read-only by default with every API section
denied until you enable it:

```yaml
services:
  dockerproxy:
    image: ghcr.io/m-s-software-engineering-ag/docker-socket-proxy-go:latest
    environment:
      CONTAINERS: "true"
      EVENTS: "true"
      VERSION: "true"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    networks: [internal]

  traefik:
    image: ghcr.io/m-s-software-engineering-ag/rootless-containers-traefik:v3.7.9-1.0
    environment:
      TRAEFIK_ENTRYPOINTS_WEB_ADDRESS: ":80"
      TRAEFIK_PROVIDERS_DOCKER: "true"
      TRAEFIK_PROVIDERS_DOCKER_ENDPOINT: tcp://dockerproxy:2375
      TRAEFIK_PROVIDERS_DOCKER_EXPOSEDBYDEFAULT: "false"
    ports:
      - 80:80
    networks: [internal]

networks:
  internal:
```

Traefik needs `VERSION` (API handshake), `CONTAINERS` (discovery) and `EVENTS`
(live reconfiguration); add `SERVICES` and `TASKS` for Swarm. Everything else
stays denied and `READONLY` defaults to `true`, so a compromised Traefik cannot
start containers or reach the rest of the Docker API. The proxy is the only
thing touching the socket, and it never has to run in this image.

### Scratch caveats

- **No shell.** `docker exec` and shell-form health checks do not work; use
  `docker logs`, Traefik's `ping` and `metrics` endpoints, or the `-debug` image
  below.
- **No built-in healthcheck.** `HEALTHCHECK` is Docker-specific, so the image
  ships none. To add one, enable ping and run `traefik healthcheck` (exec form,
  no shell), e.g. in Compose:

  ```yaml
  environment:
    TRAEFIK_PING: "true"
  healthcheck:
    test: ["CMD", "/home/nonroot/traefik", "healthcheck"]
    interval: 10s
    timeout: 3s
    retries: 3
    start_period: 10s
  ```

  `traefik healthcheck` reads the same `TRAEFIK_*` env as Traefik, so it finds
  ping wherever you put it (default: the `traefik` entrypoint, `:8080`; move it
  with `TRAEFIK_PING_ENTRYPOINT`). With a static config file
  (`TRAEFIK_CONFIGFILE`) Traefik ignores `TRAEFIK_*` env, so enable ping in
  that file. Kubernetes can use the same command as an `exec` probe, or an
  `httpGet` probe on `/ping`.
- **Log lines are prefixed.** container-supervisor labels each process's output,
  so `docker logs` shows `[traefik    ] …` rather than stock Traefik format.
  Anything parsing the logs has to strip the prefix, echoed access lines
  (`[accesslog   ]`) included. The 5s `accesslog` ticker sets `loglevel: warn` in
  `supervisor.yml`, which mutes the supervisor's own `INF starting process` /
  `process exited successfully` lifecycle lines for it (noise every 5s) without
  touching its own output or the `traefik` service's INF logs. Override with
  `SUPERVISOR_PROCESSES__ACCESSLOG__LOGLEVEL` (`info` restores them).
- **UTC unless `TZ` is set.** `/usr/share/zoneinfo` is included, so
  `TZ=Europe/Zurich` switches logs and time-based middleware to local time. An
  unknown zone name falls back to UTC silently.
- **No `/etc/passwd`.** The container runs as numeric uid/gid `65532`, which is
  all Traefik needs; anything resolving the user by name sees none.
- `/etc/ssl/certs/ca-certificates.crt` is present, so ACME and TLS to backends
  verify normally.

### Ports

- `80/tcp`, `443/tcp`

Any port Traefik is configured to listen on works, privileged ones included —
`cap_net_bind_service` is a file capability on the binary, so low ports bind
without root.

## Images

Every release publishes all three platforms:

| Tag | Base | Notes |
| --- | --- | --- |
| `:v3.7.9-1.0`, `:v3.7.9-1`, `:latest` | `scratch` | no shell, no package manager |
| `:v3.7.9-1.0-debug`, `:v3.7.9-1-debug`, `:latest-debug` | `scratch` | identical, plus Debian's static busybox — `/bin/sh` and its applets for `docker exec` |

The debug image is the same `final` stage with one extra layer, so it runs the
same binaries as the same uid; only reach for it when you need to look inside a
running container, and don't deploy it.

All under `ghcr.io/m-s-software-engineering-ag/rootless-containers-traefik`. Tags are
`<version>-Y.Z`: `<version>` is `TRAEFIK_VERSION` (the release that gets
downloaded, so the two can't drift), `Y.Z` is `IMAGE_REVISION` — `Y` for
breaking repackaging of the same Traefik, `Z` for fixes that don't.
`<version>-Y` is a rolling tag that always points at the newest `Z` of that
revision. `latest` follows the newest release.
