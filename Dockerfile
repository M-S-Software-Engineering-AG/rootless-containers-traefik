FROM --platform=$BUILDPLATFORM golang:1.27-bookworm AS access-log-exporter

ARG TARGETOS
ARG TARGETARCH
ARG TARGETVARIANT

WORKDIR /access-log-exporter

COPY go.mod .
COPY access-log-exporter/ access-log-exporter/

RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH GOARM=${TARGETVARIANT#v} \
    go build -o /out/access-log-exporter ./access-log-exporter

FROM --platform=$BUILDPLATFORM debian:trixie-slim AS build

ARG TARGETARCH
ARG TARGETVARIANT
ARG TRAEFIK_VERSION
ARG SUPERVISOR_VERSION
ARG CROWDSEC_PLUGIN_VERSION
ARG ENV2YML_VERSION

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    libcap2-bin \
    tzdata

WORKDIR /traefik_temp

RUN curl -fsSL https://github.com/traefik/traefik/releases/download/${TRAEFIK_VERSION:?}/traefik_${TRAEFIK_VERSION}_linux_${TARGETARCH}${TARGETVARIANT}.tar.gz \
    | tar -xz traefik
RUN setcap cap_net_bind_service=+ep traefik
RUN curl -fsSL -o container-supervisor \
    https://github.com/M-S-Software-Engineering-AG/container-supervisor/releases/download/$SUPERVISOR_VERSION/container-supervisor-linux-$TARGETARCH$TARGETVARIANT \
    && chmod +x container-supervisor
RUN curl -fsSL -o env2yml \
    https://github.com/M-S-Software-Engineering-AG/env2yml/releases/download/$ENV2YML_VERSION/env2yml-linux-$TARGETARCH$TARGETVARIANT \
    && chmod +x env2yml
COPY --from=access-log-exporter /out/access-log-exporter ./access-log-exporter
RUN mkdir -p config/dynamic logs
RUN mkdir -p plugins-local/src/github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin \
    && curl -fsSL https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin/archive/refs/tags/${CROWDSEC_PLUGIN_VERSION:?}.tar.gz \
    | tar -xz --strip-components=1 -C plugins-local/src/github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin

FROM debian:trixie-slim AS busybox

RUN apt-get update && apt-get install -y --no-install-recommends busybox-static

RUN mkdir -p /busybox_root/bin \
    && cp /bin/busybox /busybox_root/bin/busybox \
    && for applet in $(/bin/busybox --list); do \
         [ "$applet" = busybox ] || ln -sf /bin/busybox "/busybox_root/bin/$applet"; \
       done

FROM scratch AS final
COPY --from=build --chown=65532:65532 /traefik_temp/ /home/nonroot/
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
COPY --from=build /usr/share/zoneinfo/ /usr/share/zoneinfo/
COPY supervisor.yml /container-supervisor/config.yml
USER 65532:65532
WORKDIR /home/nonroot

# Ping on its own entrypoint so the healthcheck works out of the box; `traefik healthcheck` reads the same TRAEFIK_* env.
ENV TRAEFIK_ENTRYPOINTS_TRAEFIKINTERNAL_ADDRESS=:1234/tcp \
    TRAEFIK_PING=true \
    TRAEFIK_PING_ENTRYPOINT=traefikinternal
HEALTHCHECK --interval=10s --timeout=3s --retries=3 --start-period=10s \
    CMD ["/home/nonroot/traefik", "healthcheck"]

EXPOSE 80 443
ENTRYPOINT ["/home/nonroot/container-supervisor"]

FROM final AS debug
COPY --from=busybox /busybox_root/bin/ /bin/
