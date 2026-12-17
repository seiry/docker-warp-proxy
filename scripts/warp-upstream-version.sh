#!/usr/bin/env bash
# Prints version=<newest WARP client> when every architecture we build has it, else version=
# (Cloudflare can be midway through publishing). Reads the suite and package from the Dockerfile.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
REPO=https://pkg.cloudflareclient.com
ARCHES=(amd64 arm64)

suite=$(sed -n 's/^ARG DEBIAN_RELEASE=//p' "$ROOT/Dockerfile")
[[ -n $suite ]] || { echo "no ARG DEBIAN_RELEASE=<suite> in Dockerfile" >&2; exit 1; }
package=$(sed -n 's/^ARG WARP_PACKAGE=//p' "$ROOT/Dockerfile")
[[ -n $package ]] || { echo "no ARG WARP_PACKAGE=<package> in Dockerfile" >&2; exit 1; }

newest() {
	curl -fsS --retry 3 "$REPO/dists/$suite/main/binary-$1/Packages" |
		awk -v package="$package" '/^Package: /{p=$2} /^Version: /{if (p == package) print $2}' |
		sort -V | tail -n1
}

versions=()
for arch in "${ARCHES[@]}"; do
	v=$(newest "$arch")
	[[ -n $v ]] || { echo "no $package in $suite/$arch" >&2; exit 1; }
	echo "$suite/$arch: $v" >&2
	versions+=("$v")
done

if [[ $(printf '%s\n' "${versions[@]}" | sort -u | wc -l) -eq 1 ]]; then
	echo "version=${versions[0]}"
else
	echo "version="
fi
