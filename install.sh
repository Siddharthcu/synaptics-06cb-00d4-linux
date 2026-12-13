#!/usr/bin/env bash
#
# Build and install the Synaptics 06cb:00d4 (Tudor match-in-sensor)
# fingerprint driver on Linux using the vojtapl/libfprint fork and a patched
# fprintd.
#
# See README-synaptics-06cb-00d4.md for the full explanation, the manual
# procedure and troubleshooting.
#
# Distro support
#   Families are detected from ID / ID_LIKE in /etc/os-release, with a
#   package-manager fallback, so derivatives (Mint, Pop!_OS, Nobara, Rocky,
#   Alma, EndeavourOS, Manjaro, CachyOS, ...) work without being listed.
#
#   Automatic dependency install (--install-deps):
#     openSUSE / SLE     zypper     (Tumbleweed: tested)
#     Debian / Ubuntu    apt        (Ubuntu 24.04: dependency list and the
#                                    full libfprint + fprintd build tested)
#     Fedora / RHEL 9+   dnf / yum  (untested)
#     Arch and derived   pacman     (untested)
#     Alpine, Void       apk, xbps  (untested, non-systemd: the daemon is
#                                    built and installed, but you wire it
#                                    into your init system yourself)
#   Anything else (Gentoo, Solus, Mageia, ...): the script prints exactly what
#   is needed (--print-deps) and does the rest once it is installed.
#   NixOS is not supported (no FHS layout); package the same fork via Nix.
#
#   Hard requirements of the code being built: meson >= 0.59, glib >= 2.68,
#   OpenSSL >= 3.0. Releases older than Debian 12 / Ubuntu 22.04 / RHEL 9 /
#   openSUSE Leap 15.4 ship older versions; the script detects that up front.
#
# WARNING: the first enrollment pairs the sensor. This replaces any existing
# pairing (for example the Windows Hello pairing) and cannot be undone from
# Linux. Do not run this on a dual-boot machine whose Windows fingerprints you
# still need.
#
# Usage:
#   ./install.sh --check
#   ./install.sh --print-deps
#   sudo ./install.sh [--install-deps]
#   sudo ./install.sh --uninstall

set -euo pipefail

if (( BASH_VERSINFO[0] < 4 )); then
  echo "ERROR: bash 4 or newer is required." >&2
  exit 1
fi

SENSOR_VID="06cb"
SENSOR_PID="00d4"
SENSOR_ID="${SENSOR_VID}:${SENSOR_PID}"

WORKDIR="${WORKDIR:-/tmp/synaptics-06cb-00d4}"
LIBFPRINT_PREFIX="/usr/local"
PRIVATE_LIB="/usr/local/lib/synaptics-06cb-00d4"
FPRINTD_BIN="/usr/local/libexec/fprintd"
DROPIN_DIR="/etc/systemd/system/fprintd.service.d"
DROPIN_FILE="${DROPIN_DIR}/override.conf"

LIBFPRINT_REPO="${LIBFPRINT_REPO:-https://github.com/vojtapl/libfprint.git}"
FPRINTD_REPO="${FPRINTD_REPO:-https://gitlab.freedesktop.org/libfprint/fprintd.git}"
FPRINTD_TAG="${FPRINTD_TAG:-v1.94.5}"
PATCH_URL="${PATCH_URL:-https://raw.githubusercontent.com/vojtapl/synaTudorMiS/refs/heads/main/libfprint/fprintd-load-store-persistent-data-from-device.patch}"

# Minimums enforced by the sources themselves (libfprint fork meson.build).
MIN_MESON="0.59.0"
MIN_GLIB="2.68"
MIN_OPENSSL="3.0"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_PATCH="${SCRIPT_DIR}/synaTudorMiS/libfprint/fprintd-load-store-persistent-data-from-device.patch"

MODE="install"
INSTALL_DEPS=0
FORCE=0

info()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33mWARNING:\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: install.sh [options]

Options:
  --check          Only run read-only checks (tools, versions, dependencies, sensor).
  --print-deps     Print the dependency install command for this distro and exit.
  --install-deps   Install build dependencies (and the distro fprintd package if
                   it is missing) with the distro package manager.
  --uninstall      Remove the installed daemon, private library and drop-in.
  --force          Continue even if the 06cb:00d4 sensor is not detected.
  -h, --help       Show this help.

Environment:
  WORKDIR          Build directory (default: /tmp/synaptics-06cb-00d4)
  FPRINTD_TAG      fprintd tag to build (default: v1.94.5)
  LIBFPRINT_REPO   libfprint fork URL
  FPRINTD_REPO     fprintd repository URL
  DISTRO_FAMILY    Force the package family when auto-detection is wrong or
                   your distro is an unlisted derivative:
                   suse | debian | fedora | arch | alpine | void | gentoo

