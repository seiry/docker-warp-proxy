# docker-warp-proxy

Docker image to run Cloudflare Warp in proxy mode, on Debian 13 (trixie). A new image is built
within about six hours of each new WARP client release, and for each release of this repo;
see [versions and automatic builds](#versions-and-automatic-builds).

The image installs `cloudflare-mesh`, Cloudflare's WARP client without the graphical interface
(2026.9 and later). Its `warp-svc` and `warp-cli` are the same binaries as in `cloudflare-warp`;
it leaves out the GTK/WebKit stack (about 570 MiB) that only the desktop tray app needs.
The build also strips the symbol tables from `warp-svc` and `warp-cli` (keeping the file
capabilities the package sets), skips `warp-diag` and `warp-dex` (support and DEX test tools the
proxy never runs, so `warp-diag` is not available in the container), and satisfies `tpm-udev`
with a stub, since its udev rules are for TPM devices a container does not have and it would pull
in udev and systemd.

[![docker-ci](https://github.com/seiry/docker-warp-proxy/actions/workflows/docker-ci.yml/badge.svg)](https://github.com/seiry/docker-warp-proxy/actions/workflows/docker-ci.yml)

## Usage

### docker hub image
```
docker run -d -p 40000:40000 --restart unless-stopped seiry/cloudflare-warp-proxy
```

### or github package image
```
docker run -d -p 40000:40000 --restart unless-stopped ghcr.io/seiry/cloudflare-warp-proxy
```

A **SOCKS5** proxy will be listening at port 40000 (this is WARP's proxy mode,
exposed via `socat`). The same port also accepts HTTP `CONNECT`, so you can point
either a `socks5h://` / `socks5://` or an `http://` client at it — see [test](#test).

### docker-compose

```yml
services:
  cloudflare-warp-proxy:
    image: seiry/cloudflare-warp-proxy
    # image: ghcr.io/seiry/cloudflare-warp-proxy
    network_mode: bridge
    ports:
      - 40000:40000
    restart: unless-stopped
    environment:
      # use your own wrap+ key or zero trust key.
      - LICENSE=
    # to enroll into a Zero Trust org, mount a full MDM config — see "managed deployment" below
    # volumes:
    #   - ./mdm.xml:/var/lib/cloudflare-warp/mdm.xml:ro
    logging:
      driver: json-file
      options:
        max-size: 1m

```

### distroless image

Every image also comes as `<tag>-distroless` (`latest-distroless`, `2026.9.3927.0-distroless`,
`pr-<n>-distroless`): the same `warp-svc`, `warp-cli`, entrypoint, port, health check and
environment on [distroless](https://github.com/GoogleContainerTools/distroless)
`static-debian13`, at about half the size. It has no package manager, no bash and no coreutils.
What it carries besides the base's CA bundle and time zones:

* `warp-svc`, `warp-cli`, `socat` and `curl` (for the health check), with every shared library
  of every Debian package they link against, taken from the Debian image's build, so both
  images run the same library versions;
* a static busybox with only `sh`, `grep` and `sleep`, which the entrypoint needs
  (`docker exec <container> busybox ls` for anything else);
* a `/var/lib/dpkg/status.d` entry for each of those packages, so image scanners such as Trivy
  see what is inside.

The proxy runs nothing else: traced through registration, connect, proxy traffic, restart and
`registration license`, `warp-svc` and `warp-cli` start no other program. In Zero Trust,
installing the organization's root certificate into the container's system trust store runs
`update-ca-certificates`, which this image does not have; that store is only used by programs
inside the container, not by clients of the proxy, and the health check (in both images) probes
over plain HTTP so it does not depend on it.

## managed deployment (Zero Trust)

To join a Cloudflare Zero Trust organization — e.g. to route through a China local-network
partner or third-party network partner — mount a full [MDM config](https://developers.cloudflare.com/cloudflare-one/team-and-resources/devices/cloudflare-one-client/deployment/mdm-deployment/parameters/)
at `/var/lib/cloudflare-warp/mdm.xml`. `warp-svc` reads it on startup and enrolls the device
using a **service token**. The same file pins the partner's endpoint overrides
(`override_warp_endpoint`, etc.) and puts the client into proxy mode.


### 1. create a service token with enrollment permission

- **Access controls → Service credentials → Service Tokens → Create Service Token** — copy the
  Client ID (ends in `.access`) and Client Secret (shown only once).
- **Team & Resources → Devices → Management → Device enrollment permissions → Manage → Policies
  → Create policy**, set **Action = `Service Auth`** (not `Allow` — `Allow` does not work for
  service tokens), Selector = your token, then add the policy to the enrollment permissions and
  **Save**.

  doc: https://developers.cloudflare.com/cloudflare-one/team-and-resources/devices/cloudflare-one-client/deployment/device-enrollment/#check-for-service-token

### 2. write `mdm.xml`

```xml
<dict>
    <!-- China / third-party network partner endpoints -->
    <key>override_api_endpoint</key>
    <string>1.1.1.1</string>
    <key>override_doh_endpoint</key>
    <string>1.1.1.1</string>
    <key>override_warp_endpoint</key>
    <string>1.1.1.1:443</string>

    <!-- Zero Trust enrollment via a service token -->
    <key>organization</key>
    <string>your-team-name</string>
    <key>auth_client_id</key>
    <string>xxxxxxxx.access</string>
    <key>auth_client_secret</key>
    <string>xxxxxxxxxxxxxxxx</string>

    <!-- proxy mode only supports MASQUE -->
    <key>warp_tunnel_protocol</key>
    <string>masque</string>

    <!-- run as a local SOCKS proxy on 40001 (socat forwards 40000 -> 40001) -->
    <key>service_mode</key>
    <string>proxy</string>
    <key>proxy_port</key>
    <integer>40001</integer>
    <key>onboarding</key>
    <false/>
</dict>
```

`service_mode`/`proxy_port` put the client into proxy mode locally. The Cloudflare One
Client gives precedence to local settings, so this overrides the org's device profile —
keep `proxy_port` at `40001` to match the `socat` forward (`40000 → 40001`) in the container.

### 3. run with the file mounted

```
docker run -d -p 40000:40000 --restart unless-stopped \
  -v ./mdm.xml:/var/lib/cloudflare-warp/mdm.xml:ro \
  seiry/cloudflare-warp-proxy
```

A service-token enrolled device shows up under **My Team → Devices** with email
`non_identity@<team-name>.cloudflareaccess.com`.

### 4. (optional) set proxy mode in the dashboard instead

Instead of `service_mode`/`proxy_port` in `mdm.xml` above, you can manage the mode centrally:
in **Settings → WARP Client → Device settings**, use a profile that targets this device (match
e.g. its `non_identity@…` email so you don't change other users) and set **Service mode = Proxy
mode, port `40001`**.


## test

```bash
curl https://www.cloudflare.com/cdn-cgi/trace -x socks5h://127.1:40000  # remote dns mode

# or

curl https://www.cloudflare.com/cdn-cgi/trace -x socks5://127.1:40000  # local dns mode

# or

curl https://www.cloudflare.com/cdn-cgi/trace -x http://127.1:40000  # http mode

```

```bash
...
sni=plaintext
warp=on
# 👆wrap on！
gateway=off
...
```


## versions and automatic builds

An image version is the WARP client version inside it, e.g. `2026.9.3927.0`
(Cloudflare's `year.month.build.patch`), so a tag tells which client you run. A rebuild of the
same client with changes of ours gets `.N` appended (`2026.9.3927.0.1`); a pre-release gets
`-beta<n>`. A release whose tag does not name the version it ships fails before anything is
pushed, and the build installs exactly that version. Releases before this scheme carry dates
(`2026.5.29`).

`warp-watch` checks Cloudflare's apt repo every six hours. When every architecture we build has a
`cloudflare-mesh` version that has no release here yet (neither `<version>` nor `<version>.N`),
it starts `docker-ci` on `main` with that version pinned. The image is tested (see below), pushed
as `latest` and `<version>`, attested, and only then released under the same name, so a failed
build is retried on the next check. Run `warp-watch` from the Actions tab to check now. To ship a
change of ours, publish a release named `<version>.N` for the version Cloudflare serves now
(`scripts/warp-upstream-version.sh` prints it).

## verifying an image

Release and per-PR images are built by this repo's `docker-ci` workflow and signed with its
identity through [artifact attestations](https://docs.github.com/en/actions/concepts/security/artifact-attestations)
(Sigstore, public transparency log). The attestation is stored next to the image on both
registries, so an image can be traced to the commit and run that built it:

```sh
gh attestation verify oci://ghcr.io/seiry/cloudflare-warp-proxy:latest -R seiry/docker-warp-proxy
gh attestation verify oci://docker.io/seiry/cloudflare-warp-proxy:latest -R seiry/docker-warp-proxy
```

## interface stability tests

Every pull request, push to `main` and release runs `test/e2e.sh` on amd64 and arm64, for both
the Debian and the distroless image, before anything is pushed. It starts the image with `docker-compose.yml` and with each file in
`test/fixtures/` (frozen copies of the compose files users have copied from this README, plus a
quoted `LICENSE='...'`), and checks that port 40000 serves SOCKS5 (`socks5h` and `socks5`) and
HTTP `CONNECT` with `warp=on`, both on first start and after a container restart. A change that
would break an existing user's config fails there. Add a fixture, never edit one, when a new
documented config appears.

A release tests the image it publishes: each runner pushes its build by digest, untagged, and
runs `test/e2e.sh` on that digest; tags are added only after every architecture and image passed. A failed
run leaves an untagged digest and moves no tag. `latest` and `beta` move only on a published
release or an automatic `cloudflare-warp` build from `main` (see [versions and automatic builds](#versions-and-automatic-builds));
a manual PR run publishes `pr-<n>` only.

```sh
docker build -t cloudflare-warp-proxy:e2e . && test/e2e.sh cloudflare-warp-proxy:e2e
docker build --target distroless -t cloudflare-warp-proxy:e2e-distroless . && test/e2e.sh cloudflare-warp-proxy:e2e-distroless
```

## performance

Every release is measured against the release before it, on amd64 and arm64 (`perf` workflow;
a release this repo's workflow creates dispatches it). Three runners per architecture each
measure one pair: `test/perf/run.sh` starts both images on that runner, one after the other, and
reads the container's own cgroup: memory when idle, at peak and after load, CPU when idle, at
startup, per 100 MB downloaded and per request through the proxy, and the size of the root
filesystem. Pairing keeps differences between runners out of the change. `test/perf/compare.py`
writes the median of the per-pair changes to the job summary and to the release notes, and fails
the run when a gated metric grows past both its relative and its absolute limit. The image is published
either way. Pull requests that touch the `Dockerfile`, `entrypoint.sh` or the perf scripts run
the same comparison against the latest release and post the report as a comment on the pull
request, updated in place on each push.

```sh
test/perf/run.sh ghcr.io/seiry/cloudflare-warp-proxy:<old> <new-image> perf-out
python3 test/perf/compare.py perf-out
```

## notes

* new version of cloudflare warp (rust version), now only allow using `MASQUE` protocol in proxy mode. With this error message if you try to use `WireGuard` 
  > `Connection error error=InvalidKey("Proxy mode only supports MASQUE")`

  per Cloudflare's [Set up local proxy mode](https://developers.cloudflare.com/cloudflare-one/team-and-resources/devices/cloudflare-one-client/configure/modes/#set-up-local-proxy-mode) docs:
  > Ensure the Device tunnel protocol is set to MASQUE.
