# syntax=docker/dockerfile:1.7

# ---------------------------------------------------------------------------
# Deemix server build stage
# ---------------------------------------------------------------------------
FROM --platform=$TARGETPLATFORM docker.io/library/node:21-alpine AS deemix

ARG TARGETPLATFORM
ARG BUILDPLATFORM
# deemix-gui is frozen upstream; pin the last main commit for reproducible builds.
ARG DEEMIX_GUI_REPO=https://gitlab.com/RemixDev/deemix-gui.git
ARG DEEMIX_GUI_COMMIT=5d447b6035d9771757db9340da87a0375606971f

RUN echo "Building for TARGETPLATFORM=$TARGETPLATFORM | BUILDPLATFORM=$BUILDPLATFORM"
RUN apk add --no-cache git jq python3 make gcc musl-dev g++
RUN git clone "${DEEMIX_GUI_REPO}" /deemix-gui && \
    cd /deemix-gui && \
    git checkout "${DEEMIX_GUI_COMMIT}" && \
    git submodule update --init --recursive
WORKDIR /deemix-gui
RUN case "$TARGETPLATFORM" in \
        "linux/amd64") \
            jq '.pkg.targets = ["node16-alpine-x64"]' ./server/package.json > tmp-json ;; \
        "linux/arm64") \
            jq '.pkg.targets = ["node16-alpine-arm64"]' ./server/package.json > tmp-json ;; \
        *) \
            echo "Platform $TARGETPLATFORM not supported" && exit 1 ;; \
    esac && \
    mv tmp-json /deemix-gui/server/package.json
RUN yarn install-all
# Patching deemix: see issue https://github.com/youegraillot/lidarr-on-steroids/issues/63
RUN sed -i 's/const channelData = await dz.gw.get_page(channelName)/let channelData; try { channelData = await dz.gw.get_page(channelName); } catch (error) { console.error(`Caught error ${error}`); return [];}/' ./server/src/routes/api/get/newReleases.ts
RUN yarn dist-server
RUN mv /deemix-gui/dist/deemix-server /deemix-server

# ---------------------------------------------------------------------------
# Runtime image
#
# Based on the latest plugin-enabled Lidarr build. We intentionally do NOT use
# the s6-overlay from the base image: the original s6 setup runs as root,
# rewrites /etc and /usr at boot and therefore cannot run with a read-only root
# filesystem or as an arbitrary non-root user. Instead our own supervisor starts
# Lidarr and Deemix directly as UID/GID 1000 and only writes to mounted volumes.
# ---------------------------------------------------------------------------
FROM ghcr.io/hotio/lidarr:pr-plugins

LABEL maintainer="youegraillot" \
      org.opencontainers.image.source="https://github.com/youegraillot/lidarr-on-steroids" \
      org.opencontainers.image.description="Lidarr with Deemix, rootless and read-only filesystem friendly"

ENV DEEMIX_SINGLE_USER=true \
    AUTOCONFIG=true \
    CLEAN_DOWNLOADS=true \
    PUID=1000 \
    PGID=1000 \
    UMASK=022 \
    CONFIG_DIR=/config \
    HOME=/config

# ffmpeg for conversion, inotify-tools for the ARL watcher, tini-free (bash reaps)
RUN apk add --no-cache ffmpeg inotify-tools && \
    rm -rf /var/cache/apk/*

# flac2mp3 / flac2custom conversion scripts
COPY lidarr-flac2mp3/root/usr/local/bin/ /usr/local/bin/

# deemix
COPY --from=deemix /deemix-server /deemix-server

# rootless supervisor + autoconfig + clean-downloads + default deemix config
COPY root/usr/local/bin/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY root/usr/local/bin/autoconfig.sh /usr/local/bin/autoconfig.sh
COPY root/usr/local/bin/clean-downloads.sh /usr/local/bin/clean-downloads.sh
COPY root/etc/autoconfig/ /etc/autoconfig/
COPY root/etc/deemix/config.json /etc/deemix/config.json

RUN chmod 0755 /deemix-server /usr/local/bin/*.sh && \
    mkdir -p /config /config_deemix /downloads /music /tmp && \
    chown -R 1000:1000 /config /config_deemix /downloads /music && \
    chmod 0775 /config /config_deemix /downloads /music

# Run as the unprivileged user baked into the base image.
USER 1000:1000

VOLUME ["/config", "/config_deemix", "/downloads", "/music"]
EXPOSE 6595 8686

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