The script never enrolls or pairs by itself. Enrollment (which performs the
one-time pairing write) is left to you, after the install, with fprintd-enroll.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) MODE="check" ;;
    --print-deps) MODE="printdeps" ;;
    --install-deps) INSTALL_DEPS=1 ;;
    --uninstall) MODE="uninstall" ;;
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown argument: $1 (try --help)" ;;
  esac
  shift
done

require_root() {
  [[ ${EUID} -eq 0 ]] || die "This operation needs root. Re-run with sudo."
}

# ---------------------------------------------------------------------------
# Environment detection
# ---------------------------------------------------------------------------

OS_ID=""; OS_LIKE=""; OS_LABEL="unknown distro"; FAMILY=""

detect_family() {
  FAMILY=""
  if [[ -n "${DISTRO_FAMILY:-}" ]]; then
    FAMILY="${DISTRO_FAMILY,,}"
    return 0
  fi

  # ID first (most specific), then each ID_LIKE entry; first match wins.
  local tok
  for tok in $OS_ID $OS_LIKE; do
    case "$tok" in
      nixos)                                   FAMILY="nixos" ;;
      # rpm/other distros whose package names differ; do not mistake them
      # for Fedora just because ID_LIKE lists it.
      mageia|mandriva|openmandriva|rosa|solus|slackware|guix|clear-linux-os)
                                               FAMILY="other" ;;
      opensuse*|suse|sles|sled|sle-micro|sle_hpc) FAMILY="suse" ;;
      debian|ubuntu|raspbian|linuxmint|pop|devuan|kali|elementary|zorin|neon)
                                               FAMILY="debian" ;;
      fedora|rhel|centos|rocky|almalinux|ol|amzn|nobara)
                                               FAMILY="fedora" ;;
      arch|archarm|manjaro|endeavouros|garuda|cachyos|artix|steamos)
                                               FAMILY="arch" ;;
      alpine|postmarketos)                     FAMILY="alpine" ;;
      void)                                    FAMILY="void" ;;
      gentoo|funtoo)                           FAMILY="gentoo" ;;
    esac
    if [[ -n "$FAMILY" ]]; then
      return 0
    fi
  done

  # Unknown /etc/os-release: fall back to whichever package manager exists.
  if   command -v zypper >/dev/null 2>&1;       then FAMILY="suse"
  elif command -v apt-get >/dev/null 2>&1;      then FAMILY="debian"
  elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then FAMILY="fedora"
  elif command -v pacman >/dev/null 2>&1;       then FAMILY="arch"
  elif command -v apk >/dev/null 2>&1;          then FAMILY="alpine"
  elif command -v xbps-install >/dev/null 2>&1; then FAMILY="void"
  elif command -v emerge >/dev/null 2>&1;       then FAMILY="gentoo"
  fi
  return 0
}

load_os_release() {
  OS_ID=""; OS_LIKE=""; OS_LABEL="unknown distro"
  local f
  for f in "${OS_RELEASE_FILE:-}" /etc/os-release /usr/lib/os-release; do
    if [[ -n "$f" && -r "$f" ]]; then
      # Parse in a subshell so os-release variables do not leak into the script.
      # shellcheck disable=SC1090
      eval "$( ( . "$f" >/dev/null 2>&1
                 printf 'OS_ID=%q OS_LIKE=%q OS_LABEL=%q' \
                   "${ID:-}" "${ID_LIKE:-}" "${PRETTY_NAME:-${NAME:-unknown distro}}" ) || true )"
      break
    fi
  done
  OS_ID="${OS_ID,,}"
  OS_LIKE="${OS_LIKE,,}"
  detect_family
}

