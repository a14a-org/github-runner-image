# Ubuntu's gosu package is built with Go 1.22.2. Same program, built with a
# current Go. The base entrypoint calls it as /usr/sbin/gosu.
FROM golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS gosu
RUN CGO_ENABLED=0 GOBIN=/out go install -trimpath -ldflags '-s -w' github.com/tianon/gosu@6456aaa0f3c854d199d0f037f068eb97515b7513

# Runner 2.339.0 and later no longer ship Node 20 (CVE-2026-111497).
FROM myoung34/github-runner:ubuntu-noble@sha256:0b9682d43631e6dd97b624f930f8b0e210dfbb4da241b554cebb4e02910b5f35

USER root

# The base brings podman, buildah and skopeo. No workflow uses them; jobs use
# Docker through the mounted socket, so the Docker daemon (docker-ce) and its
# containerd and runc (CVE-2026-78663) are not needed either. The docker group
# has to stay: the entrypoint gives it the group ID of the mounted socket.
RUN apt-get purge -y podman buildah skopeo gosu docker-ce containerd.io \
    && apt-get autoremove -y --purge \
    && test ! -e /usr/lib/cni \
    && test ! -e /usr/bin/runc && test ! -e /usr/bin/containerd && test ! -e /usr/bin/dockerd \
    && id -nG runner | grep -qw docker \
    && docker --version && docker buildx version && docker compose version
COPY --from=gosu /out/gosu /usr/sbin/gosu
RUN gosu runner id -un | grep -qx runner \
    && test ! -e /actions-runner/externals/node20 \
    && git lfs version

RUN apt-get update && apt-get install -y --no-install-recommends \
      curl \
      unzip \
      ca-certificates \
      gnupg \
      python3 \
      python3-pip \
      build-essential \
    && apt-get install -y --only-upgrade ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Node 24.22.1+ fixes CVE-2026-111497 (Brotli decoder) and distrusts the compromised
# eMudhra intermediates; Node 20 is end-of-life and gets neither fix.
RUN curl -fsSL https://deb.nodesource.com/setup_24.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/* \
    && node -e "const [a,b,c]=process.versions.node.split('.').map(Number); if (a!==24||b<22||(b===22&&c<1)) { console.error('node '+process.version+' < 24.22.1'); process.exit(1) }" \
    && node --version \
    && npm --version

ARG BUN_VERSION=1.4.4
RUN curl -fsSL https://bun.sh/install | BUN_INSTALL=/usr/local bash -s "bun-v${BUN_VERSION}" \
    && bun --version

# Google Chrome stable, where Playwright's "chrome" channel looks for it
# (/opt/google/chrome/chrome). Hosted runner images ship it; without it every
# job that uses the channel installs Chrome and its system libraries itself,
# into the runner's writable layer. The package also pulls in the shared
# libraries that Playwright's own Chromium needs.
RUN curl -fsSL https://dl.google.com/linux/linux_signing_key.pub \
      | gpg --dearmor -o /usr/share/keyrings/google-chrome.gpg \
    && echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" \
      > /etc/apt/sources.list.d/google-chrome.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends google-chrome-stable \
    && rm -rf /var/lib/apt/lists/* \
    && test -x /opt/google/chrome/chrome \
    && google-chrome --version

# Intentionally NOT switching to a non-root USER here.
# The base myoung34/github-runner image expects its entrypoint to run as root
# so it can perform user-dropping based on RUN_AS_ROOT itself. Locking the
# image to UID 1001 here breaks registration with:
#   "RUN_AS_ROOT env var is set to true but ... UID '1001'"
