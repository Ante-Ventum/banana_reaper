#!/usr/bin/env bash
# installer
set -euo pipefail

# Debian's `su` (without "-") may leave /usr/sbin out of PATH: sshd, ufw, nginx live there.
export PATH="/usr/local/sbin:/usr/sbin:/sbin:${PATH}"

readonly MIN_CPU_CORES=1
# MemTotal на VPS "512 МБ" ~ 460-490 MiB (часть памяти занимает ядро/гипервизор),
# поэтому порог ниже номинала.
readonly MIN_RAM_MB=400
readonly MIN_DISK_FREE_GB=5

# Цвета только если вывод идёт в терминал (не в pipe/лог) и не задан NO_COLOR.
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  CYAN='\033[0;36m'
  BOLD='\033[1m'
  NC='\033[0m'
else
  RED='' GREEN='' YELLOW='' CYAN='' BOLD='' NC=''
fi

info()  { printf '%b\n' "${CYAN}[*]${NC} $*"; }
ok()    { printf '%b\n' "${GREEN}[ok]${NC} $*"; }
warn()  { printf '%b\n' "${YELLOW}[!]${NC} $*"; }
fail()  { printf '%b\n' "${RED}[x]${NC} $*" >&2; }

die() {
  fail "$*"
  exit 1
}

# Stage gate: wait for Enter so the user can read output before the next step.
# Usage: pause                 or  pause "SSH hardening"
pause() {
  local next="${1:-}"
  if [[ -n "$next" ]]; then
    printf '\n%b Next: %s\n' "${CYAN}[*]${NC}" "$next"
  fi
  printf '%b Press Enter to continue, Ctrl+C to abort. %b' "${BOLD}" "${NC}"
  # Ошибку открытия /dev/tty гасим, чтобы не было двух сообщений подряд.
  if ! { IFS= read -r _ </dev/tty; } 2>/dev/null; then
    printf '\n'
    die "No TTY. Run the installer interactively."
  fi
}

# --- probes -----------------------------------------------------------------

require_root() {
  (( EUID == 0 )) || die "Run as root (e.g. 'sudo -i' or 'sudo bash install.sh')."
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

collect_os() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VERSION_ID="${VERSION_ID:-unknown}"
    OS_PRETTY="${PRETTY_NAME:-$OS_ID $OS_VERSION_ID}"
  else
    OS_ID="unknown"
    OS_VERSION_ID="unknown"
    OS_PRETTY="$(uname -s) $(uname -r)"
  fi
  OS_KERNEL="$(uname -r)"
  OS_ARCH="$(uname -m)"
}

collect_cpu() {
  local cores model=""

  cores="$(nproc --all 2>/dev/null || true)"
  if [[ ! "$cores" =~ ^[0-9]+$ ]]; then
    cores="$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || true)"
  fi
  [[ "$cores" =~ ^[0-9]+$ ]] || cores=0
  CPU_CORES="$cores"

  # awk/pipe возвращают 0 даже при пустом результате, поэтому проверяем
  # значение, а не код возврата. Цепочка: x86 -> lscpu -> ARM ("Model"/"Hardware").
  model="$(awk -F': *' '/^model name/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"
  if [[ -z "$(trim "$model")" ]]; then
    model="$(lscpu 2>/dev/null | awk -F': *' '/^Model name/ {print $2; exit}' || true)"
  fi
  if [[ -z "$(trim "$model")" ]]; then
    model="$(awk -F': *' '/^(Model|Hardware)/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"
  fi
  model="$(trim "$model")"
  CPU_MODEL="${model:-unknown}"
}

# MemTotal is in kB.
collect_ram() {
  local mem_kb
  mem_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  RAM_MB="$((mem_kb / 1024))"
}

