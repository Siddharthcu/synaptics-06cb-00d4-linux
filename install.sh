#!/usr/bin/env bash
#
# Build and install the Synaptics 06cb:00d4 (Tudor match-in-sensor)
# fingerprint driver on Linux using the vojtapl/libfprint fork and a patched
# fprintd.
#
# Tested on openSUSE Tumbleweed. See README-synaptics-06cb-00d4.md for the
# full explanation, the manual procedure and troubleshooting.
#
# WARNING: the first enrollment pairs the sensor. This replaces any existing
# pairing (for example the Windows Hello pairing) and cannot be undone from
# Linux. Do not run this on a dual-boot machine whose Windows fingerprints you
# still need.
#
# Usage:
#   ./install-synaptics-06cb-00d4.sh --check
#   sudo ./install-synaptics-06cb-00d4.sh
#   sudo ./install-synaptics-06cb-00d4.sh --uninstall

set -euo pipefail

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
Usage: install-synaptics-06cb-00d4.sh [options]

Options:
  --check          Only run read-only checks (tools, dependencies, sensor).
  --install-deps   Install build dependencies with the distro package manager.
  --uninstall      Remove the installed daemon, private library and drop-in.
  --force          Continue even if the 06cb:00d4 sensor is not detected.
  -h, --help       Show this help.

Environment:
  WORKDIR          Build directory (default: /tmp/synaptics-06cb-00d4)
  FPRINTD_TAG      fprintd tag to build (default: v1.94.5)
  LIBFPRINT_REPO   libfprint fork URL
  FPRINTD_REPO     fprintd repository URL

The script never enrolls or pairs by itself. Enrollment (which performs the
one-time pairing write) is left to you, after the install, with fprintd-enroll.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) MODE="check" ;;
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

load_os_release() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
  fi
  OS_LABEL="${PRETTY_NAME:-unknown distro}"
  OS_KEYS="${ID:-} ${ID_LIKE:-}"
}

deps_command() {
  case " ${OS_KEYS} " in
    *opensuse*|*suse*)
      echo "zypper install -y gcc meson ninja pkg-config git glib2-devel libgusb-devel libopenssl-devel dbus-1-devel polkit-devel systemd-devel gettext-tools"
      ;;
    *debian*|*ubuntu*)
      echo "apt-get update && apt-get install -y build-essential meson ninja-build pkg-config git libglib2.0-dev libgusb-dev libssl-dev libdbus-1-dev libpolkit-gobject-1-dev libsystemd-dev gettext"
      ;;
    *fedora*|*rhel*|*centos*)
      echo "dnf install -y gcc meson ninja-build pkgconf-pkg-config git glib2-devel libgusb-devel openssl-devel dbus-devel polkit-devel systemd-devel gettext-devel"
      ;;
    *arch*|*manjaro*)
      echo "pacman -S --needed --noconfirm base-devel meson ninja git glib2 libgusb openssl dbus polkit systemd gettext"
      ;;
    *)
      echo ""
      ;;
  esac
}