has_systemd() {
  command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

# True when /usr is mounted read-only (atomic / immutable distributions).
usr_readonly() {
  command -v findmnt >/dev/null 2>&1 || return 1
  local opts
  opts="$(findmnt -rn -o OPTIONS --target /usr 2>/dev/null || true)"
  [[ ",${opts}," == *,ro,* ]]
}

# Prints: ostree | transactional | readonly | (nothing)
immutable_kind() {
  if [[ -e /run/ostree-booted ]]; then
    echo "ostree"          # Fedora Silverblue/Kinoite/Bazzite, uBlue, ...
  elif usr_readonly && command -v transactional-update >/dev/null 2>&1; then
    echo "transactional"   # openSUSE MicroOS/Aeon/Kalpa, SLE Micro
  elif usr_readonly; then
    echo "readonly"        # SteamOS and other read-only roots
  fi
}

PKGCONF="$(command -v pkg-config 2>/dev/null || command -v pkgconf 2>/dev/null || true)"
pc() { "$PKGCONF" "$@"; }

NINJA="$(command -v ninja 2>/dev/null || command -v ninja-build 2>/dev/null || command -v samu 2>/dev/null || true)"

# version_ge HAVE WANT  ->  true if HAVE >= WANT
version_ge() {
  local first
  first="$(printf '%s\n%s\n' "$2" "$1" | sort -V)"
  first="${first%%$'\n'*}"
  [[ "$first" == "$2" ]]
}

# ---------------------------------------------------------------------------
# Packages per distro family
# ---------------------------------------------------------------------------

PKG_PRE=(); PKG_INSTALL=(); BUILD_PKGS=(); OPTIONAL_PKGS=(); RUNTIME_PKGS=()
PKG_STATUS="supported"

select_packages() {
  PKG_PRE=(); PKG_INSTALL=(); BUILD_PKGS=(); OPTIONAL_PKGS=(); RUNTIME_PKGS=()
  PKG_STATUS="supported"
  case "$FAMILY" in
    suse)
      # Leap and SLE default libopenssl-devel to 1.1; the driver needs 3.x.
      local ssl="libopenssl-devel"
      case "$OS_ID" in opensuse-leap|sles|sled|sle-*) ssl="libopenssl-3-devel" ;; esac
      PKG_INSTALL=(zypper --non-interactive install)
      BUILD_PKGS=(gcc meson ninja pkg-config git python3 glib2-devel libgusb-devel
                  "$ssl" dbus-1-devel polkit-devel systemd-devel gettext-tools)
      RUNTIME_PKGS=(fprintd fprintd-pam)
      ;;
    debian)
      PKG_PRE=(apt-get update)
      PKG_INSTALL=(env DEBIAN_FRONTEND=noninteractive apt-get install -y)
      BUILD_PKGS=(build-essential meson ninja-build pkg-config git python3
                  libglib2.0-dev libgusb-dev libssl-dev libdbus-1-dev
                  libpolkit-gobject-1-dev libsystemd-dev gettext)
      RUNTIME_PKGS=(fprintd libpam-fprintd)
      ;;
    fedora)
      if command -v dnf >/dev/null 2>&1; then
        PKG_INSTALL=(dnf install -y)
      else
        PKG_INSTALL=(yum install -y)
      fi
      BUILD_PKGS=(gcc meson ninja-build pkgconf-pkg-config git python3 glib2-devel
                  libgusb-devel openssl-devel dbus-devel polkit-devel
                  systemd-devel gettext)
      RUNTIME_PKGS=(fprintd fprintd-pam)
      PKG_STATUS="untested"
      ;;
    arch)
      PKG_INSTALL=(pacman -S --needed --noconfirm)
      BUILD_PKGS=(base-devel meson ninja git python glib2 libgusb openssl dbus
                  polkit systemd gettext)
      # glib2 recently split its tools (gdbus-codegen) into glib2-devel; it may
      # not exist on older snapshots, so it is installed separately.
      OPTIONAL_PKGS=(glib2-devel)
      RUNTIME_PKGS=(fprintd)
      PKG_STATUS="untested"
      ;;
    alpine)
      PKG_INSTALL=(apk add)
      BUILD_PKGS=(bash build-base meson samurai pkgconf git python3 glib-dev
                  libgusb-dev openssl-dev dbus-dev polkit-dev gettext)
      RUNTIME_PKGS=(fprintd)
      PKG_STATUS="untested"
      ;;
    void)
      PKG_INSTALL=(xbps-install -Sy)
      BUILD_PKGS=(base-devel meson ninja pkg-config git python3 glib-devel
                  libgusb-devel openssl-devel dbus-devel polkit-devel gettext)
      RUNTIME_PKGS=(fprintd)
      PKG_STATUS="untested"
      ;;
    *)
      PKG_STATUS="manual"
      ;;
  esac
}

quote_cmd() {
  local out="" a
  for a in "$@"; do out+="$(printf '%q ' "$a")"; done
  printf '%s' "${out% }"
}

print_generic_requirements() {
  cat <<EOF
Needed, using your distro's package names:
  tools:    a C compiler, meson (>= ${MIN_MESON}), ninja (or samurai), pkg-config
            (or pkgconf), git, python3, msgfmt (gettext), gdbus-codegen (glib
            development tools)
  libs:     development files for glib-2.0 (>= ${MIN_GLIB}), gio-unix-2.0, gusb,
            openssl (>= ${MIN_OPENSSL}) and polkit-gobject-1
  optional: dbus-1 and systemd development files (service/unit locations)
  runtime:  your distro's fprintd package (D-Bus policy, polkit rules, clients,
            PAM module)
If your distro is a derivative of a supported one, re-run with
DISTRO_FAMILY=suse|debian|fedora|arch|alpine|void to use that family's package list.
EOF
}

