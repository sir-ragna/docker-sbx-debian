# docker-sbx-debian

Install [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) (`sbx`) on Debian.

Docker Sandboxes runs AI coding agents inside KVM microVMs — each sandbox gets its own
filesystem, network and Docker daemon, so an agent can install packages, modify files and run
containers without reaching the host.

## Why this exists

Docker publishes `docker-sbx` for **Ubuntu only**. The Debian repository at
`download.docker.com/linux/debian` carries `docker-ce`, `containerd.io`, the buildx/compose
plugins and a few others — but no `docker-sbx`, and the documentation names Ubuntu 24.04+ as
the supported Linux target.

The distribution-agnostic release tarball works fine on Debian 13 (trixie), but two Debian
specifics get in the way, and these scripts handle both:

1. **`/usr/sbin` is not on a non-root `PATH`.** `/etc/profile` hands the sbin directories to
   root only, so `mkfs.ext4` is invisible to you. `sbx` needs it to build sandbox disks, and
   upstream's own installer hard-fails without it. `install.sh` symlinks
   `$PREFIX/bin/mkfs.ext4 → /usr/sbin/mke2fs` (`mke2fs` dispatches on `argv[0]`, so this
   behaves exactly like `/usr/sbin/mkfs.ext4`, which is itself such a symlink). That is
   narrower than putting all of `/usr/sbin` on your `PATH`.
2. **The bundled AppArmor profile hardcodes the `.deb` path**
   `/usr/libexec/containerd-shim-nerdbox-v1`, which does not exist in a `$PREFIX` install.
   `install.sh` rewrites it before handing the tree to upstream's installer. (On Debian the
   profile is a no-op anyway: it only matters where `apparmor_restrict_unprivileged_userns=1`,
   an Ubuntu kernel patch Debian does not carry.)

File placement itself is delegated to the `install.sh` inside the tarball, so layout changes
between releases keep working — v0.43.0 already swapped the initrd for a `rootfs.erofs` and
added a GPU shim.

## Requirements

Debian 13 on x86_64 or arm64, with KVM available (`vmx`/`svm` in `/proc/cpuinfo`, `kvm`
modules loaded, `/dev/kvm` present — nested virtualization if this is itself a VM), plus
`ca-certificates`, `e2fsprogs`, `dbus-daemon` and `gnome-keyring`.

Run `./check.sh` to have all of that verified for you.

## Usage

```bash
./check.sh          # is this host ready?
./install.sh        # install the pinned version
./uninstall.sh      # remove it again
```

Then:

```bash
sbx daemon start    # the daemon must be running — see below
sbx diagnose        # upstream's own installation health check
sbx login           # sign in to Docker
sbx create          # start a sandbox
```

`install.sh` calls `sudo` for the steps that need root, so run it as your normal user — not
under `sudo`, which would misidentify `$USER` and leave root-owned files in `~/.docker`.

## Running the daemon

`sbx` needs its `sandboxd` daemon running, or every command fails with
`Daemon — not reachable`. Upstream's `sbx daemon start` runs in the **foreground** and ships
no service unit, so you either keep a terminal open for it or let systemd do it.

This project carries an **optional** systemd *user* unit, off by default:

```bash
./install.sh --systemd        # or set SYSTEMD_UNIT=yes in sbx.conf
```

That renders `systemd/sbx-daemon.service.in` into
`~/.config/systemd/user/sbx-daemon.service` (substituting the real `sbx` path) and enables it:

```bash
systemctl --user status sbx-daemon
journalctl --user -u sbx-daemon -f
```

The unit carries no hardening directives on purpose — `sandboxd` needs `/dev/kvm`, user
namespaces and mount propagation, and confining it would break the isolation it exists to
provide.

Being a *user* unit, it stops when your session ends. To keep sandboxes alive while you are
logged out:

```bash
sudo loginctl enable-linger $USER
```

`uninstall.sh` disables and removes the unit if it is there.

## Configuration

The version pin is data, not code. Settings resolve as **`sbx.conf` < environment < flags**:

| Setting | `sbx.conf` | Flag | Meaning |
|---|---|---|---|
| Version | `SBX_VERSION` | `--version X.Y.Z\|latest` | release to install, without the `v` |
| Prefix | `PREFIX` | `--prefix DIR` | install location (`/usr/local` by default) |
| Cache | `DIST_DIR` | — | where tarballs are downloaded and unpacked |
| Source | `SBX_REPO` | — | GitHub repo publishing the releases |
| systemd unit | `SYSTEMD_UNIT` | `--systemd` / `--no-systemd` | install the optional user unit (default `no`) |

`checksums.txt` holds the integrity pins, one `version arch sha256` row per line. `install.sh`
refuses to install a version with no row unless you pass `--no-verify`.

### Bumping the pin

```bash
$EDITOR sbx.conf                 # SBX_VERSION=0.43.0
./install.sh --record-checksum   # downloads it, appends the sha256 row
./install.sh
```

The new row lands in git as a one-line diff you can review. Several versions coexist in
`dist/`, so switching back is a config change and a re-run, with no re-download.

### Other flags

`install.sh`: `--check-only` (dry run), `--no-verify`, `--skip-kvm-group`, `--systemd`,
`--no-systemd`, `--help`.
`uninstall.sh`: `--purge` (also delete `~/.docker/sbx`), `--yes`, `--prefix DIR`, `--help`.

## `/dev/kvm` access

On a desktop session you already reach `/dev/kvm` through a logind ACL — but that is tied to
your local seat and is absent over SSH. `install.sh` therefore offers to add you to the `kvm`
group, which takes effect at your next login (or `newgrp kvm`). Skip it with
`--skip-kvm-group`; drop it later with `sudo gpasswd -d $USER kvm`.

## Caveats

- **Debian is not a platform Docker tests for Sandboxes.** The tarball is distribution
  agnostic and every declared dependency exists in Debian 13, but breakage is yours to fix.
- **Sandbox state lands in `~/.local/state/sandboxes`**, so microVM images consume `/home`
  rather than a possibly small root filesystem.
- **A pin gets no automatic updates.** `sbx login` talks to Docker's backend, so a server-side
  minimum-version bump is the likeliest way a pin eventually stops working. If `login` starts
  rejecting the client, that is the signal to bump.

## License

Apache-2.0, matching the upstream installer these scripts wrap. Docker Sandboxes itself is
distributed by Docker under its own terms.