# Root filesystem size and free space in GiB (1024^3).
collect_disk() {
  local total_kb avail_kb
  read -r total_kb avail_kb < <(df -Pk / | awk 'NR==2 {print $2, $4}')
  DISK_TOTAL_GB="$((total_kb / 1024 / 1024))"
  DISK_FREE_GB="$((avail_kb / 1024 / 1024))"
  DISK_SRC="$(df -P / | awk 'NR==2 {print $1}')"
}

print_probe() {
  printf '\n%b\n' "${BOLD}Server inventory${NC}"
  printf '  OS:          %s\n' "$OS_PRETTY"
  printf '  ID / ver:    %s %s\n' "$OS_ID" "$OS_VERSION_ID"
  printf '  Kernel:      %s (%s)\n' "$OS_KERNEL" "$OS_ARCH"
  printf '  CPU:         %s x %s\n' "$CPU_CORES" "$CPU_MODEL"
  printf '  RAM:         %s MiB\n' "$RAM_MB"
  printf '  Disk /:      %s GiB total, %s GiB free (%s)\n' \
    "$DISK_TOTAL_GB" "$DISK_FREE_GB" "$DISK_SRC"
  printf '\n'
}

# --- requirements -----------------------------------------------------------

os_supported() {
  case "$OS_ID:$OS_VERSION_ID" in
    debian:12|debian:13) return 0 ;;
    *) return 1 ;;
  esac
}

# [TAG] This machine:[fact] Supported TAG:[need]  /  BUT need supported TAG:[need]
report_check() {
  local tag="$1" actual="$2" required="$3"
  if [[ "$4" -eq 0 ]]; then
    ok "[${tag}] This machine:[${actual}] Supported ${tag}:[${required}]"
    return 0
  fi
  fail "[${tag}] This machine:[${actual}] BUT need supported ${tag}:[${required}]"
  return 1
}

check_ge() {
  local tag="$1" actual="$2" required="$3" unit="${4:-}"
  local unit_suffix=""
  [[ -n "$unit" ]] && unit_suffix=" ${unit}"
  if (( actual >= required )); then
    report_check "$tag" "${actual}${unit_suffix}" ">= ${required}${unit_suffix}" 0
  else
    report_check "$tag" "${actual}${unit_suffix}" ">= ${required}${unit_suffix}" 1
  fi
}

readonly OS_ALLOWED="Debian 12/13"
readonly ARCH_ALLOWED="x86_64"

check_requirements() {
  local errors=0

  printf '%b\n' "${BOLD}Minimum requirements${NC}"

  if os_supported; then
    report_check "OS" "$OS_PRETTY" "$OS_ALLOWED" 0
  else
    report_check "OS" "$OS_PRETTY" "$OS_ALLOWED" 1 || true
    errors=$((errors + 1))
  fi

  if [[ "$OS_ARCH" == "x86_64" || "$OS_ARCH" == "amd64" ]]; then
    report_check "ARCH" "$OS_ARCH" "$ARCH_ALLOWED" 0
  else
    report_check "ARCH" "$OS_ARCH" "$ARCH_ALLOWED" 1 || true
    errors=$((errors + 1))
  fi

  check_ge "CPU" "$CPU_CORES" "$MIN_CPU_CORES" || errors=$((errors + 1))
  check_ge "RAM" "$RAM_MB" "$MIN_RAM_MB" "MiB" || errors=$((errors + 1))
  check_ge "DISK" "$DISK_FREE_GB" "$MIN_DISK_FREE_GB" "GiB" || errors=$((errors + 1))

  printf '\n'
  if (( errors > 0 )); then
    die "Requirements not met ($errors check(s) failed)."
  fi
  ok "All minimum requirements passed."
}

# --- software installation --------------------------------------------------

# Needed by the instruction (nginx + certbot + ufw stages, openssl for keys/checks).
readonly -a REQUIRED_PKGS=(curl ca-certificates openssl nginx certbot ufw)
# Convenience tools from the instruction; safe to drop from the list.
readonly -a EXTRA_PKGS=(mc htop)

