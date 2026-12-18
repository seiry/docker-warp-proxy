ARG DEBIAN_RELEASE=trixie
ARG DISTROLESS_IMAGE=gcr.io/distroless/static-debian13
FROM docker.io/debian:${DEBIAN_RELEASE}-slim AS debian

ARG DEBIAN_RELEASE
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        gnupg \
        ca-certificates \
        curl \
        socat && \
    rm -rf /var/lib/apt/lists/*

RUN curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg | \
        gpg --dearmor -o /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg && \
    ARCH="$(dpkg --print-architecture)" && \
    echo "deb [arch=${ARCH} signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ ${DEBIAN_RELEASE} main" \
        > /etc/apt/sources.list.d/cloudflare-client.list

# tpm-udev only adds udev rules for /dev/tpm*, which a container never has, yet pulls in udev and
# systemd (~30 MiB); this stub satisfies the libtss2 packages' unversioned Depends on it.
RUN mkdir -p /tmp/tpm-udev-stub/DEBIAN && \
    printf '%s\n' \
        'Package: tpm-udev-stub' \
        'Version: 1' \
        'Architecture: all' \
        'Maintainer: docker-warp-proxy' \
        'Provides: tpm-udev' \
        'Description: stands in for tpm-udev; containers have no TPM device' \
        > /tmp/tpm-udev-stub/DEBIAN/control && \
    dpkg-deb --build /tmp/tpm-udev-stub /tmp/tpm-udev-stub.deb && \
    dpkg -i /tmp/tpm-udev-stub.deb && \
    rm -rf /tmp/tpm-udev-stub /tmp/tpm-udev-stub.deb

# The proxy runs only warp-svc and warp-cli; the support and DEX test tools are ~60 MiB.
RUN printf '%s\n' 'path-exclude=/bin/warp-diag' 'path-exclude=/bin/warp-dex' \
        > /etc/dpkg/dpkg.cfg.d/warp-proxy-exclude

# cloudflare-mesh is the WARP client without its GUI: the same warp-svc and warp-cli as
# cloudflare-warp, minus the GTK/WebKit stack (~570 MiB) that only warp-taskbar uses.
ARG WARP_PACKAGE=cloudflare-mesh
ARG WARP_VERSION
# The binaries ship with symbol tables (~40 MiB). strip rewrites the file and so drops the
# capabilities the package's postinst sets on warp-svc: read them before, write them back after.
RUN apt-get update && \
    apt-get install -y --no-install-recommends "${WARP_PACKAGE}${WARP_VERSION:+=$WARP_VERSION}" binutils && \
    caps="$(getcap /bin/warp-svc | cut -d' ' -f2)" && \
    strip --strip-unneeded /bin/warp-svc /bin/warp-cli && \
    if [ -n "$caps" ]; then setcap "$caps" /bin/warp-svc; fi && \
    [ "$(getcap /bin/warp-svc | cut -d' ' -f2)" = "$caps" ] && \
    apt-get purge -y --auto-remove binutils && \
    [ ! -e /bin/warp-diag ] && [ ! -e /bin/warp-dex ] && \
    ! dpkg-query -W -f '${db:Status-Abbrev}\n' udev systemd tpm-udev 2>/dev/null | grep -q '^ii' && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /

RUN chmod +x /entrypoint.sh

EXPOSE 40000/tcp

# Plain HTTP: the probe only proves traffic leaves through WARP, and HTTPS would need the trust
# store to hold a Zero Trust org's inspection CA, which the distroless image cannot install.
HEALTHCHECK --interval=15s --timeout=10s --start-period=30s --retries=2 \
  CMD curl -fsS http://www.cloudflare.com/cdn-cgi/trace \
  -x socks5h://127.0.0.1:40000 >/dev/null || exit 1

ENTRYPOINT ["/entrypoint.sh"]

FROM debian AS distroless-rootfs
RUN apt-get update && \
    apt-get install -y --no-install-recommends busybox-static && \
    rm -rf /var/lib/apt/lists/*
COPY scripts/distroless-rootfs.sh /usr/local/bin/
RUN distroless-rootfs.sh /rootfs /bin/warp-svc /bin/warp-cli /usr/bin/socat /usr/bin/curl /bin/busybox && \
    for applet in sh grep sleep; do ln -s busybox "/rootfs/usr/bin/$applet"; done && \
    mkdir -p /rootfs/var/lib/cloudflare-warp && \
    chroot /rootfs /bin/sh -euc ' \
        ldso=$(echo /usr/lib/*-linux-gnu/ld-linux*.so.*); \
        for bin in warp-svc warp-cli socat curl; do \
            libs=$("$ldso" --list "/usr/bin/$bin"); \
            case $libs in *"not found"*) echo "$bin: $libs" >&2; exit 1 ;; esac; \
        done; \
        warp-cli --version; curl --version; socat -V; echo ok | grep -q ok; sleep 0' >/dev/null

# Same binaries, entrypoint and contract as the Debian image, on a base that carries only data
# files (CA bundle, tzdata, passwd): every library comes from the Debian stage above.
FROM ${DISTROLESS_IMAGE} AS distroless
COPY --from=distroless-rootfs /rootfs/ /
COPY --chmod=755 entrypoint.sh /
EXPOSE 40000/tcp
HEALTHCHECK --interval=15s --timeout=10s --start-period=30s --retries=2 \
  CMD curl -fsS http://www.cloudflare.com/cdn-cgi/trace \
  -x socks5h://127.0.0.1:40000 >/dev/null || exit 1
ENTRYPOINT ["/entrypoint.sh"]

# The last stage is what a build without --target produces.
FROM debian
