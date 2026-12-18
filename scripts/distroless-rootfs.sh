#!/bin/bash
# Usage: distroless-rootfs.sh <out-dir> <binary>...
# Copies the binaries into <out-dir> with every shared library of every Debian package their
# ldd closure touches, and records those packages in var/lib/dpkg/status.d for image scanners.
set -euo pipefail

out=$1
mkdir -p "$out"
shift

canonical() {
	printf '%s/%s\n' "$(readlink -f "$(dirname "$1")")" "$(basename "$1")"
}

owner() {
	local path=$1 alias
	case $path in
		/usr/*) alias=${path#/usr} ;;
		*) alias=/usr$path ;;
	esac
	{ dpkg-query -S "$path" 2>/dev/null || dpkg-query -S "$alias"; } | head -n1 | cut -d: -f1
}

copy() {
	local dest
	dest=$out$(canonical "$1")
	mkdir -p "$(dirname "$dest")"
	cp -a "$1" "$dest"
}

for top in /bin /sbin /lib /lib32 /lib64 /libx32; do
	if [ -L "$top" ]; then
		ln -s "$(readlink "$top")" "$out$top"
	fi
done

declare -A packages=()
for name in "$@"; do
	bin=$(readlink -f "$name")
	copy "$bin"
	if [ -L "$name" ]; then copy "$name"; fi
	packages[$(owner "$bin")]=1
	ldd_out=$(ldd "$bin" 2>&1) || ldd_out=
	if grep -q 'not found' <<<"$ldd_out"; then
		echo "$bin: unresolved libraries:" >&2
		grep 'not found' <<<"$ldd_out" >&2
		exit 1
	fi
	while read -r lib; do
		packages[$(owner "$(canonical "$lib")")]=1
	done < <(awk '$2 == "=>" && $3 ~ /^\// { print $3 } $1 ~ /^\// { print $1 }' <<<"$ldd_out")
done

mkdir -p "$out/var/lib/dpkg/status.d"
for pkg in "${!packages[@]}"; do
	dpkg-query -s "$pkg" >"$out/var/lib/dpkg/status.d/$pkg"
	# glibc's gconv modules convert legacy charsets for iconv(3), which nothing here calls.
	dpkg-query -L "$pkg" | awk '/\/lib[^\/]*\/.+\.so[.0-9]*$/ && !/\/gconv\//' |
		while read -r file; do
			if [ -f "$file" ] || [ -L "$file" ]; then copy "$file"; fi
		done
done
