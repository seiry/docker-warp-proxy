#!/usr/bin/env bash
# Measures the container's own cgroup (CPU and memory) for two images on this host, one pair per round,
# alternating which goes first. Usage: test/perf/run.sh <baseline> <candidate> <out-dir>
set -euo pipefail

BASELINE=${1:?usage: test/perf/run.sh <baseline-image> <candidate-image> <out-dir>}
CANDIDATE=${2:?usage: test/perf/run.sh <baseline-image> <candidate-image> <out-dir>}
OUT=${3:?usage: test/perf/run.sh <baseline-image> <candidate-image> <out-dir>}

ROUNDS=${ROUNDS:-3}
FIRST_ROUND=${FIRST_ROUND:-1}
READY_TIMEOUT=${READY_TIMEOUT:-180}
SETTLE_SECONDS=${SETTLE_SECONDS:-15}
IDLE_SECONDS=${IDLE_SECONDS:-60}
BULK_URL=${BULK_URL:-https://deb.debian.org/debian/dists/trixie/main/Contents-all.gz}
BULK_COUNT=${BULK_COUNT:-2}
REQUESTS=${REQUESTS:-200}
CONCURRENCY=${CONCURRENCY:-20}
COOLDOWN_SECONDS=${COOLDOWN_SECONDS:-30}
PORT=${PORT:-40000}

PROXY=socks5h://127.0.0.1:$PORT
TRACE_URL=https://www.cloudflare.com/cdn-cgi/trace
NAME=warp-perf

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

fail() {
	echo "FAIL $*" >&2
	docker logs --tail 50 "$NAME" >&2 || true
	exit 1
}

now() { python3 -c 'import time; print(f"{time.time():.3f}")'; }
since() { python3 -c "import sys, time; print(f'{time.time() - float(sys.argv[1]):.3f}')" "$1"; }
cgroup() { docker exec "$NAME" cat "/sys/fs/cgroup/$1"; }
cpu_usec() { cgroup cpu.stat | awk '$1 == "usage_usec" { print $2 }'; }
anon_bytes() { cgroup memory.stat | awk '$1 == "anon" { print $2 }'; }

warp_on() {
	grep -qx 'warp=on' <<<"$(curl -fsS --max-time 10 -x "$PROXY" "$TRACE_URL" 2>/dev/null)"
}

wait_ready() {
	local deadline=$((SECONDS + READY_TIMEOUT))
	until warp_on; do
		((SECONDS < deadline)) || fail "$1: proxy not ready after ${READY_TIMEOUT}s"
		sleep 1
	done
}

bulk_download() {
	local bytes=0 got i
	for ((i = 0; i < BULK_COUNT; i++)); do
		got=$(curl -fsS -o /dev/null --max-time 120 --retry 3 --retry-delay 10 -w '%{size_download}' -x "$PROXY" "$BULK_URL") ||
			fail "bulk download through the proxy failed"
		bytes=$((bytes + got))
	done
	echo "$bytes"
}

concurrent_requests() {
	seq "$REQUESTS" |
		xargs -P "$CONCURRENCY" -I{} sh -c 'curl -fsS -o /dev/null --max-time 20 -x "$0" "$1" || echo failed' "$PROXY" "$TRACE_URL" |
		grep -c failed || true
}

measure() {
	local label=$1 image=$2 round=$3 t0 c0 c1 cpu_ready startup_s idle_s idle_anon idle_current
	local bulk_bytes bulk_s bulk_cpu conc_failures conc_s conc_cpu peak load_anon after_anon warp_version rootfs_kib

	cleanup
	echo "---- round $round: $label ($image)"
	t0=$(now)
	docker run -d --name "$NAME" -p "$PORT:40000" "$image" >/dev/null
	wait_ready "$label"
	startup_s=$(since "$t0")
	cpu_ready=$(cpu_usec)

	sleep "$SETTLE_SECONDS"
	c0=$(cpu_usec) t0=$(now)
	sleep "$IDLE_SECONDS"
	c1=$(cpu_usec) idle_s=$(since "$t0")
	local idle_cpu=$((c1 - c0))
	idle_anon=$(anon_bytes) idle_current=$(cgroup memory.current)

	c0=$(cpu_usec) t0=$(now)
	bulk_bytes=$(bulk_download)
	bulk_s=$(since "$t0") bulk_cpu=$(($(cpu_usec) - c0))

	c0=$(cpu_usec) t0=$(now)
	conc_failures=$(concurrent_requests)
	conc_s=$(since "$t0") conc_cpu=$(($(cpu_usec) - c0))

	peak=$(cgroup memory.peak) load_anon=$(anon_bytes)
	sleep "$COOLDOWN_SECONDS"
	after_anon=$(anon_bytes)

	warp_version=$(docker exec "$NAME" warp-cli --version | awk 'NR == 1 { print $2 }')
	rootfs_kib=$(docker exec "$NAME" du -sxk / | awk '{ print $1 }')

	jq -n \
		--arg label "$label" --arg image "$image" --arg warp_version "$warp_version" \
		--argjson round "$round" --argjson rootfs_kib "$rootfs_kib" \
		--argjson startup_s "$startup_s" --argjson startup_cpu_usec "$cpu_ready" \
		--argjson idle_s "$idle_s" --argjson idle_cpu_usec "$idle_cpu" \
		--argjson idle_anon_bytes "$idle_anon" --argjson idle_current_bytes "$idle_current" \
		--argjson bulk_bytes "$bulk_bytes" --argjson bulk_s "$bulk_s" --argjson bulk_cpu_usec "$bulk_cpu" \
		--argjson requests "$REQUESTS" --argjson concurrency "$CONCURRENCY" \
		--argjson conc_failures "$conc_failures" --argjson conc_s "$conc_s" --argjson conc_cpu_usec "$conc_cpu" \
		--argjson peak_bytes "$peak" --argjson load_anon_bytes "$load_anon" --argjson after_anon_bytes "$after_anon" \
		'$ARGS.named' >"$OUT/$label-$round.json"
	echo "ok   startup ${startup_s}s, idle anon $((idle_anon / 1048576)) MiB, peak $((peak / 1048576)) MiB, $conc_failures failed requests"
}

mkdir -p "$OUT"
docker pull -q "$BASELINE" >/dev/null 2>&1 || docker image inspect "$BASELINE" >/dev/null || fail "no image $BASELINE"
docker pull -q "$CANDIDATE" >/dev/null 2>&1 || docker image inspect "$CANDIDATE" >/dev/null || fail "no image $CANDIDATE"

for ((round = FIRST_ROUND; round < FIRST_ROUND + ROUNDS; round++)); do
	if ((round % 2)); then
		measure baseline "$BASELINE" "$round"
		measure candidate "$CANDIDATE" "$round"
	else
		measure candidate "$CANDIDATE" "$round"
		measure baseline "$BASELINE" "$round"
	fi
done