sensor_present() {
  if command -v lsusb >/dev/null 2>&1; then
    lsusb -d "${SENSOR_ID}" 2>/dev/null | grep -qi "${SENSOR_ID}"
  else
    grep -qi "^${SENSOR_PID}$" /sys/bus/usb/devices/*/idProduct 2>/dev/null
  fi
}

check_tools() {
  local missing=()
  local t
  for t in meson ninja gcc pkg-config git python3; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    warn "Missing build tools: ${missing[*]}"
    return 1
  fi
  return 0
}

# pkg-config module names used by the two projects
PRE_PC=(glib-2.0 gio-unix-2.0 gusb openssl)
FPRINTD_PC=(glib-2.0 gio-2.0 gio-unix-2.0 gmodule-2.0 polkit-gobject-1 dbus-1 libsystemd)

check_pc_modules() {
  local missing=()
  local m
  for m in "$@"; do
    pkg-config --exists "$m" 2>/dev/null || missing+=("$m")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    warn "Missing pkg-config modules: ${missing[*]}"
    return 1
  fi
  return 0
}

print_deps_help() {
  local cmd
  cmd="$(deps_command)"
  if [[ -n "$cmd" ]]; then
    printf 'Install them with:\n\n  sudo %s\n\n' "$cmd"
  else
    printf 'Install the development packages for: glib2, gio, libgusb, openssl,\n'
    printf 'dbus, polkit, systemd and gettext with your package manager.\n\n'
  fi
}

maybe_install_deps() {
  local cmd
  cmd="$(deps_command)"
  [[ -n "$cmd" ]] || die "Unknown distro for automatic dependency installation."
  require_root
  info "Installing build dependencies: ${cmd}"
  # shellcheck disable=SC2086
  bash -c "$cmd"
}

run_checks() {
  load_os_release
  info "Distribution: ${OS_LABEL}"
  local ok=0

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
    print_deps_help
    ok=1
  fi

  if check_pc_modules "${PRE_PC[@]}"; then
    info "libfprint build dependencies present."
  else
    print_deps_help
    ok=1
  fi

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

  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    if systemctl list-unit-files fprintd.service 2>/dev/null | grep -q '^fprintd\.service'; then
      info "fprintd.service unit present."
    else
      warn "fprintd.service unit not found; install your distro's fprintd package (D-Bus policy, clients and PAM module)."
      ok=1
    fi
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

  if find /usr/lib /usr/lib64 /lib /lib64 -name 'pam_fprintd.so' 2>/dev/null | grep -q .; then
    info "PAM module pam_fprintd.so present."
  else
    warn "pam_fprintd.so not found; install your distro's fprintd-pam/libpam-fprintd package for login integration."
  fi

  return "$ok"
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
  ninja -C "$build"
  ninja -C "$build" install
}

find_libfprint_pc() {
  LIBFPRINT_PC="$(find "$PRIVATE_LIB" -name 'libfprint-2.pc' -print -quit 2>/dev/null || true)"
  [[ -n "$LIBFPRINT_PC" ]] || die "libfprint-2.pc not found under ${PRIVATE_LIB}; install failed?"
  LIBFPRINT_PCDIR="$(dirname "$LIBFPRINT_PC")"
  LIBFPRINT_LIBDIR="$(PKG_CONFIG_PATH="$LIBFPRINT_PCDIR" pkg-config --variable=libdir libfprint-2)"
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
    command -v curl >/dev/null 2>&1 || die "Patch not found next to this script and curl is unavailable. Download fprintd-load-store-persistent-data-from-device.patch from the synaTudorMiS project and place it next to this script."
    info "Downloading fprintd persistent-data patch"
    curl -fsSL "$PATCH_URL" -o "$patch" || die "Could not download the patch. Download fprintd-load-store-persistent-data-from-device.patch manually and place it next to this script."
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
      -Dsystemd=true \
      -Dc_link_args="-Wl,-rpath,${LIBFPRINT_LIBDIR}"
  ninja -C "$FPRINTD_BUILD"
}

install_daemon() {
  info "Installing patched fprintd to ${FPRINTD_BIN}"
  install -Dm755 "${FPRINTD_BUILD}/src/fprintd" "$FPRINTD_BIN"

  info "Installing systemd drop-in ${DROPIN_FILE}"
  mkdir -p "$DROPIN_DIR"
  cat > "$DROPIN_FILE" <<EOF
[Service]
ExecStart=
ExecStart=${FPRINTD_BIN}
Environment=LD_LIBRARY_PATH=${LIBFPRINT_LIBDIR}
EOF

  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl unmask --runtime fprintd 2>/dev/null || true
    systemctl daemon-reload
    if pgrep -x fprintd >/dev/null 2>&1 && ! systemctl is-active --quiet fprintd; then
      warn "A fprintd process is running outside systemd. Stop it (sudo pkill -x fprintd) and run: sudo systemctl restart fprintd"
    else
      systemctl restart fprintd 2>/dev/null || systemctl start fprintd 2>/dev/null || true
      systemctl status fprintd --no-pager -n 8 || true
    fi
  else
    warn "systemd not running. Start ${FPRINTD_BIN} with LD_LIBRARY_PATH=${LIBFPRINT_LIBDIR} from your init system."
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
  load_os_release

  if ! sensor_present && [[ ${FORCE} -ne 1 ]]; then
    die "Sensor ${SENSOR_ID} not found. Connect it, or use --force if you are preparing offline."
  fi

  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    if ! systemctl list-unit-files fprintd.service 2>/dev/null | grep -q '^fprintd\.service'; then
      warn "fprintd.service is not installed. Install your distro's fprintd package first (it provides the D-Bus policy, clients and PAM module)."
    fi
  fi

  if [[ ${INSTALL_DEPS} -eq 1 ]]; then
    maybe_install_deps
  fi

  check_tools || { print_deps_help; exit 1; }
  check_pc_modules "${PRE_PC[@]}" || { print_deps_help; exit 1; }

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

  if ! find /usr/lib /usr/lib64 /lib /lib64 -name 'pam_fprintd.so' 2>/dev/null | grep -q .; then
    warn "pam_fprintd.so was not found. Install the fprintd PAM package for login integration."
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

  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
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
  case "$MODE" in
    check)
      run_checks
      ;;
    uninstall)
      do_uninstall
      ;;
    install)
      do_install
      ;;
  esac
}

main