# nginx 1.25.1+ supports the standalone "http2 on;" directive.
readonly NGINX_HTTP2_ON_MIN="1.25.1"

# Non-interactive apt: no debconf/conffile prompts (e.g. sshd_config during
# upgrade keeps the local version), waits up to 2 min for a busy dpkg lock.
apt_get() {
  DEBIAN_FRONTEND=noninteractive apt-get -y -q \
    -o DPkg::Lock::Timeout=120 \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold \
    "$@"
}

pkg_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
}

update_system() {
  info "apt update"
  apt_get update || die "apt update failed. Check network/DNS and apt sources."
  info "apt upgrade"
  apt_get upgrade || die "apt upgrade failed."
  if [[ -f /var/run/reboot-required ]]; then
    warn "Reboot recommended (kernel/libc updated). Do it after this block, before enabling the proxy."
  fi
}

install_packages() {
  local pkg
  local -a to_install=()

  for pkg in "${REQUIRED_PKGS[@]}" "${EXTRA_PKGS[@]}"; do
    if pkg_installed "$pkg"; then
      ok "already installed: ${pkg}"
    else
      to_install+=("$pkg")
    fi
  done

  if (( ${#to_install[@]} == 0 )); then
    ok "All packages are already installed."
    return 0
  fi

  info "Installing: ${to_install[*]}"
  apt_get install "${to_install[@]}" || die "Package installation failed."
}

# true if $1 >= $2 (dotted versions)
version_ge() {
  [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

verify_installed() {
  local cmd missing=0

  printf '\n%b\n' "${BOLD}Installed software${NC}"
  for cmd in curl openssl nginx certbot ufw; do
    if command -v "$cmd" >/dev/null 2>&1; then
      ok "${cmd}: $(command -v "$cmd")"
    else
      fail "${cmd}: not found"
      missing=$((missing + 1))
    fi
  done
  (( missing == 0 )) || die "Some required commands are missing ($missing)."

  # Used by the nginx config stage: pick "http2 on;" vs "listen ... ssl http2;".
  NGINX_VERSION="$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9][0-9.]*\).*|\1|p' || true)"
  if [[ -z "$NGINX_VERSION" ]]; then
    NGINX_HTTP2_ON=0
    warn "Could not detect nginx version; will use 'listen ... ssl http2;' (works everywhere)."
  elif version_ge "$NGINX_VERSION" "$NGINX_HTTP2_ON_MIN"; then
    NGINX_HTTP2_ON=1
    ok "nginx ${NGINX_VERSION}: 'http2 on;' directive is supported"
  else
    NGINX_HTTP2_ON=0
    ok "nginx ${NGINX_VERSION}: use 'listen ... ssl http2;' ('http2 on;' is not supported)"
  fi

  if systemctl is-active --quiet nginx 2>/dev/null; then
    ok "nginx service is running"
  else
    warn "nginx service is not running (port 80 busy?). Check: systemctl status nginx; ss -tlnp | grep ':80'"
  fi

  info "ufw is installed but NOT enabled yet (firewall and SSH are configured in a later block)."
}

# --- ssh + firewall ---------------------------------------------------------
#
# Safe order (the old SSH port stays open until the new one is confirmed):
#   1. backup /etc/ssh and /etc/ufw
#   2. ufw rules for old + new SSH ports, 80, 443 (ufw not enabled yet)
#   3. sshd drop-in: old + new ports, restart, check that both listen
#   4. ufw enable
#   5. YOU open a second session on the new port and confirm
#   6. yes -> sshd only on the new port, old ufw rules removed
#      no  -> full rollback

readonly SSHD_DROPIN="/etc/ssh/sshd_config.d/00-installer.conf"
readonly BACKUP_ROOT="/root/installer-backup"
# Not allowed for SSH: web ports and the local nginx backend used by REALITY.
readonly -a RESERVED_PORTS=(80 443 8443)

SSH_STAGE_DIRTY=0
BACKUP_DIR=""
UFW_WAS_ACTIVE=0
SSH_PORT=""
SSH_HARDEN=0
SESSION_PORT=""
declare -a CURRENT_SSH_PORTS=()

# ask "prompt" [default] -> prints the answer. The prompt itself goes to the terminal.
ask() {
  local prompt="$1" default="${2:-}" ans=""
  if [[ -n "$default" ]]; then
    printf '%b %s [%s]: ' "${CYAN}[?]${NC}" "$prompt" "$default" >/dev/tty
  else
    printf '%b %s: ' "${CYAN}[?]${NC}" "$prompt" >/dev/tty
  fi
  if ! IFS= read -r ans </dev/tty; then
    printf '\n' >/dev/tty
    die "No TTY. Run the installer interactively."
  fi
  printf '%s' "${ans:-$default}"
}

in_array() {
  local needle="$1" x
  shift
  for x in "$@"; do
    if [[ "$x" == "$needle" ]]; then
      return 0
    fi
  done
  return 1
}

# sorted unique numbers on one line: "22 58525"
join_sorted() {
  printf '%s\n' "$@" | sort -un | tr '\n' ' ' | sed 's/ $//'
}

port_in_use() {
  [[ -n "$(ss -H -tln "sport = :$1" 2>/dev/null)" ]]
}

# Random port below the ephemeral range (32768+), so it never clashes with outgoing connections.
random_free_port() {
  local p i
  for i in {1..50}; do
    p="$(shuf -i 10000-32000 -n 1)"
    if ! port_in_use "$p"; then
      printf '%s' "$p"
      return 0
    fi
  done
  return 1
}

sshd_effective() {
  sshd -T 2>/dev/null | awk -v k="$1" '$1 == k {print $2}'
}

effective_ssh_ports() {
  sshd_effective port | sort -un | tr '\n' ' ' | sed 's/ $//'
}

preflight_ssh() {
  command -v sshd >/dev/null 2>&1 || die "sshd not found: openssh-server is not installed."
  command -v ufw  >/dev/null 2>&1 || die "ufw not found."
  command -v ss   >/dev/null 2>&1 || die "ss not found (package iproute2)."
  command -v shuf >/dev/null 2>&1 || die "shuf not found (package coreutils)."
  systemctl cat ssh.service >/dev/null 2>&1 || die "systemd unit ssh.service not found."

  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    die "ssh.socket activation is in use: the Port directive would be ignored. Disable it first: systemctl disable --now ssh.socket && systemctl enable --now ssh.service"
  fi

  mkdir -p /etc/ssh/sshd_config.d
  if ! grep -qiE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config; then
    die "/etc/ssh/sshd_config has no 'Include /etc/ssh/sshd_config.d/*.conf'; a drop-in would be ignored."
  fi
}

detect_ssh_ports() {
  local p sc="${SSH_CONNECTION:-}"
  CURRENT_SSH_PORTS=()
  while read -r p; do
    if [[ "$p" =~ ^[0-9]+$ ]]; then
      CURRENT_SSH_PORTS+=("$p")
    fi
  done < <(sshd_effective port | sort -un)
  if (( ${#CURRENT_SSH_PORTS[@]} == 0 )); then
    CURRENT_SSH_PORTS=(22)
  fi

  # SSH_CONNECTION = "client_ip client_port server_ip server_port"
  SESSION_PORT=""
  if [[ -n "$sc" ]]; then
    SESSION_PORT="${sc##* }"
  fi
  if ! [[ "$SESSION_PORT" =~ ^[0-9]+$ ]]; then
    SESSION_PORT=""
  fi
}

choose_ssh_port() {
  local def ans
  def="$(random_free_port)" || die "Could not find a free random port."
  info "Current sshd port(s): ${CURRENT_SSH_PORTS[*]}"
  info "Enter a new port (1024-65535), or a current port to keep it."
  while :; do
    ans="$(ask "SSH port" "$def")"
    if in_array "$ans" "${CURRENT_SSH_PORTS[@]}"; then
      SSH_PORT="$ans"
      break
    fi
    if ! [[ "$ans" =~ ^[1-9][0-9]{3,4}$ ]] || (( ans < 1024 || ans > 65535 )); then
      warn "Enter a number from 1024 to 65535."
      continue
    fi
    if in_array "$ans" "${RESERVED_PORTS[@]}"; then
      warn "Port ${ans} is reserved (web / local nginx backend)."
      continue
    fi
    if port_in_use "$ans"; then
      warn "Port ${ans} is already in use by another service."
      continue
    fi
    SSH_PORT="$ans"
    break
  done
}

# Offers key-only login, but only if the login user already has authorized keys.
choose_hardening() {
  local user="${SUDO_USER:-root}" home keys ans count
  SSH_HARDEN=0

  if [[ "$(sshd_effective passwordauthentication)" == "no" ]]; then
    info "Password login is already disabled."
    return 0
  fi

  home="$(getent passwd "$user" | cut -d: -f6 || true)"
  keys="${home}/.ssh/authorized_keys"
  if [[ -n "$home" && -s "$keys" ]]; then
    count="$(grep -cE '^(ssh-|ecdsa-|sk-)' "$keys" || true)"
    info "Found ${count:-0} public key(s) in ${keys}."
    ans="$(ask "Disable SSH password login, keys only? (y/n)" "n")"
    if [[ "${ans,,}" == y* ]]; then
      SSH_HARDEN=1
      warn "The new-port test below also proves your key works. Test with the key, not the password."
    fi
  else
    info "No authorized_keys for '${user}': password login stays enabled."
    info "(Add a key first with 'ssh-copy-id' from your computer, then re-run to disable passwords.)"
  fi
}

backup_config() {
  BACKUP_DIR="${BACKUP_ROOT}/$(date +%Y%m%d-%H%M%S)"
  mkdir -p -m 700 "$BACKUP_ROOT" "$BACKUP_DIR"
  cp -a /etc/ssh "${BACKUP_DIR}/ssh"
  if [[ -d /etc/ufw ]]; then
    cp -a /etc/ufw "${BACKUP_DIR}/ufw"
  fi
  if [[ -f /etc/default/ufw ]]; then
    cp -a /etc/default/ufw "${BACKUP_DIR}/default-ufw"
  fi
  ok "Backup: ${BACKUP_DIR}"
}

# Active "Port" lines elsewhere would ADD ports to ours. Comment them out (backup exists).
disable_other_port_lines() {
  local f
  for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
    if [[ -f "$f" && "$f" != "$SSHD_DROPIN" ]]; then
      if grep -qiE '^[[:space:]]*Port[[:space:]]' "$f"; then
        sed -i -E 's/^([[:space:]]*Port[[:space:]].*)$/# disabled by installer: \1/I' "$f"
        info "Commented out Port line(s) in ${f}"
      fi
    fi
  done
}

write_sshd_dropin() {
  local p
  {
    printf '# Managed by installer. Delete this file and restart ssh to revert.\n'
    for p in "$@"; do
      printf 'Port %s\n' "$p"
    done
    if (( SSH_HARDEN == 1 )); then
      printf 'PasswordAuthentication no\n'
      printf 'KbdInteractiveAuthentication no\n'
      printf 'PubkeyAuthentication yes\n'
    fi
  } > "$SSHD_DROPIN"
  chmod 644 "$SSHD_DROPIN"
}

# apply_sshd PORT...  -> write drop-in, validate, check the EFFECTIVE config, restart, check listeners.
# Always call inside `if`: returns non-zero on any problem (set -e is not active there).
apply_sshd() {
  local want got p i
  write_sshd_dropin "$@" || return 1
  sshd -t || return 1

  want="$(join_sorted "$@")"
  got="$(effective_ssh_ports)"
  if [[ "$got" != "$want" ]]; then
    warn "Effective sshd ports are [${got}], expected [${want}]."
    return 1
  fi
  if (( SSH_HARDEN == 1 )) && [[ "$(sshd_effective passwordauthentication)" != "no" ]]; then
    warn "PasswordAuthentication is still enabled in the effective config."
    return 1
  fi

  systemctl restart ssh || return 1

  for p in "$@"; do
    for i in 1 2 3 4 5 6 7 8 9 10; do
      if port_in_use "$p"; then
        break
      fi
      sleep 0.5
    done
    if ! port_in_use "$p"; then
      warn "sshd is not listening on port ${p}."
      return 1
    fi
  done
  return 0
}

ufw_status_active() {
  local st
  st="$(LC_ALL=C ufw status 2>/dev/null || true)"
  [[ "$st" == "Status: active"* ]]
}

# ufw_apply_rules SSH_PORT...  (adds 80/443 as well). Defaults only if ufw was inactive.
ufw_apply_rules() {
  local p
  if (( UFW_WAS_ACTIVE == 0 )); then
    ufw default deny incoming >/dev/null || return 1
    ufw default allow outgoing >/dev/null || return 1
  fi
  for p in "$@" 80 443; do
    ufw allow "${p}/tcp" >/dev/null || return 1
  done
}

ufw_close_old_ports() {
  local p
  for p in "${CURRENT_SSH_PORTS[@]}" ${SESSION_PORT:+"$SESSION_PORT"}; do
    if [[ "$p" != "$SSH_PORT" ]] && ! in_array "$p" "${RESERVED_PORTS[@]}"; then
      ufw --force delete allow "${p}/tcp" >/dev/null 2>&1 || true
    fi
  done
}

rollback_ssh_ufw() {
  warn "Rolling back SSH/firewall changes..."
  if [[ -d "${BACKUP_DIR}/ssh" ]]; then
    cp -a "${BACKUP_DIR}/ssh/." /etc/ssh/
    if [[ ! -e "${BACKUP_DIR}/ssh/sshd_config.d/00-installer.conf" ]]; then
      rm -f "$SSHD_DROPIN"
    fi
    systemctl restart ssh || warn "Could not restart ssh; run 'systemctl restart ssh' manually."
  fi
  if (( UFW_WAS_ACTIVE == 0 )); then
    ufw --force reset >/dev/null 2>&1 || true
    ok "ufw disabled and reset (it was inactive before)."
  else
    warn "ufw was already active: rules added by the installer were left in place (check 'ufw status')."
  fi
  SSH_STAGE_DIRTY=0
}

ssh_stage_exit() {
  local rc=$?
  if (( rc != 0 && SSH_STAGE_DIRTY == 1 )); then
    printf '\n'
    warn "Stopped in the middle of the SSH/firewall stage. Backup: ${BACKUP_DIR}"
    warn "sshd may listen on old AND new ports. Check: ss -tlnp | grep sshd ; ufw status"
  fi
}

configure_ssh_and_firewall() {
  local cur_joined port_changes need_ssh server_ip login_user ans p _a _b
  local -a transition_ports allow_ports

  trap ssh_stage_exit EXIT

  preflight_ssh
  detect_ssh_ports
  choose_ssh_port
  choose_hardening

  UFW_WAS_ACTIVE=0
  if ufw_status_active; then
    UFW_WAS_ACTIVE=1
  fi

  cur_joined="$(join_sorted "${CURRENT_SSH_PORTS[@]}")"
  port_changes=0
  if [[ "$cur_joined" != "$SSH_PORT" ]]; then
    port_changes=1
  fi
  need_ssh=$(( port_changes || SSH_HARDEN ))

  mapfile -t transition_ports < <(printf '%s\n' "${CURRENT_SSH_PORTS[@]}" "$SSH_PORT" | sort -un)
  allow_ports=("${transition_ports[@]}")
  if [[ -n "$SESSION_PORT" ]] && ! in_array "$SESSION_PORT" "${allow_ports[@]}"; then
    allow_ports+=("$SESSION_PORT")
  fi

  printf '\n%b\n' "${BOLD}Plan${NC}"
  if (( port_changes )); then
    printf '  SSH port:        %s -> %s (old stays open until you confirm)\n' "$cur_joined" "$SSH_PORT"
  else
    printf '  SSH port:        %s (unchanged)\n' "$SSH_PORT"
  fi
  if (( SSH_HARDEN )); then
    printf '  Password login:  disabled (keys only)\n'
  else
    printf '  Password login:  unchanged\n'
  fi
  if (( UFW_WAS_ACTIVE )); then
    printf '  ufw:             already active; adding allow tcp %s, 80, 443\n' "${allow_ports[*]}"
  else
    printf '  ufw:             deny incoming, allow tcp %s, 80, 443\n' "${allow_ports[*]}"
  fi
  printf '\n'

  pause "Apply changes (backup goes to ${BACKUP_ROOT})"

  backup_config
  SSH_STAGE_DIRTY=1

  if (( port_changes )); then
    disable_other_port_lines
  fi

  info "ufw: adding rules"
  if ! ufw_apply_rules "${allow_ports[@]}"; then
    rollback_ssh_ufw
    die "ufw rules failed. Rolled back."
  fi

  if (( need_ssh )); then
    info "sshd: applying config (old and new ports stay open)"
    if ! apply_sshd "${transition_ports[@]}"; then
      rollback_ssh_ufw
      die "Could not apply the sshd config. Rolled back."
    fi
  fi

  info "ufw: enabling"
  if ! ufw --force enable >/dev/null; then
    rollback_ssh_ufw
    die "Could not enable ufw. Rolled back."
  fi

  if (( need_ssh )); then
    read -r _a _b server_ip _ <<<"${SSH_CONNECTION:-}" || true
    if [[ -z "${server_ip:-}" ]]; then
      server_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    server_ip="${server_ip:-<server-ip>}"
    login_user="${SUDO_USER:-root}"

    printf '\n%b\n' "${BOLD}Check the new SSH login before continuing${NC}"
    printf '  Keep THIS session open. In a NEW terminal run:\n\n'
    printf '    ssh -p %s %s@%s\n\n' "$SSH_PORT" "$login_user" "$server_ip"
    printf '  If your hosting panel has its own firewall / security group, open TCP %s there too.\n\n' "$SSH_PORT"

    ans="$(ask "Type 'yes' once the NEW login works (anything else rolls everything back)")"
    if [[ "$ans" != "yes" ]]; then
      rollback_ssh_ufw
      die "Rolled back to the previous SSH/firewall state."
    fi

    if (( port_changes )); then
      info "sshd: closing old port(s)"
      if ! apply_sshd "$SSH_PORT"; then
        rollback_ssh_ufw
        die "Could not finalize the sshd config. Rolled back."
      fi
      ufw_close_old_ports
    fi
  fi

  SSH_STAGE_DIRTY=0
  trap - EXIT

  ok "sshd listens on: $(effective_ssh_ports)"
  printf '\n'
  ufw status || true
  printf '\n'
  if (( port_changes )); then
    info "Reconnect next time with: ssh -p ${SSH_PORT} ${SUDO_USER:-root}@<server-ip>"
  fi
  ok "SSH and firewall configured."
}

main() {
  require_root
  collect_os
  collect_cpu
  collect_ram
  collect_disk
  print_probe
  check_requirements
  pause "System update and package installation (${REQUIRED_PKGS[*]} ${EXTRA_PKGS[*]})"
  update_system
  install_packages
  verify_installed
  pause "SSH port change and firewall (ufw)"
  configure_ssh_and_firewall
}

main "$@"
