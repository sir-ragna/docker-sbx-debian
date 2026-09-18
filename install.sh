#!/usr/bin/env bash
#
# Install Docker Sandboxes (sbx) on Debian.
#
# Docker publishes docker-sbx for Ubuntu only; the Debian repository at
# download.docker.com carries no such package. This installs the distribution
# agnostic release tarball instead, working around two Debian specifics:
#
#   1. /usr/sbin is not on a non-root PATH here (/etc/profile gives the sbin
#      directories to root only), so mkfs.ext4 is invisible to sbx and to
#      upstream's own installer, which hard-fails without it.
#   2. The bundled AppArmor profile hardcodes the .deb path
#      /usr/libexec/containerd-shim-nerdbox-v1, which does not match a
#      $PREFIX installation.
#
# Run as your normal user; the script calls sudo only where root is needed.

set -euo pipefail

# shellcheck source=check.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/check.sh"

CHECK_ONLY=0
RECORD_CHECKSUM=0
VERIFY=1
KVM_GROUP=1

usage() {
	cat <<EOF
Usage: ./install.sh [options]

Installs Docker Sandboxes (sbx) using the pin from sbx.conf. Configuration
resolves as: sbx.conf < environment < flags.

Options:
  --version X.Y.Z|latest  version to install (default: SBX_VERSION in sbx.conf)
  --prefix DIR            installation prefix (default: PREFIX in sbx.conf)
  --check-only            run the prerequisite checks and exit, changing nothing
  --record-checksum       download the configured version, append its sha256 to
                          checksums.txt, and exit — use this when bumping the pin
  --no-verify             skip checksum verification (needed for "latest")
  --skip-kvm-group        do not offer to add $USER to the kvm group
  --systemd               also install and enable the optional systemd user unit
                          that runs the sandboxd daemon (default: SYSTEMD_UNIT in
                          sbx.conf, which ships as "no")
  --no-systemd            do not install the systemd user unit
  -h, --help              show this help

Examples:
  ./install.sh                                  # install the pinned version
  ./install.sh --systemd                        # ... and run the daemon via systemd
  ./install.sh --version 0.43.0 --no-verify     # one-off, unpinned
  SBX_VERSION=0.43.0 ./install.sh --record-checksum && ./install.sh
EOF
}

load_config

while [ $# -gt 0 ]; do
	case "$1" in
		--version) [ $# -ge 2 ] || die "--version needs an argument"; SBX_VERSION="$2"; shift 2 ;;
		--version=*) SBX_VERSION="${1#*=}"; shift ;;
		--prefix) [ $# -ge 2 ] || die "--prefix needs an argument"; PREFIX="$2"; shift 2 ;;
		--prefix=*) PREFIX="${1#*=}"; shift ;;
		--check-only) CHECK_ONLY=1; shift ;;
		--record-checksum) RECORD_CHECKSUM=1; shift ;;
		--no-verify) VERIFY=0; shift ;;
		--skip-kvm-group) KVM_GROUP=0; shift ;;
		--systemd) SYSTEMD_UNIT=yes; shift ;;
		--no-systemd) SYSTEMD_UNIT=no; shift ;;
		-h|--help) usage; exit 0 ;;
		*) die "unknown option: $1 (try --help)" ;;
	esac
done

ARCH="$(detect_arch)"

