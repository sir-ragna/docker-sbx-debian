#!/usr/bin/env bash
#
# Remove a Docker Sandboxes (sbx) installation made by ./install.sh.
#
# Every step tolerates an already-absent target, so this is safe to re-run.

set -euo pipefail

# shellcheck source=check.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/check.sh"

PURGE=0
ASSUME_YES=0

usage() {
	cat <<EOF
Usage: ./uninstall.sh [options]

Removes sbx from the prefix configured in sbx.conf.

Options:
  --prefix DIR   prefix to remove from (default: PREFIX in sbx.conf)
  --purge        also delete sbx user state (~/.docker/sbx, ~/.local/share/sbx)
  -y, --yes      do not ask for confirmation
  -h, --help     show this help

The optional systemd user unit is disabled and removed if present.

Group membership is left alone. To drop it:  sudo gpasswd -d \$USER kvm
EOF
}

load_config

while [ $# -gt 0 ]; do
	case "$1" in
		--prefix) [ $# -ge 2 ] || die "--prefix needs an argument"; PREFIX="$2"; shift 2 ;;
		--prefix=*) PREFIX="${1#*=}"; shift ;;
		--purge) PURGE=1; shift ;;
		-y|--yes) ASSUME_YES=1; shift ;;
		-h|--help) usage; exit 0 ;;
		*) die "unknown option: $1 (try --help)" ;;
	esac
done

step "Removing Docker Sandboxes from ${PREFIX}"

if [ "$ASSUME_YES" -eq 0 ]; then
	read -r -p "Remove sbx from ${PREFIX}? [y/N] " reply
	case "$reply" in y|Y|yes|YES) ;; *) info "Aborted."; exit 0 ;; esac
fi

# Stop the daemon before removing its binary. The systemd unit is optional, so
# this is a no-op when it was never installed.
if [ -f "$SYSTEMD_UNIT_PATH" ]; then
	systemctl --user disable --now "$SYSTEMD_UNIT_NAME" 2>/dev/null || true
	rm -f "$SYSTEMD_UNIT_PATH"
	systemctl --user daemon-reload 2>/dev/null || true
	ok "removed $SYSTEMD_UNIT_PATH"
fi

# Running sandboxes hold microVMs and mounts; let sbx tear them down itself
# while the binary is still there.
if [ -x "${PREFIX}/bin/sbx" ]; then
	if [ "$ASSUME_YES" -eq 1 ]; then
		reply=y
	else
		read -r -p "Run 'sbx reset' first to stop and delete all sandboxes? [Y/n] " reply
	fi
	case "$reply" in
		n|N|no|NO) warn "skipping sbx reset — stale sandbox state may be left behind" ;;
		*) "${PREFIX}/bin/sbx" reset || warn "sbx reset failed, continuing" ;;
	esac
fi

remove() {
	if [ -e "$1" ] || [ -L "$1" ]; then
		sudo rm -rf "$1"
		ok "removed $1"
	fi
}

remove "${PREFIX}/bin/sbx"
remove "${PREFIX}/libexec/containerd-shim-nerdbox-v1"
remove "${PREFIX}/libexec/containerd-shim-nerdbox-gpu-v1"
remove "${PREFIX}/libexec/mkfs.erofs"
remove "${PREFIX}/libexec/lib/libsailor.so"
for f in "${PREFIX}"/libexec/nerdbox-*; do
	[ -e "$f" ] && remove "$f"
done

# Only reclaim the symlink we created; never touch a real binary there.
if [ -L "${PREFIX}/bin/mkfs.ext4" ] && [ "$(readlink "${PREFIX}/bin/mkfs.ext4")" = "/usr/sbin/mke2fs" ]; then
	remove "${PREFIX}/bin/mkfs.ext4"
else
	[ -e "${PREFIX}/bin/mkfs.ext4" ] && warn "leaving ${PREFIX}/bin/mkfs.ext4 alone, install.sh did not create it"
fi

if [ -f /etc/apparmor.d/docker-sbx-nerdbox-shim ]; then
	if command -v /usr/sbin/apparmor_parser >/dev/null 2>&1; then
		sudo /usr/sbin/apparmor_parser -R /etc/apparmor.d/docker-sbx-nerdbox-shim 2>/dev/null || true
	fi
	remove /etc/apparmor.d/docker-sbx-nerdbox-shim
fi

if [ "$PURGE" -eq 1 ]; then
	step "Purging user state"
	rm -rf "$HOME/.docker/sbx" && ok "removed ~/.docker/sbx"
	rm -rf "$HOME/.local/share/sbx" && ok "removed ~/.local/share/sbx"
else
	info ""
	info "User state under ~/.docker/sbx was kept. Use --purge to delete it."
fi

if in_group kvm; then
	info "You are still in the kvm group. To drop it: sudo gpasswd -d $USER kvm"
fi

step "Done"
if command -v sbx >/dev/null 2>&1; then
	warn "an sbx binary is still on your PATH at $(command -v sbx)"
else
	ok "sbx is gone"
fi