# Prints how to install deps for this distro. Never executes anything.
print_deps_help() {
  select_packages
  local kind
  kind="$(immutable_kind)"

  if [[ -n "$kind" ]]; then
    case "$kind" in
      ostree)
        printf 'This is an atomic (rpm-ostree) system. Layer the build dependencies, reboot,\nthen re-run this script without --install-deps:\n\n'
        printf '  sudo rpm-ostree install %s\n\n' "${BUILD_PKGS[*]:-<build packages>}"
        return 0 ;;
      transactional)
        printf 'This is a transactional system. Install the build dependencies, reboot,\nthen re-run this script without --install-deps:\n\n'
        printf '  sudo transactional-update pkg install %s\n\n' "${BUILD_PKGS[*]:-<build packages>}"
        return 0 ;;
      readonly)
        printf '/usr is mounted read-only on this system.\n'
        if [[ "$OS_ID" == "steamos" ]]; then
          printf 'On SteamOS, unlock it first with: sudo steamos-readonly disable\n'
        else
          printf 'Make it writable (see your distro docs) or build inside a writable environment.\n'
        fi
        printf '\n'
        ;;
    esac
  fi

  if [[ ${#PKG_INSTALL[@]} -gt 0 ]]; then
    printf 'Install them with:\n\n'
    local c
    if [[ ${#PKG_PRE[@]} -gt 0 ]]; then
      printf '  sudo %s\n' "$(quote_cmd "${PKG_PRE[@]}")"
    fi
    printf '  sudo %s\n' "$(quote_cmd "${PKG_INSTALL[@]}" "${BUILD_PKGS[@]}")"
    for c in ${OPTIONAL_PKGS[@]+"${OPTIONAL_PKGS[@]}"}; do
      printf '  sudo %s   # only if this package exists on your release\n' "$(quote_cmd "${PKG_INSTALL[@]}" "$c")"
    done
    if [[ "$PKG_STATUS" == "untested" ]]; then
      printf '\n(The package names for %s are untested; adjust them if one is not found.)\n' "${FAMILY}"
    fi
    printf '\n'
  else
    print_generic_requirements
    printf '\n'
  fi
}

DEPS_HELP_SHOWN=0
print_deps_help_once() {
  if [[ ${DEPS_HELP_SHOWN} -eq 0 ]]; then
    DEPS_HELP_SHOWN=1
    print_deps_help
  fi
}

runtime_pkg_hint() {
  select_packages
  if [[ ${#RUNTIME_PKGS[@]} -gt 0 ]]; then
    printf '%s' "${RUNTIME_PKGS[*]}"
  else
    printf 'fprintd (plus its PAM module package)'
  fi
}

# fprintd's D-Bus policy, polkit rules and client tools come from the distro.
fprintd_pkg_present() {
  if command -v fprintd-enroll >/dev/null 2>&1; then
    return 0
  fi
  if has_systemd && systemctl cat fprintd.service >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

enable_extra_repos() {
  # -devel packages live in CRB / PowerTools on RHEL rebuilds.
  case "$OS_ID" in
    rhel|centos|rocky|almalinux)
      if command -v dnf >/dev/null 2>&1; then
        info "Enabling the CRB/PowerTools repository (needed for -devel packages)"
        dnf install -y dnf-plugins-core >/dev/null 2>&1 || true
        dnf config-manager --set-enabled crb >/dev/null 2>&1 \
          || dnf config-manager --set-enabled powertools >/dev/null 2>&1 \
          || warn "Could not enable CRB/PowerTools automatically; enable it if -devel packages are not found."
      fi
      ;;
  esac
}

maybe_install_deps() {
  select_packages
  if [[ ${#PKG_INSTALL[@]} -eq 0 ]]; then
    print_generic_requirements
    die "Cannot install dependencies automatically on ${OS_LABEL} (family: ${FAMILY:-unknown})."
  fi
  require_root

  if [[ -n "$(immutable_kind)" ]]; then
    print_deps_help
    die "Immutable system: dependencies are not installed automatically."
  fi

  if [[ "$PKG_STATUS" == "untested" ]]; then
    warn "Automatic dependency install for '${FAMILY}' is untested; if a package is not found, install its equivalent by hand."
  fi

  enable_extra_repos

  if [[ ${#PKG_PRE[@]} -gt 0 ]]; then
    info "Running: $(quote_cmd "${PKG_PRE[@]}")"
    "${PKG_PRE[@]}"
  fi

  info "Installing build dependencies"
  "${PKG_INSTALL[@]}" "${BUILD_PKGS[@]}"

  local p
  for p in ${OPTIONAL_PKGS[@]+"${OPTIONAL_PKGS[@]}"}; do
    "${PKG_INSTALL[@]}" "$p" || info "Optional package ${p} not available here; continuing."
  done

  if ! fprintd_pkg_present; then
    info "Installing the distro fprintd package: ${RUNTIME_PKGS[*]}"
    "${PKG_INSTALL[@]}" "${RUNTIME_PKGS[@]}" \
      || warn "Could not install ${RUNTIME_PKGS[*]}; install it manually."
  fi
}

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------

sensor_present() {
  if command -v lsusb >/dev/null 2>&1; then
    lsusb -d "${SENSOR_ID}" 2>/dev/null | grep -qi "${SENSOR_ID}"
    return
  fi
  # No usbutils: match vendor AND product in sysfs.
  local d
  for d in /sys/bus/usb/devices/*; do
    if [[ -r "$d/idVendor" && -r "$d/idProduct" ]]; then
      if [[ "$(<"$d/idVendor")" == "$SENSOR_VID" && "$(<"$d/idProduct")" == "$SENSOR_PID" ]]; then
        return 0
      fi
    fi
  done
  return 1
}

check_tools() {
  local missing=()
  local t
  for t in meson git python3 msgfmt gdbus-codegen; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  [[ -n "$NINJA" ]]   || missing+=("ninja")
  [[ -n "$PKGCONF" ]] || missing+=("pkg-config")
  if ! command -v gcc >/dev/null 2>&1 && ! command -v cc >/dev/null 2>&1 \
     && ! command -v clang >/dev/null 2>&1; then
    missing+=("C compiler")
  fi
  if [[ ${#missing[@]} -gt 0 ]]; then
    warn "Missing build tools: ${missing[*]}"
    return 1
  fi
  return 0
}

# Versions the sources hard-require. Catches old releases before a long build.
check_versions() {
  local rc=0 v
  if command -v meson >/dev/null 2>&1; then
    v="$(meson --version 2>/dev/null || true)"
    if [[ -n "$v" ]] && ! version_ge "$v" "$MIN_MESON"; then
      warn "meson ${v} is too old (need >= ${MIN_MESON}). Use a newer release of your distro, a backport, or 'pipx install --global meson'."
      rc=1
    fi
  fi
  if [[ -n "$PKGCONF" ]]; then
    if pc --exists glib-2.0 2>/dev/null && ! pc --atleast-version="$MIN_GLIB" glib-2.0; then
      warn "glib $(pc --modversion glib-2.0) is too old (need >= ${MIN_GLIB}); this distro release is too old for the driver."
      rc=1
    fi
    if pc --exists openssl 2>/dev/null && ! pc --atleast-version="$MIN_OPENSSL" openssl; then
      warn "OpenSSL development files are $(pc --modversion openssl) (need >= ${MIN_OPENSSL})."
      if [[ "$FAMILY" == "suse" ]]; then
        warn "On openSUSE Leap / SLE install libopenssl-3-devel instead of libopenssl-devel."
      else
        warn "Use a distro release that ships OpenSSL 3 (Debian 12, Ubuntu 22.04, RHEL 9 or newer)."
      fi
      rc=1
    fi
  fi
  return "$rc"
}

# pkg-config module names used by the two projects
PRE_PC=(glib-2.0 gio-unix-2.0 gusb openssl)
FPRINTD_PC=(glib-2.0 gio-2.0 gio-unix-2.0 gmodule-2.0 polkit-gobject-1)

check_pc_modules() {
  if [[ -z "$PKGCONF" ]]; then
    warn "pkg-config (or pkgconf) not found."
    return 1
  fi
  local missing=()
  local m
  for m in "$@"; do
    pc --exists "$m" 2>/dev/null || missing+=("$m")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    warn "Missing pkg-config modules: ${missing[*]}"
    return 1
  fi
  return 0
}

pam_module_present() {
  find /usr/lib /usr/lib64 /lib /lib64 -name 'pam_fprintd.so' 2>/dev/null | grep -q .
}

run_checks() {
  info "Distribution: ${OS_LABEL} (package family: ${FAMILY:-unknown})"
  local ok=0 kind

  if [[ "$FAMILY" == "nixos" ]]; then
    warn "NixOS is not supported by this script (no FHS paths); package the fork with Nix instead."
    ok=1
  fi

  if has_systemd; then
    info "Init system: systemd"
  else
    warn "systemd is not running. The driver builds, but you must start the daemon from your init system yourself."
  fi

  kind="$(immutable_kind)"
  if [[ -n "$kind" ]]; then
    info "Immutable/read-only system detected (${kind}): build dependencies need your system's layering mechanism (see --print-deps)."
  fi

  if sensor_present; then
    info "Sensor ${SENSOR_ID} detected:"
    if command -v lsusb >/dev/null 2>&1; then
      lsusb -d "${SENSOR_ID}" | sed 's/^/    /'
    fi
  else
    warn "Sensor ${SENSOR_ID} not detected."
    [[ ${FORCE} -eq 1 ]] || ok=1
  fi

  if check_tools; then
    info "Build tools present."
  else
    print_deps_help_once
    ok=1
  fi

  if check_pc_modules "${PRE_PC[@]}"; then
    info "libfprint build dependencies present."
  else
    print_deps_help_once
    ok=1
  fi

  if check_pc_modules "${FPRINTD_PC[@]}"; then
    info "fprintd build dependencies present."
  else
    warn "fprintd build dependencies missing (needed for the second half of the build)."
    ok=1
  fi

  check_versions || ok=1

  local libdir found_lib=""
  for libdir in "$PRIVATE_LIB" /usr/local/lib64 /usr/local/lib; do
    if [[ -e "${libdir}/libfprint-2.so.2.0.0" ]]; then
      found_lib="$libdir"
      break
    fi
  done
  if [[ -n "$found_lib" ]]; then
    info "Installed private libfprint found in ${found_lib}."
  else
    info "Driver not installed yet (expected on a first run)."
  fi

  if has_systemd; then
    if systemctl cat fprintd.service >/dev/null 2>&1; then
      info "fprintd.service unit present."
    else
      warn "fprintd.service unit not found; install your distro's fprintd package: $(runtime_pkg_hint)"
      ok=1
    fi
  elif ! command -v fprintd-enroll >/dev/null 2>&1; then
    warn "fprintd client tools not found; install your distro's fprintd package: $(runtime_pkg_hint)"
    ok=1
  fi

  if [[ -e "$FPRINTD_BIN" && -e "$DROPIN_FILE" ]]; then
    info "Patched fprintd and systemd drop-in found."
    if command -v systemctl >/dev/null 2>&1; then
      if systemctl is-failed --quiet fprintd; then
        warn "fprintd is in a failed state. Check: journalctl -u fprintd -b"
        ok=1
      elif systemctl is-active --quiet fprintd; then
        info "fprintd is currently running."
      else
        info "fprintd is not running right now (normal: D-Bus starts it on demand)."
      fi
    fi
  fi

  if pam_module_present; then
    info "PAM module pam_fprintd.so present."
  else
    warn "pam_fprintd.so not found; install your distro's fprintd PAM package for login integration ($(runtime_pkg_hint))."
  fi

  return "$ok"
}

# ---------------------------------------------------------------------------
# Build and install
# ---------------------------------------------------------------------------

fetch_url() {
  local url="$1" out="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$url" -o "$out"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$out" "$url"
  else
    # python3 is already a hard requirement, so use it as the last resort.
    python3 - "$url" "$out" <<'PY'
import sys, urllib.request
urllib.request.urlretrieve(sys.argv[1], sys.argv[2])
PY
  fi
}

clone_libfprint() {
  mkdir -p "$WORKDIR"
  LIBFPRINT_SRC="${WORKDIR}/libfprint"
  if [[ -d "${LIBFPRINT_SRC}/.git" ]]; then
    info "Using existing libfprint checkout: ${LIBFPRINT_SRC}"
  else
    info "Cloning ${LIBFPRINT_REPO}"
    git clone --depth 1 "$LIBFPRINT_REPO" "$LIBFPRINT_SRC"
  fi
}

patch_libfprint_id_table() {
  local file="${LIBFPRINT_SRC}/libfprint/drivers/synatlsmoc/synatlsmoc.c"
  [[ -f "$file" ]] || die "Driver source not found: $file"

  python3 - "$file" <<'PY'
import re
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    text = f.read()

if re.search(r"\.pid\s*=\s*0x00D4\b", text, re.IGNORECASE):
    print("00d4 already present in id_table; nothing to do")
    raise SystemExit(0)

anchor = "    { .vid = SYNAPTICS_VENDOR_ID,  .pid = 0x00D1, },"
if anchor not in text:
    raise SystemExit(
        "Could not find the id_table anchor (0x00D1). The fork may have "
        "changed; add ' { .vid = SYNAPTICS_VENDOR_ID, .pid = 0x00D4, },' "
        "manually in libfprint/drivers/synatlsmoc/synatlsmoc.c"
    )

replacement = anchor + "\n    { .vid = SYNAPTICS_VENDOR_ID,  .pid = 0x00D4, },"
text = text.replace(anchor, replacement, 1)

with open(path, "w", encoding="utf-8") as f:
    f.write(text)
print("Added 0x00D4 to the synatlsmoc id_table")
PY
}

build_libfprint() {
  local build="${WORKDIR}/libfprint-build"
  info "Building libfprint (synatlsmoc only) into ${PRIVATE_LIB}"
  rm -rf "$build"
  meson setup "$build" "$LIBFPRINT_SRC" \
    --prefix="$LIBFPRINT_PREFIX" \
    --libdir="$PRIVATE_LIB" \
    -Ddrivers=synatlsmoc \
    -Dintrospection=false \
    -Ddoc=false \
    -Dinstalled-tests=false \
    -Dudev_rules=disabled \
    -Dudev_hwdb=disabled
  "$NINJA" -C "$build"
  "$NINJA" -C "$build" install
}

find_libfprint_pc() {
  LIBFPRINT_PC="$(find "$PRIVATE_LIB" -name 'libfprint-2.pc' -print -quit 2>/dev/null || true)"
  [[ -n "$LIBFPRINT_PC" ]] || die "libfprint-2.pc not found under ${PRIVATE_LIB}; install failed?"
  LIBFPRINT_PCDIR="$(dirname "$LIBFPRINT_PC")"
  LIBFPRINT_LIBDIR="$(PKG_CONFIG_PATH="$LIBFPRINT_PCDIR" pc --variable=libdir libfprint-2)"
  [[ -n "$LIBFPRINT_LIBDIR" ]] || LIBFPRINT_LIBDIR="$PRIVATE_LIB"
  info "libfprint pkg-config: ${LIBFPRINT_PC} (libdir ${LIBFPRINT_LIBDIR})"
}

clone_fprintd() {
  FPRINTD_SRC="${WORKDIR}/fprintd-${FPRINTD_TAG}"
  FPRINTD_BUILD="${WORKDIR}/fprintd-build-${FPRINTD_TAG}"
  if [[ -d "${FPRINTD_SRC}/.git" ]]; then
    info "Using existing fprintd checkout: ${FPRINTD_SRC}"
  else
    info "Cloning fprintd ${FPRINTD_TAG}"
    git clone --depth 1 --branch "$FPRINTD_TAG" "$FPRINTD_REPO" "$FPRINTD_SRC"
  fi
}

apply_fprintd_patch() {
  local patch="$LOCAL_PATCH"
  if [[ ! -f "$patch" ]]; then
    patch="${WORKDIR}/fprintd-persistent-data.patch"
    info "Downloading fprintd persistent-data patch"
    fetch_url "$PATCH_URL" "$patch" || die "Could not download the patch. Download fprintd-load-store-persistent-data-from-device.patch manually and place it next to this script."
  fi

  if git -C "$FPRINTD_SRC" apply --reverse --check "$patch" 2>/dev/null; then
    info "fprintd patch already applied."
  elif git -C "$FPRINTD_SRC" apply --check "$patch" 2>/dev/null; then
    info "Applying fprintd persistent-data patch"
    git -C "$FPRINTD_SRC" apply "$patch"
  else
    die "The fprintd patch does not apply to ${FPRINTD_TAG}. Set FPRINTD_TAG to a version the patch supports (v1.94.5 is known good)."
  fi
}

build_fprintd() {
  # Only build systemd support when systemd's pkg-config file exists; this is
  # what lets the same script build on elogind/OpenRC/runit systems too.
  local systemd_opt="false"
  if pc --exists systemd 2>/dev/null; then
    systemd_opt="true"
  else
    warn "systemd development files not found: building fprintd with -Dsystemd=false."
  fi

  info "Building fprintd ${FPRINTD_TAG}"
  rm -rf "$FPRINTD_BUILD"
  PKG_CONFIG_PATH="${LIBFPRINT_PCDIR}${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}" \
    meson setup "$FPRINTD_BUILD" "$FPRINTD_SRC" \
      --prefix=/usr \
      -Dsysconfdir=/etc \
      -Dlocaledir=/usr/share/locale \
      -Dpam=false \
      -Dman=false \
      -Dgtk_doc=false \
      -Dsystemd="${systemd_opt}" \
      -Dc_link_args="-Wl,-rpath,${LIBFPRINT_LIBDIR}"
  "$NINJA" -C "$FPRINTD_BUILD"
}

# On SELinux systems files created under /usr/local inherit usr_t, which
# systemd may refuse to execute; apply the policy's default labels.
fix_selinux_labels() {
  if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled 2>/dev/null; then
    if command -v restorecon >/dev/null 2>&1; then
      info "SELinux is enabled: restoring default file contexts"
      restorecon -RF "$FPRINTD_BIN" "$PRIVATE_LIB" 2>/dev/null || true
    fi
    info "If fprintd fails with 'Permission denied', inspect: sudo ausearch -m avc -ts recent"
  fi
}

install_daemon() {
  info "Installing patched fprintd to ${FPRINTD_BIN}"
  install -Dm755 "${FPRINTD_BUILD}/src/fprintd" "$FPRINTD_BIN"
  fix_selinux_labels

  if has_systemd; then
    info "Installing systemd drop-in ${DROPIN_FILE}"
    mkdir -p "$DROPIN_DIR"
    cat > "$DROPIN_FILE" <<EOF
[Service]
ExecStart=
ExecStart=${FPRINTD_BIN}
Environment=LD_LIBRARY_PATH=${LIBFPRINT_LIBDIR}
EOF
    systemctl unmask --runtime fprintd 2>/dev/null || true
    systemctl daemon-reload
    if pgrep -x fprintd >/dev/null 2>&1 && ! systemctl is-active --quiet fprintd; then
      warn "A fprintd process is running outside systemd. Stop it (sudo pkill -x fprintd) and run: sudo systemctl restart fprintd"
    else
      systemctl restart fprintd 2>/dev/null || systemctl start fprintd 2>/dev/null || true
      systemctl status fprintd --no-pager -n 8 || true
    fi
  else
    warn "systemd is not running, so the daemon was not wired into a service."
    cat <<EOF

Manual setup for non-systemd init systems (OpenRC, runit, dinit, s6, ...):
  The patched daemon is ${FPRINTD_BIN}. It finds its libfprint through an
  embedded rpath, so no environment variables are required.
  fprintd is D-Bus activated (bus name net.reactivated.Fprint). Either:
    - point the Exec= line of net.reactivated.Fprint.service (usually in
      /usr/share/dbus-1/system-services/) at ${FPRINTD_BIN}; a package
      update of fprintd will overwrite that file, or
    - run ${FPRINTD_BIN} as root from your init system.
  Also make sure a polkit agent / D-Bus system bus is running.

EOF
  fi
}

installed_status() {
  local pid
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet fprintd; then
    pid="$(systemctl show -p MainPID --value fprintd)"
    if [[ -n "$pid" && -r "/proc/${pid}/maps" ]]; then
      if grep -q 'libfprint-2' "/proc/${pid}/maps" 2>/dev/null; then
        info "Active fprintd mappings:"
        grep 'libfprint-2' "/proc/${pid}/maps" | awk '{print "    " $6}' | sort -u
      fi
    fi
  fi
}

pam_hint() {
  case "$FAMILY" in
    debian) echo "    sudo pam-auth-update --enable fprintd" ;;
    fedora) echo "    sudo authselect enable-feature with-fingerprint && sudo authselect apply-changes" ;;
    suse)   echo "    sudo pam-config -a --fprintd" ;;
    arch)   echo "    Add 'auth sufficient pam_fprintd.so' as the first auth line of the PAM
    service you want (for example /etc/pam.d/sudo or system-local-login)." ;;
    *)      echo "    Add 'auth sufficient pam_fprintd.so' to the PAM services you want." ;;
  esac
}

post_install() {
  cat <<EOF

============================================================================
Installed.

NEXT STEP (this performs the one-time sensor pairing):
    fprintd-enroll -f right-index-finger "\$USER"

Then verify:
    fprintd-verify -f right-index-finger "\$USER"

If polkit has no agent (TTY/SSH), run the client as root:
    sudo fprintd-enroll -f right-index-finger "\$USER"

Pairing replaces any existing pairing on the sensor, including a Windows
Hello pairing. The Windows pairing cannot be exported to Linux.

Fingerprint login for sudo / the login prompt (GNOME and KDE lock screens talk
to fprintd directly and need nothing extra):
$(pam_hint)

List prints:
    fprintd-list "\$USER"

Logs:
    sudo journalctl -u fprintd -b --no-pager | tail -50
    sudo systemctl status fprintd --no-pager

Uninstall:
    sudo $0 --uninstall

Full guide: README-synaptics-06cb-00d4.md
============================================================================
EOF
}

do_install() {
  require_root

  if [[ "$FAMILY" == "nixos" ]]; then
    die "NixOS is not supported by this script: it installs into /usr/local and /etc, which NixOS does not use. Package the same libfprint fork and fprintd patch with Nix (overlay/overrideAttrs) instead."
  fi

  if ! sensor_present && [[ ${FORCE} -ne 1 ]]; then
    die "Sensor ${SENSOR_ID} not found. Connect it, or use --force if you are preparing offline."
  fi

  if [[ ${INSTALL_DEPS} -eq 1 ]]; then
    maybe_install_deps
  fi

  if ! fprintd_pkg_present; then
    warn "fprintd is not installed. Install your distro's fprintd package first (D-Bus policy, polkit rules, clients, PAM module): $(runtime_pkg_hint)"
  fi

  check_tools || { print_deps_help; exit 1; }
  check_pc_modules "${PRE_PC[@]}" || { print_deps_help; exit 1; }
  check_versions || die "A required version is too old for the sources being built (see the messages above)."

  clone_libfprint
  patch_libfprint_id_table
  build_libfprint
  find_libfprint_pc

  check_pc_modules "${FPRINTD_PC[@]}" || {
    warn "fprintd build dependencies are missing."
    print_deps_help
    exit 1
  }

  clone_fprintd
  apply_fprintd_patch
  build_fprintd
  install_daemon
  installed_status

  if ! pam_module_present; then
    warn "pam_fprintd.so was not found. Install the fprintd PAM package for login integration: $(runtime_pkg_hint)"
  fi

  post_install
}

do_uninstall() {
  require_root
  info "Removing systemd drop-in"
  rm -f "$DROPIN_FILE"
  rmdir "$DROPIN_DIR" 2>/dev/null || true

  info "Removing patched fprintd"
  rm -f "$FPRINTD_BIN"

  info "Removing private libfprint"
  rm -rf "$PRIVATE_LIB"

  if has_systemd; then
    systemctl daemon-reload
    systemctl restart fprintd 2>/dev/null || true
  fi

  cat <<'EOF'

Uninstalled the driver and patched daemon.

Pairing data and prints were left in /var/lib/fprint on purpose. Remove them
only if you want a fresh start (the sensor itself remains paired; Windows will
re-pair it when you use Windows Hello):

    sudo rm -rf /var/lib/fprint/0-persistent/synatlsmoc
    sudo rm -rf "/var/lib/fprint/${USER}/synatlsmoc"

Headers installed under /usr/local/include/libfprint-2 are harmless and were
left in place.
EOF
}

main() {
  load_os_release
  case "$MODE" in
    check)     run_checks ;;
    printdeps) print_deps_help ;;
    uninstall) do_uninstall ;;
    install)   do_install ;;
  esac
}

main