# "latest" is resolved once, here, so everything downstream sees a real version.
resolve_latest() {
	local tag
	tag="$(curl -fsSL "https://api.github.com/repos/${SBX_REPO}/releases/latest" \
		| sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\{0,1\}\([^"]*\)".*/\1/p' \
		| head -1)"
	[ -n "$tag" ] || die "could not resolve the latest release of ${SBX_REPO}"
	printf '%s\n' "$tag"
}

if [ "$SBX_VERSION" = "latest" ]; then
	info "Resolving the latest release of ${SBX_REPO} ..."
	SBX_VERSION="$(resolve_latest)"
	info "  latest is v${SBX_VERSION}"
fi

SYSTEMD_UNIT_TEMPLATE="systemd/sbx-daemon.service.in"
TARBALL="DockerSandboxes-linux-${ARCH}.tar.gz"
URL="https://github.com/${SBX_REPO}/releases/download/v${SBX_VERSION}/${TARBALL}"
ARCHIVE="${DIST_DIR}/sbx-${SBX_VERSION}-${ARCH}.tar.gz"
SRC_DIR="${DIST_DIR}/docker-sbx-${SBX_VERSION}-${ARCH}"

# Look up the pinned sha256 for this version/arch. Empty when unpinned.
pinned_checksum() {
	awk -v v="$SBX_VERSION" -v a="$ARCH" \
		'$1 !~ /^#/ && $1 == v && $2 == a { print $3; exit }' "$REPO_DIR/checksums.txt" 2>/dev/null || true
}

download() {
	mkdir -p "$DIST_DIR"
	local want="$1"
	if [ -f "$ARCHIVE" ]; then
		if [ -z "$want" ]; then
			info "Using cached $ARCHIVE (unverified)"
			return 0
		fi
		if [ "$(sha256sum "$ARCHIVE" | cut -d' ' -f1)" = "$want" ]; then
			info "Using cached $ARCHIVE (checksum matches)"
			return 0
		fi
		warn "cached $ARCHIVE has the wrong checksum, re-downloading"
		rm -f "$ARCHIVE"
	fi
	info "Downloading ${URL} ..."
	curl -fL --progress-bar -o "${ARCHIVE}.part" "$URL" \
		|| die "download failed — does v${SBX_VERSION} publish ${TARBALL}?"
	mv "${ARCHIVE}.part" "$ARCHIVE"
}

# ------------------------------------------------------------------ main ---

step "Checking prerequisites"
if ! run_checks; then
	die "prerequisites not met, see the failures above"
fi

if [ "$CHECK_ONLY" -eq 1 ] && [ "$RECORD_CHECKSUM" -eq 0 ]; then
	# Report the pin situation too, since --check-only is also a dry run of it.
	if [ -n "$(pinned_checksum)" ]; then
		info ""
		ok "checksums.txt pins ${SBX_VERSION}/${ARCH}"
	elif [ "$VERIFY" -eq 1 ]; then
		info ""
		die "no checksums.txt row for ${SBX_VERSION} ${ARCH} — add one, run --record-checksum, or pass --no-verify"
	fi
	exit 0
fi

WANT="$(pinned_checksum)"

if [ "$RECORD_CHECKSUM" -eq 1 ]; then
	step "Recording checksum for v${SBX_VERSION} (${ARCH})"
	download ""
	SUM="$(sha256sum "$ARCHIVE" | cut -d' ' -f1)"
	if [ -n "$WANT" ]; then
		if [ "$WANT" = "$SUM" ]; then
			ok "checksums.txt already pins this exact archive"
		else
			die "checksums.txt pins ${WANT} for ${SBX_VERSION} ${ARCH}, but the download is ${SUM} — investigate before changing the pin"
		fi
	else
		printf '%s\t%s\t%s\n' "$SBX_VERSION" "$ARCH" "$SUM" >>"$REPO_DIR/checksums.txt"
		ok "appended to checksums.txt: ${SBX_VERSION} ${ARCH} ${SUM}"
	fi
	info ""
	info "Now run ./install.sh to install it."
	exit 0
fi

if [ "$VERIFY" -eq 1 ] && [ -z "$WANT" ]; then
	die "no checksums.txt row for ${SBX_VERSION} ${ARCH} — add one, run --record-checksum, or pass --no-verify"
fi

step "Fetching Docker Sandboxes v${SBX_VERSION} (${ARCH})"
download "$WANT"

if [ "$VERIFY" -eq 1 ]; then
	GOT="$(sha256sum "$ARCHIVE" | cut -d' ' -f1)"
	[ "$GOT" = "$WANT" ] || die "checksum mismatch: expected ${WANT}, got ${GOT}"
	ok "sha256 verified"
else
	warn "checksum verification skipped"
fi

step "Extracting"
rm -rf "$SRC_DIR"
mkdir -p "$SRC_DIR"
# The archive holds a single docker-sbx/ directory; strip it.
tar -xzf "$ARCHIVE" -C "$SRC_DIR" --strip-components=1
[ -x "$SRC_DIR/install.sh" ] || die "$ARCHIVE does not contain the expected install.sh"
ok "unpacked into $SRC_DIR"

step "Patching the AppArmor profile for PREFIX=${PREFIX}"
if [ -f "$SRC_DIR/apparmor-profile" ]; then
	# Upstream ships the .deb path. Left unpatched, the installed profile would
	# point at a binary that does not exist under our prefix.
	sed -i "s|/usr/libexec/containerd-shim-nerdbox-v1|${PREFIX}/libexec/containerd-shim-nerdbox-v1|" \
		"$SRC_DIR/apparmor-profile"
	ok "profile now refers to ${PREFIX}/libexec/containerd-shim-nerdbox-v1"
else
	info "  this release ships no AppArmor profile, nothing to patch"
fi

step "Making mkfs.ext4 reachable"
if command -v mkfs.ext4 >/dev/null 2>&1; then
	ok "already on PATH ($(command -v mkfs.ext4))"
elif [ -L "${PREFIX}/bin/mkfs.ext4" ]; then
	ok "symlink ${PREFIX}/bin/mkfs.ext4 already present"
elif [ -x /usr/sbin/mke2fs ]; then
	# mke2fs dispatches on argv[0], so a symlink named mkfs.ext4 behaves exactly
	# like /usr/sbin/mkfs.ext4 — itself such a symlink. Narrower than putting
	# all of /usr/sbin on the PATH, and it fixes both upstream's installer
	# check and sbx's own runtime lookup.
	sudo mkdir -p "${PREFIX}/bin"
	sudo ln -s /usr/sbin/mke2fs "${PREFIX}/bin/mkfs.ext4"
	ok "linked ${PREFIX}/bin/mkfs.ext4 → /usr/sbin/mke2fs"
else
	die "neither mkfs.ext4 nor /usr/sbin/mke2fs found — install e2fsprogs"
fi

step "Running the bundled installer with PREFIX=${PREFIX}"
# Delegate file placement to upstream so layout changes between releases keep
# working: 0.43.0 already replaced the initrd with a rootfs.erofs and added a
# GPU shim, and its installer handles that, ours would not.
sudo env PREFIX="$PREFIX" "$SRC_DIR/install.sh"

command -v sbx >/dev/null 2>&1 || warn "${PREFIX}/bin is not on your PATH — add it to use sbx"

step "KVM group"
if [ "$KVM_GROUP" -eq 0 ]; then
	info "  skipped (--skip-kvm-group)"
elif in_group kvm; then
	ok "$USER is already in the kvm group"
else
	sudo usermod -aG kvm "$USER"
	ok "added $USER to the kvm group"
	warn "log out and back in, or run 'newgrp kvm', for it to take effect"
fi

step "systemd user unit (optional)"
case "$SYSTEMD_UNIT" in
	yes|true|1)
		[ -f "$REPO_DIR/$SYSTEMD_UNIT_TEMPLATE" ] || die "missing $SYSTEMD_UNIT_TEMPLATE"
		command -v systemctl >/dev/null 2>&1 || die "systemctl not found, cannot install a systemd unit"
		systemctl --user show-environment >/dev/null 2>&1 \
			|| die "no systemd user session (is this a login session? try 'loginctl enable-linger $USER')"

		mkdir -p "$(dirname "$SYSTEMD_UNIT_PATH")"
		sed "s|@SBX_BIN@|${PREFIX}/bin/sbx|g" "$REPO_DIR/$SYSTEMD_UNIT_TEMPLATE" >"$SYSTEMD_UNIT_PATH"
		ok "wrote $SYSTEMD_UNIT_PATH"

		systemctl --user daemon-reload
		# A daemon already started by hand holds the socket; let systemd own it.
		systemctl --user enable --now "$SYSTEMD_UNIT_NAME"
		ok "enabled and started $SYSTEMD_UNIT_NAME"
		info ""
		info "  systemctl --user status sbx-daemon      state"
		info "  journalctl --user -u sbx-daemon -f      logs"
		info "  sudo loginctl enable-linger $USER       keep it running while logged out"
		;;
	*)
		info "  skipped — the sandboxd daemon is not managed by systemd"
		info "  start it yourself with 'sbx daemon start' (it runs in the foreground),"
		info "  or re-run: ./install.sh --systemd"
		;;
esac

step "Done"
"${PREFIX}/bin/sbx" version || true
cat <<EOF

Next steps:

  sbx diagnose     check the installation
  sbx login        sign in to Docker
  sbx create       start a sandbox

To remove everything again: ./uninstall.sh
EOF
