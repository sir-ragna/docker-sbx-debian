#!/usr/bin/env bash
#
# Prerequisite check for Docker Sandboxes (sbx) on Debian.
#
# Run standalone to see whether this host can run sbx:
#
#   ./check.sh
#
# install.sh and uninstall.sh source this file for its configuration loading,
# logging and host detection helpers.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------- logging ---

if [ -t 1 ]; then
	C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
	C_BOLD=$'\033[1m'; C_OFF=$'\033[0m'
else
	C_RED=""; C_GREEN=""; C_YELLOW=""; C_BOLD=""; C_OFF=""
fi

ok()    { printf '  %s✓%s %s\n'  "$C_GREEN"  "$C_OFF" "$*"; }
warn()  { printf '  %s!%s %s\n'  "$C_YELLOW" "$C_OFF" "$*"; }
fail()  { printf '  %s✗%s %s\n'  "$C_RED"    "$C_OFF" "$*"; CHECK_FAILURES=$((CHECK_FAILURES + 1)); }
info()  { printf '%s\n' "$*"; }
step()  { printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_OFF"; }
die()   { printf '%serror:%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }

# ------------------------------------------------------------ config load ---

# Load sbx.conf, then let pre-existing environment variables win over it.
# Flags, parsed by the calling script, win over both.
load_config() {
	local env_version="${SBX_VERSION:-}"
	local env_prefix="${PREFIX:-}"
	local env_dist="${DIST_DIR:-}"
	local env_repo="${SBX_REPO:-}"
	local env_systemd="${SYSTEMD_UNIT:-}"

	# shellcheck source=sbx.conf
	[ -f "$REPO_DIR/sbx.conf" ] && . "$REPO_DIR/sbx.conf"

	[ -n "$env_version" ] && SBX_VERSION="$env_version"
	[ -n "$env_prefix" ]  && PREFIX="$env_prefix"
	[ -n "$env_dist" ]    && DIST_DIR="$env_dist"
	[ -n "$env_repo" ]    && SBX_REPO="$env_repo"
	[ -n "$env_systemd" ] && SYSTEMD_UNIT="$env_systemd"

	SBX_VERSION="${SBX_VERSION:-latest}"
	PREFIX="${PREFIX:-/usr/local}"
	DIST_DIR="${DIST_DIR:-dist}"
	SBX_REPO="${SBX_REPO:-docker/sbx-releases}"
	SYSTEMD_UNIT="${SYSTEMD_UNIT:-no}"

	SYSTEMD_UNIT_NAME="sbx-daemon.service"
	SYSTEMD_UNIT_PATH="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/${SYSTEMD_UNIT_NAME}"

	# Make DIST_DIR absolute so callers may cd freely.
	case "$DIST_DIR" in
		/*) ;;
		*) DIST_DIR="$REPO_DIR/$DIST_DIR" ;;
	esac
}

# Map uname -m onto the arch suffix used by the release assets.
detect_arch() {
	case "$(uname -m)" in
		x86_64)  echo amd64 ;;
		aarch64) echo arm64 ;;
		*) die "unsupported architecture $(uname -m): Docker Sandboxes ships amd64 and arm64 only" ;;
	esac
}

# mkfs.ext4 lives in /usr/sbin, which Debian keeps off a non-root PATH
# (/etc/profile gives the sbin directories to root only). Look in both places.
find_mkfs_ext4() {
	if command -v mkfs.ext4 >/dev/null 2>&1; then
		command -v mkfs.ext4
	elif [ -x /usr/sbin/mkfs.ext4 ]; then
		echo /usr/sbin/mkfs.ext4
	else
		return 1
	fi
}

# True when the current user is a member of the named group.
in_group() {
	local groups
	groups="$(id -nG)"
	printf '%s\n' $groups | grep -qx "$1"
}

# ----------------------------------------------------------- the checks ----

run_checks() {
	CHECK_FAILURES=0

	step "Host"
	if [ -r /etc/os-release ]; then
		# shellcheck disable=SC1091
		. /etc/os-release
		if [ "${ID:-}" = "debian" ]; then
			ok "Debian ${VERSION_ID:-?} (${VERSION_CODENAME:-?})"
		else
			warn "${PRETTY_NAME:-unknown distribution} — this project targets Debian, continuing anyway"
		fi
	else
		warn "no /etc/os-release, cannot identify the distribution"
	fi
	ok "architecture $(uname -m) → $(detect_arch) release asset"

	step "Virtualization"
	if grep -qE '^flags.*\b(vmx|svm)\b' /proc/cpuinfo; then
		ok "CPU virtualization extensions present"
	else
		fail "no vmx/svm in /proc/cpuinfo — enable virtualization in firmware, or enable nested virtualization if this is a VM"
	fi

	# Read lsmod into a variable rather than piping into grep -q: the early
	# exit would SIGPIPE lsmod, which pipefail then reports as a failure.
	local modules
	modules="$(lsmod 2>/dev/null || true)"
	if printf '%s\n' "$modules" | grep -q '^kvm'; then
		ok "KVM kernel modules loaded ($(printf '%s\n' "$modules" | awk '/^kvm/ {printf "%s ", $1}'))"
	else
		fail "no KVM kernel module loaded — sbx runs its sandboxes as KVM microVMs"
	fi

	if [ -e /dev/kvm ]; then
		if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
			if in_group kvm; then
				ok "/dev/kvm is read-writable (via the kvm group)"
			else
				warn "/dev/kvm is read-writable, but not through group membership"
				warn "  that access is a logind ACL tied to your local seat and is absent over SSH"
				warn "  install.sh will offer to run: sudo usermod -aG kvm $USER"
			fi
		else
			fail "/dev/kvm exists but is not read-writable by $USER — run: sudo usermod -aG kvm $USER"
		fi
	else
		fail "/dev/kvm is missing"
	fi

	step "Dependencies"
	local pkg
	for pkg in ca-certificates e2fsprogs dbus-daemon gnome-keyring; do
		if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'ok installed'; then
			ok "$pkg installed"
		else
			fail "$pkg missing — run: sudo apt install $pkg"
		fi
	done

	local mkfs
	if mkfs="$(find_mkfs_ext4)"; then
		if command -v mkfs.ext4 >/dev/null 2>&1; then
			ok "mkfs.ext4 on PATH ($mkfs)"
		else
			warn "mkfs.ext4 exists at $mkfs but is not on your PATH"
			warn "  sbx needs it to build sandbox disks; install.sh symlinks it into $PREFIX/bin"
		fi
	else
		fail "mkfs.ext4 not found — it comes from e2fsprogs"
	fi

	for tool in curl tar sha256sum sudo; do
		if command -v "$tool" >/dev/null 2>&1; then
			ok "$tool available"
		else
			fail "$tool not found but required by install.sh"
		fi
	done

	step "Disk"
	local target="$PREFIX" avail_kb
	while [ ! -d "$target" ] && [ "$target" != "/" ]; do target="$(dirname "$target")"; done
	avail_kb="$(df -Pk "$target" | awk 'NR==2 {print $4}')"
	if [ "$avail_kb" -ge 1048576 ]; then
		ok "$(df -Ph "$target" | awk 'NR==2 {print $4}') free on $target (install needs ~210 MB)"
	else
		fail "only $(df -Ph "$target" | awk 'NR==2 {print $4}') free on $target, want at least 1 G"
	fi

	step "Docker Sandboxes"
	if command -v sbx >/dev/null 2>&1; then
		ok "already installed: $(sbx version 2>&1 | head -1) at $(command -v sbx)"
	else
		info "  sbx is not installed yet (configured pin: ${SBX_VERSION})"
	fi

	if [ -f "$SYSTEMD_UNIT_PATH" ]; then
		local state
		state="$(systemctl --user is-active "$SYSTEMD_UNIT_NAME" 2>/dev/null || true)"
		ok "systemd user unit installed (${state:-unknown})"
	else
		info "  no systemd user unit (optional; enable with SYSTEMD_UNIT=yes or ./install.sh --systemd)"
	fi

	printf '\n'
	if [ "$CHECK_FAILURES" -eq 0 ]; then
		printf '%sAll checks passed.%s\n' "$C_GREEN" "$C_OFF"
		return 0
	fi
	printf '%s%d check(s) failed.%s\n' "$C_RED" "$CHECK_FAILURES" "$C_OFF"
	return 1
}

# Run the checks when executed directly; stay quiet when sourced.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	load_config
	run_checks
fi
