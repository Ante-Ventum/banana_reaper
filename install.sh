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

# --- nginx + certificate + stub site ----------------------------------------
#
# Order (same as the instruction):
#   nginx on :80 -> Let's Encrypt (webroot) -> nginx re-configured for self-steal
#   (HTTPS only on 127.0.0.1:8443) -> stub site -> checks.
# Port 443 stays free for Xray (next block).

readonly CERTBOT_ROOT="/var/www/certbot"
readonly RENEWAL_HOOK="/etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh"

DOMAIN=""
LE_EMAIL=""
SITE_BRAND=""
SITE_ROOT=""
NGINX_CONF=""
CERT_DIR=""
NGINX_BACKUP_DIR=""
HAS_IPV6=0

domain_valid() {
  local re='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}$'
  [[ "$1" =~ $re ]] && [[ ! "$1" =~ ^[0-9.]+$ ]]
}

email_valid() {
  local re='^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'
  [[ "$1" =~ $re ]]
}

# example-site.com -> "Example Site"
default_brand() {
  local label="${DOMAIN%%.*}" word out=""
  label="${label//-/ }"
  for word in $label; do
    out+="${word^} "
  done
  printf '%s' "${out% }"
}

choose_site_params() {
  local ans re='^[A-Za-z0-9][A-Za-z0-9 ._-]{0,39}$'

  while :; do
    ans="$(ask "Domain (its A record must point to this server)")"
    ans="${ans,,}"
    if domain_valid "$ans"; then
      DOMAIN="$ans"
      break
    fi
    warn "Enter a valid domain such as example.com (for IDN use the xn-- form)."
  done

  while :; do
    ans="$(ask "E-mail for Let's Encrypt expiry notices (empty = none)")"
    if [[ -z "$ans" ]]; then
      LE_EMAIL=""
      warn "No e-mail: you will not get certificate expiry warnings."
      break
    fi
    if email_valid "$ans"; then
      LE_EMAIL="$ans"
      break
    fi
    warn "Enter a valid e-mail or leave it empty."
  done

  while :; do
    ans="$(ask "Name shown on the stub site" "$(default_brand)")"
    if [[ "$ans" =~ $re ]]; then
      SITE_BRAND="$ans"
      break
    fi
    warn "Use up to 40 ASCII letters, digits, spaces, dots or hyphens (you can edit the HTML later)."
  done

  SITE_ROOT="/var/www/${DOMAIN}"
  NGINX_CONF="/etc/nginx/conf.d/${DOMAIN}.conf"
  CERT_DIR="/etc/letsencrypt/live/${DOMAIN}"
}

preflight_nginx() {
  local cmd port owner ufw_out
  for cmd in nginx certbot curl openssl ss ip getent; do
    command -v "$cmd" >/dev/null 2>&1 || die "'${cmd}' not found. Run the package installation block first."
  done

  for port in 80 8443; do
    owner="$(ss -H -tlnp "sport = :${port}" 2>/dev/null || true)"
    if [[ -n "$owner" && "$owner" != *nginx* ]]; then
      die "Port ${port} is used by another service: ${owner}"
    fi
  done

  if [[ -e /proc/net/if_inet6 ]]; then
    HAS_IPV6=1
  fi

  if ufw_status_active; then
    ufw_out="$(LC_ALL=C ufw status 2>/dev/null || true)"
    if ! grep -qE '^80(/tcp)?[[:space:]]+ALLOW' <<<"$ufw_out"; then
      warn "ufw is active but port 80 does not look allowed: certificate issuance will fail."
    fi
  fi
}

# --- DNS --------------------------------------------------------------------

detect_public_ipv4() {
  local url ip
  for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip="$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s' "$ip"
      return 0
    fi
  done
  return 1
}

# true if any word of $1 is also a word of $2
lists_intersect() {
  local a b
  for a in $1; do
    for b in $2; do
      if [[ "$a" == "$b" ]]; then
        return 0
      fi
    done
  done
  return 1
}

