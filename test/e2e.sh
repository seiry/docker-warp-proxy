#!/usr/bin/env bash
# Runs an image against every compose file users may have copied from this repo and checks
# that the proxy contract still holds. Usage: test/e2e.sh <image>
set -euo pipefail

IMAGE=${1:?usage: test/e2e.sh <image>}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PROXY=127.0.0.1:40000
READY_TIMEOUT=${READY_TIMEOUT:-180}
HEALTHY_TIMEOUT=45
SERVICE=cloudflare-warp-proxy
HEALTHCHECK='CMD-SHELL curl -fsS http://www.cloudflare.com/cdn-cgi/trace -x socks5h://127.0.0.1:40000 >/dev/null || exit 1'
export E2E_IMAGE=$IMAGE

COMPOSE_FILES=("$ROOT/docker-compose.yml" "$ROOT"/test/fixtures/*.yml)
compose=()

cleanup() {
	local status=$?
	((${#compose[@]})) || exit "$status"
	((status == 0)) || "${compose[@]}" logs --no-color
	"${compose[@]}" down -v >/dev/null 2>&1 || true
	exit "$status"
}
trap cleanup EXIT

fail() {
	echo "FAIL $*" >&2
	exit 1
}

trace() {
	curl -fsS --max-time 20 -x "$1" https://www.cloudflare.com/cdn-cgi/trace
}

expect_warp_on() {
	local proxy=$1 out
	out=$(trace "$proxy") || fail "$proxy: request through the proxy failed"
	grep -qx 'warp=on' <<<"$out" || fail "$proxy: traffic does not leave through WARP"$'\n'"$out"
	echo "ok   $proxy"
}

wait_ready() {
	local deadline=$((SECONDS + READY_TIMEOUT))
	until grep -qx 'warp=on' <<<"$(trace "socks5h://$PROXY" 2>/dev/null)"; do
		((SECONDS < deadline)) || return 1
		sleep 3
	done
}

expect_healthy() {
	local container health deadline=$((SECONDS + HEALTHY_TIMEOUT))
	container=$("${compose[@]}" ps -q "$SERVICE")
	# Docker reports unhealthy until a probe passes again, and a slow registration (Cloudflare answers
	# 429 to repeated sign-ups from one IP) fails probes before WARP connects; the proxy answers by now.
	until health=$(docker inspect -f '{{.State.Health.Status}}' "$container") && [[ $health == healthy ]]; do
		((SECONDS < deadline)) ||
			fail "container not healthy ${HEALTHY_TIMEOUT}s after the proxy answered (status: $health): $(docker inspect -f '{{json .State.Health.Log}}' "$container")"
		sleep 3
	done
	echo "ok   container reports healthy"
}

check_proxy_modes() {
	expect_warp_on "socks5h://$PROXY"
	expect_warp_on "socks5://$PROXY"
	expect_warp_on "http://$PROXY"
}

check_image_contract() {
	local ports entrypoint healthcheck
	ports=$(docker image inspect -f '{{json .Config.ExposedPorts}}' "$IMAGE")
	entrypoint=$(docker image inspect -f '{{json .Config.Entrypoint}}' "$IMAGE")
	healthcheck=$(docker image inspect -f '{{if .Config.Healthcheck}}{{join .Config.Healthcheck.Test " "}}{{end}}' "$IMAGE" | tr -s ' ')
	grep -q '"40000/tcp"' <<<"$ports" || fail "image no longer exposes 40000/tcp: $ports"
	[[ $entrypoint == '["/entrypoint.sh"]' ]] || fail "image entrypoint changed: $entrypoint"
	[[ $healthcheck == "$HEALTHCHECK" ]] ||
		fail "image healthcheck changed: $healthcheck"$'\n'"Every image variant (Dockerfile targets) must keep $HEALTHCHECK: it depends on nothing inside the image but curl, so the variants report health alike."
	echo "ok   image exposes 40000/tcp, entrypoint /entrypoint.sh, the shared healthcheck"
}

run_compose_file() {
	local file=$1
	compose=(docker compose -p "warp-e2e" -f "$file" -f "$ROOT/test/image.override.yml")

	echo "---- ${file#"$ROOT"/}"
	grep -qx "$SERVICE" <<<"$(docker compose -f "$file" config --services)" || fail "$file has no service $SERVICE"
	"${compose[@]}" up -d

	wait_ready || fail "proxy not ready after ${READY_TIMEOUT}s"
	check_proxy_modes
	expect_healthy

	"${compose[@]}" restart
	wait_ready || fail "proxy not ready after a restart (${READY_TIMEOUT}s)"
	echo "ok   proxy is back after a restart"
	check_proxy_modes
	expect_healthy

	"${compose[@]}" down -v
	compose=()
}

check_image_contract
for file in "${COMPOSE_FILES[@]}"; do
	run_compose_file "$file"
done
echo "all ${#COMPOSE_FILES[@]} compose files passed"