check_domain_dns() {
  local ans pub server_v4 server_v6 a_rec aaaa_rec problem
  local -a problems

  info "Checking DNS for ${DOMAIN}"
  pub="$(detect_public_ipv4 || true)"
  server_v4="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ' || true)"
  server_v4="${pub:+$pub }${server_v4}"
  server_v6="$(ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | tr 'A-Z' 'a-z' | tr '\n' ' ' || true)"
  if [[ -z "$pub" ]]; then
    warn "Could not detect the public IPv4 via external services; comparing with local addresses only."
  fi

  while :; do
    problems=()
    a_rec="$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ' || true)"
    aaaa_rec="$(getent ahostsv6 "$DOMAIN" 2>/dev/null | awk '{print tolower($1)}' | grep -v '^::ffff:' | sort -u | tr '\n' ' ' || true)"

    if [[ -z "${a_rec// /}" ]]; then
      problems+=("${DOMAIN} has no A record (yet). Create one pointing to this server and wait for DNS to update.")
    elif ! lists_intersect "$a_rec" "$server_v4"; then
      problems+=("A record(s) [${a_rec% }] do not match this server [${server_v4% }]. If you use Cloudflare, switch the record to 'DNS only' (grey cloud).")
    fi
    if [[ -n "${aaaa_rec// /}" ]] && ! lists_intersect "$aaaa_rec" "$server_v6"; then
      problems+=("AAAA record(s) [${aaaa_rec% }] do not point to this server. Let's Encrypt prefers IPv6, so issuance will fail: delete the AAAA record.")
    fi

    if (( ${#problems[@]} == 0 )); then
      ok "DNS: ${DOMAIN} -> ${a_rec% }"
      return 0
    fi

    for problem in "${problems[@]}"; do
      warn "$problem"
    done
    ans="$(ask "Enter = re-check DNS, 'skip' = continue anyway, 'abort' = stop")"
    case "${ans,,}" in
      skip)  warn "Continuing with a DNS mismatch: certificate issuance will probably fail."; return 0 ;;
      abort) die "Aborted by user." ;;
    esac
  done
}

# --- nginx config -----------------------------------------------------------

reload_nginx() {
  if systemctl is-active --quiet nginx 2>/dev/null; then
    systemctl reload nginx
  else
    systemctl restart nginx
  fi
}

# Temporary config: only port 80 (ACME challenge + "ok").
conf_http_only() {
  local v6_80=""
  if (( HAS_IPV6 )); then
    v6_80="    listen [::]:80;"
  fi
  cat <<EOF
# Managed by installer (temporary config for certificate issuance)
server {
    listen 80;
${v6_80}
    server_name ${DOMAIN};
    server_tokens off;

    location /.well-known/acme-challenge/ {
        root ${CERTBOT_ROOT};
    }

    location / {
        return 200 "ok";
    }
}
EOF
}

# Final config: redirect on 80, HTTPS only on 127.0.0.1:8443 (REALITY "dest").
conf_final() {
  local v6_80="" listen_ssl
  if (( HAS_IPV6 )); then
    v6_80="    listen [::]:80;"
  fi
  if (( ${NGINX_HTTP2_ON:-0} )); then
    listen_ssl=$'listen 127.0.0.1:8443 ssl;\n    http2 on;'
  else
    listen_ssl='listen 127.0.0.1:8443 ssl http2;'
  fi
  cat <<EOF
# Managed by installer: self-steal site for REALITY
server {
    listen 80;
${v6_80}
    server_name ${DOMAIN};
    server_tokens off;

    location /.well-known/acme-challenge/ {
        root ${CERTBOT_ROOT};
    }

    location / {
        return 301 https://${DOMAIN}\$request_uri;
    }
}

server {
    ${listen_ssl}
    server_name ${DOMAIN};
    server_tokens off;

    ssl_certificate     ${CERT_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_DIR}/privkey.pem;

    ssl_protocols TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_timeout 1d;
    ssl_session_cache shared:SSL:10m;

    root ${SITE_ROOT};
    index index.html;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
}

# install_nginx_conf GENERATOR -> write, `nginx -t`, reload; on error restore the previous file.
install_nginx_conf() {
  local generator="$1" had_prev=0 prev="" out
  if [[ -f "$NGINX_CONF" ]]; then
    had_prev=1
    prev="$(cat "$NGINX_CONF")"
  fi

  "$generator" > "$NGINX_CONF"

  if ! out="$(nginx -t 2>&1)"; then
    warn "nginx -t failed:"
    printf '%s\n' "$out" >&2
    if (( had_prev )); then
      printf '%s\n' "$prev" > "$NGINX_CONF"
    else
      rm -f "$NGINX_CONF"
    fi
    return 1
  fi
  reload_nginx || return 1
}

backup_nginx() {
  NGINX_BACKUP_DIR="${BACKUP_ROOT}/$(date +%Y%m%d-%H%M%S)-nginx"
  mkdir -p -m 700 "$BACKUP_ROOT" "$NGINX_BACKUP_DIR"
  cp -a /etc/nginx "${NGINX_BACKUP_DIR}/nginx"
  ok "Backup: ${NGINX_BACKUP_DIR}"
}

prepare_dirs() {
  rm -f /etc/nginx/sites-enabled/default
  mkdir -p "$SITE_ROOT" "$CERTBOT_ROOT"
  chown -R www-data:www-data "$SITE_ROOT" "$CERTBOT_ROOT"
}

# --- certificate ------------------------------------------------------------

# Valid and not expiring within 30 days.
cert_valid() {
  [[ -s "${CERT_DIR}/fullchain.pem" ]] \
    && openssl x509 -checkend $((30 * 24 * 3600)) -noout -in "${CERT_DIR}/fullchain.pem" >/dev/null 2>&1
}

# Proves that nginx serves the webroot at the ACME path (the classic 404 mistake).
check_acme_path() {
  local dir="${CERTBOT_ROOT}/.well-known/acme-challenge" token="installer-check" loc pub rc=0
  mkdir -p "$dir"
  printf 'installer-ok' > "${dir}/${token}"
  chmod 644 "${dir}/${token}"

  loc="$(curl -fsS --max-time 10 -H "Host: ${DOMAIN}" "http://127.0.0.1/.well-known/acme-challenge/${token}" 2>/dev/null || true)"
  pub="$(curl -fsS --max-time 10 "http://${DOMAIN}/.well-known/acme-challenge/${token}" 2>/dev/null || true)"
  rm -f "${dir}/${token}"

  if [[ "$loc" != "installer-ok" ]]; then
    fail "nginx does not serve ${CERTBOT_ROOT} at /.well-known/acme-challenge/ (local check)."
    rc=1
  else
    ok "nginx serves the ACME path locally"
    if [[ "$pub" == "installer-ok" ]]; then
      ok "http://${DOMAIN}/ is reachable from this server"
    else
      warn "http://${DOMAIN}/ is not reachable from here (may be NAT hairpin, or port 80 is closed in the hosting panel)."
    fi
  fi
  return "$rc"
}

issue_certificate() {
  local -a args=(certonly --webroot -w "$CERTBOT_ROOT" -d "$DOMAIN" --non-interactive --agree-tos --no-eff-email)
  if [[ -n "$LE_EMAIL" ]]; then
    args+=(-m "$LE_EMAIL")
  else
    args+=(--register-unsafely-without-email)
  fi

  if ! certbot "${args[@]}"; then
    fail "certbot failed. Typical causes:"
    fail "  - Timeout: port 80 is closed in ufw or in the hosting panel firewall"
    fail "  - DNS: A record is wrong, or a stray AAAA record exists"
    fail "  - Rate limit: too many certificates for this domain this week"
    return 1
  fi
  [[ -s "${CERT_DIR}/fullchain.pem" && -s "${CERT_DIR}/privkey.pem" ]] || return 1
}

setup_renewal_hook() {
  mkdir -p "$(dirname "$RENEWAL_HOOK")"
  cat > "$RENEWAL_HOOK" <<'EOF'
#!/bin/sh
systemctl reload nginx
EOF
  chmod +x "$RENEWAL_HOOK"
  ok "Renewal hook: ${RENEWAL_HOOK}"
  if systemctl is-enabled --quiet certbot.timer 2>/dev/null; then
    ok "certbot.timer is enabled (automatic renewal)"
  else
    warn "certbot.timer is not enabled; renewal may not run automatically."
  fi
}

renewal_dry_run() {
  local out
  info "certbot renew --dry-run (can take a minute)"
  if out="$(certbot renew --dry-run --no-random-sleep-on-renew 2>&1)"; then
    ok "Auto-renewal dry run passed"
  else
    warn "Auto-renewal dry run failed (last lines):"
    printf '%s\n' "$out" | tail -n 15
  fi
}

# --- stub site --------------------------------------------------------------

render_stub_site() {
  local tpl logo
  IFS= read -r -d '' tpl <<'HTML' || true
<!DOCTYPE html>
<html lang="ru">
<head>
<!-- installer:stub -->
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>__BRAND__ — скоро запуск</title>
<meta name="description" content="ERP-система __BRAND__: учёт, склад, финансы и аналитика в одном окне. Сайт в разработке.">
<meta name="robots" content="noindex, nofollow">
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 100 100'%3E%3Ctext y='.9em' font-size='90'%3E⚙️%3C/text%3E%3C/svg%3E">
<style>
:root{
  --bg:#f6f8fb; --surface:#ffffff; --text:#0f172a; --muted:#5b6578; --line:#e3e8ef;
  --accent:#2563eb; --accent2:#7c3aed; --accent-text:#ffffff; --glow:rgba(37,99,235,.14);
  color-scheme:light;
}
@media (prefers-color-scheme:dark){
  :root{
    --bg:#0b1020; --surface:#131a2e; --text:#e8ecf6; --muted:#98a2b8; --line:#232c45;
    --accent:#5b8cff; --accent2:#a78bfa; --accent-text:#0b1020; --glow:rgba(91,140,255,.16);
    color-scheme:dark;
  }
}
*{box-sizing:border-box;margin:0}
html{height:100%}
body{
  min-height:100%;display:flex;flex-direction:column;
  font-family:system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;
  background:var(--bg);color:var(--text);line-height:1.55;
  background-image:radial-gradient(60rem 30rem at 50% -10%,var(--glow),transparent 70%);
  padding:env(safe-area-inset-top,0) 0 env(safe-area-inset-bottom,0);
}
header,main,footer{width:100%;max-width:64rem;margin:0 auto;padding:0 1.25rem}
header{padding-top:1.75rem;display:flex;align-items:center;gap:.7rem}
.logo{width:2.25rem;height:2.25rem;border-radius:.65rem;background:linear-gradient(135deg,var(--accent),var(--accent2));display:grid;place-items:center;color:#fff;font-weight:700}
.brand{font-weight:650;letter-spacing:.2px}
.brand span{color:var(--muted);font-weight:500}
main{flex:1;display:flex;flex-direction:column;justify-content:center;padding-top:3rem;padding-bottom:3rem}
.badge{align-self:flex-start;display:inline-flex;align-items:center;gap:.5rem;font-size:.85rem;color:var(--muted);border:1px solid var(--line);background:var(--surface);padding:.35rem .8rem;border-radius:999px}
.dot{width:.5rem;height:.5rem;border-radius:50%;background:var(--accent);animation:pulse 1.8s ease-in-out infinite}
@keyframes pulse{50%{opacity:.35}}
@media (prefers-reduced-motion:reduce){.dot{animation:none}}
h1{font-size:clamp(2rem,6vw,3.6rem);line-height:1.1;letter-spacing:-.02em;margin:1.25rem 0 1rem;max-width:18ch}
h1 em{font-style:normal;background:linear-gradient(90deg,var(--accent),var(--accent2));-webkit-background-clip:text;background-clip:text;color:transparent}
.lead{font-size:clamp(1rem,2.2vw,1.2rem);color:var(--muted);max-width:42rem}
.cta{margin-top:1.75rem;display:flex;flex-wrap:wrap;gap:.75rem}
.btn{display:inline-block;text-decoration:none;font-weight:600;padding:.8rem 1.3rem;border-radius:.7rem;border:1px solid var(--line);color:var(--text);background:var(--surface)}
.btn.primary{background:var(--accent);color:var(--accent-text);border-color:transparent}
.btn:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
.grid{margin-top:3rem;display:grid;gap:1rem;grid-template-columns:repeat(auto-fit,minmax(13rem,1fr))}
.card{background:var(--surface);border:1px solid var(--line);border-radius:1rem;padding:1.2rem}
.card .ico{font-size:1.4rem}
.card h2{font-size:1.02rem;margin:.55rem 0 .3rem}
.card p{font-size:.92rem;color:var(--muted)}
footer{padding-top:1.25rem;padding-bottom:1.75rem;border-top:1px solid var(--line);color:var(--muted);font-size:.85rem;display:flex;flex-wrap:wrap;justify-content:space-between;gap:.5rem}
footer a{color:inherit}
</style>
</head>
<body>
<header>
  <div class="logo" aria-hidden="true">__LOGO__</div>
  <div class="brand">__BRAND__</div>
</header>

<main>
  <div class="badge"><span class="dot" aria-hidden="true"></span>Сайт в разработке</div>
  <h1>ERP-система для вашего <em>бизнеса</em></h1>
  <p class="lead">Мы готовим единую платформу для управления компанией: учёт, склад, продажи, финансы и аналитика в одном окне. Скоро здесь появится личный кабинет и демо-доступ.</p>
  <div class="cta">
    <a class="btn primary" href="mailto:info@__DOMAIN__?subject=Запрос%20по%20ERP">Оставить заявку</a>
    <a class="btn" href="mailto:info@__DOMAIN__">info@__DOMAIN__</a>
  </div>

  <div class="grid">
    <div class="card"><div class="ico" aria-hidden="true">📦</div><h2>Склад и закупки</h2><p>Остатки, поставщики и движение товаров в реальном времени.</p></div>
    <div class="card"><div class="ico" aria-hidden="true">💼</div><h2>Продажи и CRM</h2><p>Клиенты, заказы и счета без разрозненных таблиц.</p></div>
    <div class="card"><div class="ico" aria-hidden="true">📊</div><h2>Финансы и отчёты</h2><p>Прозрачная аналитика и управленческая отчётность.</p></div>
    <div class="card"><div class="ico" aria-hidden="true">🔗</div><h2>Интеграции</h2><p>Подключение к бухгалтерии, банкам и маркетплейсам.</p></div>
  </div>
</main>

<footer>
  <span>© __YEAR__ __BRAND__</span>
  <span>__DOMAIN__</span>
</footer>
</body>
</html>
HTML
  logo="${SITE_BRAND:0:1}"
  logo="${logo^^}"
  tpl="${tpl//__BRAND__/$SITE_BRAND}"
  tpl="${tpl//__LOGO__/$logo}"
  tpl="${tpl//__DOMAIN__/$DOMAIN}"
  tpl="${tpl//__YEAR__/$(date +%Y)}"
  printf '%s\n' "$tpl"
}

# Writes the stub only if there is no index.html, or the existing one is ours.
install_stub_site() {
  local index="${SITE_ROOT}/index.html"
  if [[ -f "$index" ]] && ! grep -q 'installer:stub' "$index"; then
    info "Keeping the existing ${index} (not created by the installer)."
  else
    render_stub_site > "$index"
    ok "Stub site written: ${index}"
  fi
  chown -R www-data:www-data "$SITE_ROOT"
}

# --- checks (instruction, stage 3.6) ----------------------------------------

verify_nginx_site() {
  local fails=0 l80 l8443 res out rd

  printf '\n%b\n' "${BOLD}nginx checks${NC}"

  l80="$(ss -H -tlnp 'sport = :80' 2>/dev/null || true)"
  if [[ "$l80" == *nginx* ]]; then
    ok "nginx listens on :80"
  else
    fail "nginx does not listen on :80"
    fails=$((fails + 1))
  fi

  l8443="$(ss -H -tlnp 'sport = :8443' 2>/dev/null || true)"
  if [[ "$l8443" == *127.0.0.1:8443* && "$l8443" == *nginx* ]]; then
    ok "nginx listens on 127.0.0.1:8443"
  else
    fail "nginx does not listen on 127.0.0.1:8443"
    fails=$((fails + 1))
  fi

  res="$(curl -sS -o /dev/null -w '%{http_code} %{http_version}' --max-time 10 \
    --resolve "${DOMAIN}:8443:127.0.0.1" "https://${DOMAIN}:8443/" 2>&1 || true)"
  if [[ "$res" == "200 2" ]]; then
    ok "https://${DOMAIN}:8443/ -> HTTP/2 200 (certificate verified)"
  else
    fail "https://${DOMAIN}:8443/ failed, got: ${res}"
    fails=$((fails + 1))
  fi

  out="$(openssl s_client -connect 127.0.0.1:8443 -servername "$DOMAIN" -tls1_3 -alpn h2 </dev/null 2>/dev/null || true)"
  if [[ "$out" == *TLSv1.3* && "$out" == *"ALPN protocol: h2"* ]]; then
    ok "TLS 1.3 with ALPN h2 on 127.0.0.1:8443"
  else
    fail "TLS 1.3 / ALPN h2 not confirmed on 127.0.0.1:8443 (REALITY needs both)"
    fails=$((fails + 1))
  fi

  rd="$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 10 \
    -H "Host: ${DOMAIN}" http://127.0.0.1/ 2>&1 || true)"
  if [[ "$rd" == "301 https://${DOMAIN}/"* ]]; then
    ok "http://${DOMAIN}/ redirects to https"
  else
    fail "port 80 redirect check failed, got: ${rd}"
    fails=$((fails + 1))
  fi

  if (( fails > 0 )); then
    die "${fails} nginx check(s) failed. See: nginx -t ; tail -n 20 /var/log/nginx/error.log"
  fi
  ok "All nginx checks passed."
}

configure_nginx_site() {
  preflight_nginx
  choose_site_params
  check_domain_dns

  printf '\n%b\n' "${BOLD}Plan${NC}"
  printf '  Domain:          %s\n' "$DOMAIN"
  printf '  E-mail:          %s\n' "${LE_EMAIL:-<none>}"
  printf '  Stub site:       %s (%s)\n' "$SITE_BRAND" "$SITE_ROOT"
  printf '  nginx config:    %s\n' "$NGINX_CONF"
  printf '  HTTPS backend:   127.0.0.1:8443 (TLS 1.3, HTTP/2)\n'
  printf '\n'

  pause "Apply: nginx config, certificate for ${DOMAIN}, stub site"

  backup_nginx
  prepare_dirs

  if cert_valid; then
    ok "A valid certificate for ${DOMAIN} already exists: skipping issuance."
  else
    info "nginx: temporary config on port 80"
    install_nginx_conf conf_http_only \
      || die "Could not apply the temporary nginx config. Backup: ${NGINX_BACKUP_DIR}"
    check_acme_path \
      || die "Fix the nginx webroot setup and re-run the installer."
    info "certbot: requesting certificate for ${DOMAIN}"
    issue_certificate \
      || die "Certificate was not issued. Fix the cause above and re-run the installer."
    ok "Certificate issued: ${CERT_DIR}"
  fi

  setup_renewal_hook

  info "nginx: final self-steal config"
  install_nginx_conf conf_final \
    || die "Could not apply the final nginx config (previous one restored). Backup: ${NGINX_BACKUP_DIR}"

  install_stub_site
  verify_nginx_site
  renewal_dry_run

  printf '\n'
  info "Port 443 has no listener yet: the site opens in a browser once Xray is installed (next block)."
  ok "nginx, certificate and stub site are ready."
}

# --- Xray (VLESS + REALITY + XHTTP, self-steal) -----------------------------
#
#   install Xray -> UUID / x25519 / shortIds -> config via jq (tested with
#   `xray run -test`) -> start on :443 -> checks (incl. a real end-to-end proxy
#   test through a temporary local client) -> client link + QR code.
# Secrets are kept in /root/xray-selfsteal (mode 700/600).

readonly XRAY_CONF="/usr/local/etc/xray/config.json"
readonly XRAY_OUT_DIR="/root/xray-selfsteal"
readonly XRAY_INSTALL_URL="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
readonly -a XRAY_PKGS=(jq qrencode unzip)

X_UUID=""
X_PRIV=""
X_PUB=""
X_PATH=""
declare -a X_SIDS=()
XRAY_LINK=""

install_xray_packages() {
  local pkg
  local -a missing=()
  for pkg in "${XRAY_PKGS[@]}"; do
    if ! pkg_installed "$pkg"; then
      missing+=("$pkg")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    info "Installing: ${missing[*]}"
    apt_get install "${missing[@]}" || die "Could not install: ${missing[*]}"
  fi
}

preflight_xray() {
  local owner
  [[ -n "$DOMAIN" ]] || die "Domain is not set: run the nginx block first."
  [[ -s "${CERT_DIR}/fullchain.pem" ]] || die "No certificate in ${CERT_DIR}: run the nginx block first."

  owner="$(ss -H -tlnp 'sport = :8443' 2>/dev/null || true)"
  if [[ "$owner" != *127.0.0.1:8443* ]]; then
    die "nothing listens on 127.0.0.1:8443: REALITY needs the nginx stub site there."
  fi

  owner="$(ss -H -tlnp 'sport = :443' 2>/dev/null || true)"
  if [[ -n "$owner" && "$owner" != *xray* ]]; then
    die "Port 443 is used by another service: ${owner}"
  fi

  if ufw_status_active; then
    owner="$(LC_ALL=C ufw status 2>/dev/null || true)"
    if ! grep -qE '^443(/tcp)?[[:space:]]+ALLOW' <<<"$owner"; then
      warn "ufw is active but port 443 does not look allowed: clients will not connect."
    fi
  fi
}

install_xray() {
  local script ans
  local -a args=(install)

  if command -v xray >/dev/null 2>&1; then
    info "Xray is already installed: $(xray version 2>/dev/null | awk 'NR==1')"
    ans="$(ask "Update to the latest release? (y/n)" "n")"
    if [[ "${ans,,}" != y* ]]; then
      return 0
    fi
  fi

  info "Downloading the official Xray installer (XTLS/Xray-install, branch main)"
  script="$(mktemp)"
  if ! curl -fsSL --max-time 60 -o "$script" "$XRAY_INSTALL_URL"; then
    rm -f "$script"
    die "Could not download ${XRAY_INSTALL_URL} (check outbound access to github.com)."
  fi
  if [[ ! -s "$script" ]] || ! head -n1 "$script" | grep -q '^#!' || ! bash -n "$script"; then
    rm -f "$script"
    die "The downloaded Xray installer does not look like a valid shell script."
  fi

  if [[ -n "${XRAY_VERSION:-}" ]]; then
    args+=(--version "$XRAY_VERSION")
  fi
  if ! bash "$script" "${args[@]}"; then
    rm -f "$script"
    die "Xray installation failed."
  fi
  rm -f "$script"
  command -v xray >/dev/null 2>&1 || die "xray binary not found after installation."
}

# XHTTP needs Xray 24.x or newer.
check_xray_version() {
  local ver major
  ver="$(xray version 2>/dev/null | awk 'NR==1 {print $2}')"
  major="${ver%%.*}"
  if ! [[ "$major" =~ ^[0-9]+$ ]]; then
    warn "Could not parse the Xray version (${ver:-unknown}); continuing."
    return 0
  fi
  if (( major < 24 )); then
    die "Xray ${ver} is too old for XHTTP (need 24.x+). Re-run and choose to update."
  fi
  ok "Xray ${ver}"
}

# --- secrets ----------------------------------------------------------------

valid_uuid()  { [[ "$1" =~ ^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$ ]]; }
valid_key()   { [[ "$1" =~ ^[A-Za-z0-9_-]{43}$ ]]; }
valid_sid()   { [[ "$1" =~ ^[0-9a-f]{16}$ ]]; }
valid_xpath() { [[ "$1" =~ ^/[A-Za-z0-9_-]{4,32}$ ]]; }

generate_secrets() {
  local out i sid

  X_UUID="$(xray uuid 2>/dev/null | tr -d '[:space:]' || true)"
  if ! valid_uuid "$X_UUID"; then
    X_UUID="$(tr 'A-Z' 'a-z' < /proc/sys/kernel/random/uuid)"
  fi

  # Output labels differ between releases:
  #   old: "Private key/Public key"
  #   mid: "PrivateKey/Password"
  #   new: "PrivateKey/Password (PublicKey)/Hash32"
  out="$(xray x25519 2>&1)" || die "'xray x25519' failed."

  X_PRIV="$(awk -F': *' 'tolower($1) ~ /^private ?key$/ {print $2; exit}' <<<"$out" | tr -d '[:space:]')"
  X_PUB="$(awk -F': *' 'tolower($1) ~ /^(public ?key|password( \(publickey\))?)$/ {print $2; exit}' <<<"$out" | tr -d '[:space:]')"

  if ! valid_key "$X_PRIV" || ! valid_key "$X_PUB"; then
    die "Unexpected 'xray x25519' output format (labels: $(awk -F: 'NF>1 {printf "%s;", $1}' <<<"$out"))."
  fi

  X_SIDS=()
  for i in 1 2 3; do
    sid="$(openssl rand -hex 8)"
    X_SIDS+=("$sid")
  done
  X_PATH="/$(openssl rand -hex 4)"
}

save_secrets() {
  mkdir -p -m 700 "$XRAY_OUT_DIR"
  (
    umask 077
    {
      printf 'DOMAIN=%s\n' "$DOMAIN"
      printf 'UUID=%s\n' "$X_UUID"
      printf 'PRIVATE_KEY=%s\n' "$X_PRIV"
      printf 'PUBLIC_KEY=%s\n' "$X_PUB"
      printf 'SHORT_IDS=%s\n' "${X_SIDS[*]}"
      printf 'XHTTP_PATH=%s\n' "$X_PATH"
    } > "${XRAY_OUT_DIR}/secrets.env"
  )
  chmod 600 "${XRAY_OUT_DIR}/secrets.env"
}

# Returns 0 and fills X_* only if the saved file is complete and valid.
load_saved_secrets() {
  local f="${XRAY_OUT_DIR}/secrets.env" k v sid
  [[ -f "$f" ]] || return 1
  X_UUID="" X_PRIV="" X_PUB="" X_PATH=""
  X_SIDS=()
  while IFS='=' read -r k v; do
    case "$k" in
      UUID)        X_UUID="$v" ;;
      PRIVATE_KEY) X_PRIV="$v" ;;
      PUBLIC_KEY)  X_PUB="$v" ;;
      XHTTP_PATH)  X_PATH="$v" ;;
      SHORT_IDS)   read -r -a X_SIDS <<<"$v" ;;
    esac
  done < "$f"

  valid_uuid "$X_UUID" && valid_key "$X_PRIV" && valid_key "$X_PUB" && valid_xpath "$X_PATH" || return 1
  (( ${#X_SIDS[@]} > 0 )) || return 1
  for sid in "${X_SIDS[@]}"; do
    valid_sid "$sid" || return 1
  done
  return 0
}

choose_secrets() {
  local ans
  if load_saved_secrets; then
    info "Found saved Xray secrets: ${XRAY_OUT_DIR}/secrets.env"
    ans="$(ask "Reuse the saved UUID, keys and path? (y = reuse, n = generate new)" "y")"
    if [[ "${ans,,}" == y* ]]; then
      ok "Reusing saved secrets (existing clients keep working)."
      return 0
    fi
    warn "Generating new secrets: existing client links will stop working."
  fi
  generate_secrets
  ok "Generated UUID, x25519 key pair, ${#X_SIDS[@]} shortIds and a random XHTTP path."
}

# --- config -----------------------------------------------------------------

# build_xray_config OUT_FILE TARGET_KEY   (TARGET_KEY = "dest" or "target")
build_xray_config() {
  local out="$1" key="$2" sids
  sids="$(printf '%s\n' "${X_SIDS[@]}" | jq -R . | jq -s .)"
  jq -n \
    --arg uuid "$X_UUID" --arg priv "$X_PRIV" --arg domain "$DOMAIN" \
    --arg path "$X_PATH" --arg key "$key" --argjson sids "$sids" '
    {
      log: {loglevel: "warning"},
      inbounds: [
        {
          listen: "0.0.0.0",
          port: 443,
          protocol: "vless",
          settings: {clients: [{id: $uuid}], decryption: "none"},
          streamSettings: {
            network: "xhttp",
            xhttpSettings: {path: $path, mode: "packet-up"},
            security: "reality",
            realitySettings: (
              {show: false, xver: 0, serverNames: [$domain], privateKey: $priv, shortIds: $sids}
              + {($key): "127.0.0.1:8443"}
            )
          },
          sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}
        }
      ],
      outbounds: [
        {protocol: "freedom", tag: "direct"},
        {protocol: "blackhole", tag: "block"}
      ],
      routing: {
        domainStrategy: "AsIs",
        rules: [
          {type: "field", ip: ["geoip:private"], outboundTag: "block"},
          {type: "field", protocol: ["bittorrent"], outboundTag: "block"}
        ]
      }
    }' > "$out"
}

# Builds the config, validates it with `xray run -test` ("dest" first, then "target"), installs it.
write_xray_config() {
  local tmp cfg key out="" used="" user group
  tmp="$(mktemp -d)"
  cfg="${tmp}/config.json"

  for key in dest target; do
    build_xray_config "$cfg" "$key"
    if out="$(xray run -test -config "$cfg" 2>&1)"; then
      used="$key"
      break
    fi
  done
  if [[ -z "$used" ]]; then
    rm -rf "$tmp"
    fail "xray rejected the generated config:"
    printf '%s\n' "$out" | tail -n 12 >&2
    die "Config validation failed. The existing Xray config was not touched."
  fi
  if [[ "$used" == "target" ]]; then
    info "This Xray release expects 'target' instead of 'dest' (handled)."
  fi

  if [[ -f "$XRAY_CONF" ]]; then
    local bdir="${BACKUP_ROOT}/$(date +%Y%m%d-%H%M%S)-xray"
    mkdir -p -m 700 "$BACKUP_ROOT" "$bdir"
    cp -a "$XRAY_CONF" "${bdir}/config.json"
    ok "Backup of the previous config: ${bdir}/config.json"
  fi

  mkdir -p "$(dirname "$XRAY_CONF")"
  # The config holds the private key: readable only by root and the service's group.
  user="$(systemctl show -p User --value xray 2>/dev/null || true)"
  if [[ -z "$user" || "$user" == "root" ]]; then
    install -m 600 -o root -g root "$cfg" "$XRAY_CONF"
  else
    group="$(id -gn "$user" 2>/dev/null || echo root)"
    install -m 640 -o root -g "$group" "$cfg" "$XRAY_CONF"
  fi
  rm -rf "$tmp"
  ok "Config written and validated: ${XRAY_CONF}"
}

start_xray() {
  local i l443
  systemctl enable xray >/dev/null 2>&1 || warn "Could not enable the xray service for autostart."
  if ! systemctl restart xray; then
    fail "xray failed to start:"
    journalctl -u xray -n 25 --no-pager 2>/dev/null || true
    die "Xray did not start."
  fi
  for i in {1..20}; do
    l443="$(ss -H -tlnp 'sport = :443' 2>/dev/null || true)"
    if [[ "$l443" == *xray* ]]; then
      return 0
    fi
    sleep 0.5
  done
  fail "xray is not listening on :443:"
  journalctl -u xray -n 25 --no-pager 2>/dev/null || true
  die "Xray started but does not listen on port 443."
}

# --- client link / QR -------------------------------------------------------

build_client_link() {
  printf 'vless://%s@%s:443?encryption=none&type=xhttp&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&path=%%2F%s&mode=packet-up#selfsteal-%s' \
    "$X_UUID" "$DOMAIN" "$DOMAIN" "$X_PUB" "${X_SIDS[0]}" "${X_PATH#/}" "$DOMAIN"
}

show_client_info() {
  local link="$1"

  mkdir -p -m 700 "$XRAY_OUT_DIR"
  (
    umask 077
    {
      printf 'Link:\n%s\n\n' "$link"
      printf 'Protocol:    VLESS\n'
      printf 'Address:     %s\nPort:        443\n' "$DOMAIN"
      printf 'UUID:        %s\nFlow:        (empty)\n' "$X_UUID"
      printf 'Transport:   xhttp   Path: %s   Mode: packet-up\n' "$X_PATH"
      printf 'Security:    reality   SNI: %s   Fingerprint: chrome\n' "$DOMAIN"
      printf 'Public key:  %s\n' "$X_PUB"
      printf 'Short IDs:   %s (any one)\n' "${X_SIDS[*]}"
    } > "${XRAY_OUT_DIR}/client.txt"
  )
  chmod 600 "${XRAY_OUT_DIR}/client.txt"

  printf '\n%b\n' "${BOLD}Client connection${NC}"
  printf '  Protocol    VLESS\n'
  printf '  Address     %s\n  Port        443\n' "$DOMAIN"
  printf '  UUID        %s\n  Flow        (empty)\n' "$X_UUID"
  printf '  Transport   xhttp   Path %s   Mode packet-up\n' "$X_PATH"
  printf '  Security    reality   SNI %s   Fingerprint chrome\n' "$DOMAIN"
  printf '  Public key  %s\n' "$X_PUB"
  printf '  Short ID    %s\n' "${X_SIDS[0]}"
  printf '\n%b\n%s\n\n' "${BOLD}Link${NC}" "$link"

  if command -v qrencode >/dev/null 2>&1; then
    printf '%b\n' "${BOLD}QR code${NC} (scan it from the client app; enlarge the terminal if it looks cut off)"
    qrencode -t ansiutf8 -m 2 "$link" || warn "Could not render the QR code in the terminal."
    (
      umask 077
      qrencode -t png -s 8 -m 2 -o "${XRAY_OUT_DIR}/client.png" "$link" 2>/dev/null
    ) || true
  else
    warn "qrencode not found: QR code skipped."
  fi

  printf '\n'
  ok "Saved to ${XRAY_OUT_DIR}: client.txt, client.png (QR), secrets.env"
  warn "The link and files contain your private connection data. Do not post them in chats or repositories."
}

# --- checks -----------------------------------------------------------------

# Runs a temporary local Xray client against the server (127.0.0.1:443) and
# fetches our public IP through it: proves keys, path, REALITY and XHTTP work together.
proxy_self_test() {
  local tmp cfg log port pid i out exp rc=1
  tmp="$(mktemp -d)"
  cfg="${tmp}/client.json"
  log="${tmp}/client.log"

  port=10808
  if port_in_use "$port"; then
    port="$(random_free_port)" || port=10809
  fi

  jq -n \
    --argjson port "$port" --arg uuid "$X_UUID" --arg domain "$DOMAIN" \
    --arg path "$X_PATH" --arg pbk "$X_PUB" --arg sid "${X_SIDS[0]}" '
    {
      log: {loglevel: "warning"},
      inbounds: [{listen: "127.0.0.1", port: $port, protocol: "socks", settings: {auth: "noauth", udp: false}}],
      outbounds: [{
        protocol: "vless",
        settings: {vnext: [{address: "127.0.0.1", port: 443, users: [{id: $uuid, encryption: "none"}]}]},
        streamSettings: {
          network: "xhttp",
          xhttpSettings: {path: $path, mode: "packet-up"},
          security: "reality",
          realitySettings: {serverName: $domain, fingerprint: "chrome", publicKey: $pbk, shortId: $sid}
        }
      }]
    }' > "$cfg"

  xray run -config "$cfg" >"$log" 2>&1 &
  pid=$!

  for i in {1..20}; do
    if port_in_use "$port"; then
      break
    fi
    sleep 0.5
  done

  out="$(curl -fsS --max-time 20 --socks5-hostname "127.0.0.1:${port}" https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || true)"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true

  exp="$(detect_public_ipv4 || true)"
  if [[ "$out" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    if [[ -z "$exp" || "$out" == "$exp" ]]; then
      ok "Proxy works end to end: traffic through VLESS+REALITY+XHTTP exits from ${out}"
      rc=0
    else
      warn "Proxy answered, but the exit IP ${out} differs from this server's ${exp}."
    fi
  else
    warn "End-to-end proxy test failed (no answer through the local client)."
    if [[ -s "$log" ]]; then
      warn "Client log (last lines):"
      tail -n 8 "$log"
    fi
  fi
  rm -rf "$tmp"
  return "$rc"
}

verify_xray() {
  local fails=0 l443 l8443 code

  printf '\n%b\n' "${BOLD}Xray checks${NC}"

  if systemctl is-active --quiet xray 2>/dev/null; then
    ok "xray service is active"
  else
    fail "xray service is not active"
    fails=$((fails + 1))
  fi

  l443="$(ss -H -tlnp 'sport = :443' 2>/dev/null || true)"
  if [[ "$l443" == *xray* ]]; then
    ok "xray listens on :443"
  else
    fail "xray does not listen on :443"
    fails=$((fails + 1))
  fi

  l8443="$(ss -H -tlnp 'sport = :8443' 2>/dev/null || true)"
  if [[ "$l8443" == *127.0.0.1:8443* && "$l8443" == *nginx* ]]; then
    ok "nginx listens on 127.0.0.1:8443"
  else
    fail "nginx does not listen on 127.0.0.1:8443"
    fails=$((fails + 1))
  fi

  # A browser (no REALITY keys) must get the stub site with the real certificate.
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/" 2>&1 || true)"
  if [[ "$code" == "200" ]]; then
    ok "https://${DOMAIN}/ serves the stub site through Xray (certificate verified)"
  else
    fail "https://${DOMAIN}/ via :443 failed, got: ${code}"
    fails=$((fails + 1))
  fi

  if (( fails > 0 )); then
    journalctl -u xray -n 20 --no-pager 2>/dev/null || true
    die "${fails} Xray check(s) failed. See: journalctl -u xray -e ; tail -n 20 /var/log/nginx/error.log"
  fi

  proxy_self_test || warn "The server side looks fine; verify with a real client (see the link below)."
}

configure_xray() {
  preflight_xray
  install_xray_packages
  install_xray
  check_xray_version
  choose_secrets
  save_secrets
  write_xray_config
  info "Starting Xray"
  start_xray
  verify_xray
  XRAY_LINK="$(build_client_link)"
  show_client_info "$XRAY_LINK"
  ok "Xray is configured."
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
  pause "nginx, Let's Encrypt certificate and stub site"
  configure_nginx_site
  pause "Xray: install, keys, config, start, client link and QR code"
  configure_xray
}

main "$@"
