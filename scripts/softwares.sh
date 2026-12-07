#!/usr/bin/env bash
# Ubuntu workstation bootstrapper
# Interactive, repeatable, and safe to run again.

# If first_initialize is already false, stop without closing the terminal.
if [[ ${first_initialize:-} != true ]]; then
  if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
    return 0
  else
    exit 0
  fi
fi

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_NAME="$(basename "$0")"
readonly LOG_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/ubuntu-bootstrap/install-$(date +%Y%m%d-%H%M%S).log"
readonly KUBECTL_CHANNEL="stable"

mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1

if [[ -t 1 ]]; then
  readonly RED=$'\033[0;31m' GREEN=$'\033[0;32m' YELLOW=$'\033[0;33m'
  readonly BLUE=$'\033[0;34m' BOLD=$'\033[1m' RESET=$'\033[0m'
else
  readonly RED='' GREEN='' YELLOW='' BLUE='' BOLD='' RESET=''
fi

info()    { printf '%s[INFO]%s %s\n' "$BLUE" "$RESET" "$*"; }
success() { printf '%s[ OK ]%s %s\n' "$GREEN" "$RESET" "$*"; }
warn()    { printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$*"; }
error()   { printf '%s[FAIL]%s %s\n' "$RED" "$RESET" "$*" >&2; }
die()     { error "$*"; exit 1; }

on_error() {
  local rc=$?
  error "Command failed at line $1: $2 (exit $rc)"
  error "Review the log: $LOG_FILE"
  exit "$rc"
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR

require_ubuntu() {
  [[ ${EUID:-$(id -u)} -ne 0 ]] || die "Run this script as a normal user, not as root. It uses sudo when needed."
  [[ -r /etc/os-release ]] || die "Cannot identify the operating system."
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ ${ID:-} == ubuntu ]] || die "This script supports Ubuntu only. Detected: ${PRETTY_NAME:-unknown}."

  case "$(dpkg --print-architecture)" in
    amd64) ARCH=amd64; K9S_ARCH=amd64 ;;
    arm64) ARCH=arm64; K9S_ARCH=arm64 ;;
    *) die "Unsupported architecture: $(dpkg --print-architecture)" ;;
  esac
  readonly ARCH K9S_ARCH
}

ensure_sudo() {
  info "Requesting sudo access once..."
  sudo -v
  (while true; do sudo -n true; sleep 50; kill -0 "$PPID" 2>/dev/null || exit; done) &
  SUDO_KEEPALIVE_PID=$!
  trap 'kill "${SUDO_KEEPALIVE_PID:-}" 2>/dev/null || true' EXIT
}

install_prerequisites() {
  info "Installing common prerequisites..."
  sudo apt-get update
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
    ca-certificates curl wget gpg jq software-properties-common pipx snapd
  sudo install -m 0755 -d /etc/apt/keyrings
}

snap_version() {
  local package=$1
  snap list "$package" 2>/dev/null | awk 'NR == 2 { print $2 }'
}

version_of() {
  case "$1" in
    helm) helm version --short 2>/dev/null || true ;;
    kubectl) kubectl version --client --output=yaml 2>/dev/null | awk '/gitVersion:/{print $2; exit}' || true ;;
    docker) docker --version 2>/dev/null || true ;;
    python3) python3 --version 2>/dev/null || true ;;
    ansible) ansible --version 2>/dev/null | head -n1 || true ;;
    terraform) terraform version 2>/dev/null | head -n1 || true ;;
    k9s) k9s version --short 2>/dev/null | head -n1 || k9s version 2>/dev/null | head -n1 || true ;;
    vscode) code --version 2>/dev/null | head -n1 || true ;;
    whatsapp) snap_version whatsapp-desktop-linux || true ;;
    telegram) snap_version telegram-desktop || true ;;
    chrome) google-chrome --version 2>/dev/null || true ;;
    zoom) dpkg-query -W -f='${Version}' zoom 2>/dev/null || true ;;
    copyq) dpkg-query -W -f='${Version}' copyq 2>/dev/null || true ;;
    flameshot) dpkg-query -W -f='${Version}' flameshot 2>/dev/null || true ;;
    libreoffice) dpkg-query -W -f='${Version}' libreoffice 2>/dev/null || true ;;
  esac
}

apt_install_latest() {
  # apt-get install upgrades installed packages and installs missing packages.
  # Do not use --only-upgrade: it exits successfully even when a package is absent.
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
}

install_helm() {
  local key=/tmp/helm.asc expected="DDF78C3E6EBB2D2CC223C95C62BA89D07698DBC6" actual
  curl -fsSL https://packages.buildkite.com/helm-linux/helm-debian/gpgkey -o "$key"
  actual=$(gpg --import --import-options=show-only --with-colons "$key" | awk -F: '$1=="fpr"{print $10; exit}')
  [[ $actual == "$expected" ]] || die "Unexpected Helm repository key fingerprint: $actual"
  sudo rm -f /etc/apt/sources.list.d/helm-stable-debian.list /usr/share/keyrings/helm.gpg
  sudo install -m 0644 "$key" /etc/apt/keyrings/helm.asc
  cat <<'EOF' | sudo tee /etc/apt/sources.list.d/helm-stable-debian.sources >/dev/null
Types: deb
URIs: https://packages.buildkite.com/helm-linux/helm-debian/any/
Suites: any
Components: main
Signed-By: /etc/apt/keyrings/helm.asc
EOF
  sudo apt-get update
  apt_install_latest helm
}

install_kubectl() {
  local version binary checksum
  version=$(curl -fsSL "https://dl.k8s.io/release/${KUBECTL_CHANNEL}.txt")
  binary=$(mktemp); checksum=$(mktemp)
  curl -fsSL "https://dl.k8s.io/release/${version}/bin/linux/${ARCH}/kubectl" -o "$binary"
  curl -fsSL "https://dl.k8s.io/release/${version}/bin/linux/${ARCH}/kubectl.sha256" -o "$checksum"
  echo "$(cat "$checksum")  $binary" | sha256sum --check --status || die "kubectl checksum verification failed."
  sudo install -o root -g root -m 0755 "$binary" /usr/local/bin/kubectl
  rm -f "$binary" "$checksum"
}

install_docker() {
  # Do not silently remove conflicting runtimes because that can be destructive.
  local conflicts=()
  for p in docker.io docker-compose docker-compose-v2 docker-doc podman-docker containerd runc; do
    dpkg-query -W -f='${db:Status-Abbrev}' "$p" 2>/dev/null | grep -q '^ii' && conflicts+=("$p") || true
  done
  ((${#conflicts[@]} == 0)) || die "Docker conflicts installed: ${conflicts[*]}. Remove/migrate them explicitly, then rerun."

  sudo install -m 0755 -d /etc/apt/keyrings
  sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  sudo chmod a+r /etc/apt/keyrings/docker.asc
  # shellcheck disable=SC1091
  . /etc/os-release
  cat <<EOF | sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: ${UBUNTU_CODENAME:-$VERSION_CODENAME}
Components: stable
Architectures: $ARCH
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  sudo apt-get update
  apt_install_latest docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

  command -v docker >/dev/null 2>&1 || {
    error "Docker packages completed but the docker command was not found."
    return 1
  }
  dpkg-query -W -f='${db:Status-Abbrev}' docker-ce 2>/dev/null | grep -q '^ii' || {
    error "docker-ce is not installed after the APT operation."
    return 1
  }

  if systemctl list-unit-files docker.service >/dev/null 2>&1; then
    sudo systemctl enable --now docker
  else
    error "Docker was installed but docker.service was not found."
    return 1
  fi

  if getent group docker >/dev/null 2>&1 && ! id -nG "$USER" | tr ' ' '\n' | grep -qx docker; then
    sudo usermod -aG docker "$USER"
    warn "Added $USER to the docker group. Log out and back in before using Docker without sudo."
  fi
}

install_python3() { apt_install_latest python3 python3-pip python3-venv; }

install_ansible() {
  # pipx avoids modifying Ubuntu's system-managed Python environment.
  pipx ensurepath >/dev/null
  if pipx list --short 2>/dev/null | grep -q '^ansible '; then
    pipx upgrade ansible
  else
    pipx install --include-deps ansible
  fi
}

install_terraform() {
  curl -fsSL https://apt.releases.hashicorp.com/gpg | \
    sudo gpg --dearmor --yes -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
  # shellcheck disable=SC1091
  . /etc/os-release
  cat <<EOF | sudo tee /etc/apt/sources.list.d/hashicorp.list >/dev/null
deb [arch=$ARCH signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com ${UBUNTU_CODENAME:-$VERSION_CODENAME} main
EOF
  sudo apt-get update
  apt_install_latest terraform
}

install_k9s() {
  local api url deb
  api=$(curl -fsSL https://api.github.com/repos/derailed/k9s/releases/latest)
  url=$(jq -r --arg arch "$K9S_ARCH" '.assets[] | select(.name == ("k9s_linux_" + $arch + ".deb")) | .browser_download_url' <<<"$api" | head -n1)
  [[ -n $url && $url != null ]] || die "Could not locate the latest K9s .deb for $K9S_ARCH."
  deb=$(mktemp --suffix=.deb)
  curl -fsSL "$url" -o "$deb"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "$deb"
  rm -f "$deb"
}

install_vscode() {
  sudo snap install code --classic 2>/dev/null || sudo snap refresh code --classic
}
install_whatsapp() {
  local version
  warn "whatsapp-desktop-linux is a third-party client, not an official Meta application."

  if snap list whatsapp-desktop-linux >/dev/null 2>&1; then
    version=$(snap_version whatsapp-desktop-linux)
    info "Current WhatsApp Desktop Linux version: ${version:-unknown}"
    sudo snap refresh whatsapp-desktop-linux
  else
    sudo snap install whatsapp-desktop-linux
  fi

  version=$(snap_version whatsapp-desktop-linux)
  [[ -n $version ]] || {
    error "WhatsApp Desktop Linux was not found after the Snap operation."
    return 1
  }
  success "WhatsApp Desktop Linux version: $version"
}
install_telegram() {
  sudo snap install telegram-desktop 2>/dev/null || sudo snap refresh telegram-desktop
}
install_chrome() {
  [[ $ARCH == amd64 ]] || die "Google Chrome's Ubuntu .deb is only supported here on amd64."
  local deb; deb=$(mktemp --suffix=.deb)
  curl -fsSL https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb -o "$deb"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "$deb"
  rm -f "$deb"
}
install_copyq() { apt_install_latest copyq; }
install_flameshot() { apt_install_latest flameshot; }
install_libreoffice() { apt_install_latest libreoffice; }

install_zoom() {
  [[ $ARCH == amd64 ]] || die "Zoom's Ubuntu .deb is only supported here on amd64."
  local deb; deb=$(mktemp --suffix=.deb)
  curl -fsSL https://zoom.us/client/latest/zoom_amd64.deb -o "$deb"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "$deb"
  rm -f "$deb"
}

readonly -a ITEMS=(helm kubectl docker python3 ansible terraform k9s vscode whatsapp telegram chrome zoom copyq flameshot libreoffice)
declare -A LABELS=(
  [helm]="Helm" [kubectl]="kubectl" [docker]="Docker Engine + Compose"
  [python3]="Python 3" [ansible]="Ansible (pipx)" [terraform]="Terraform"
  [k9s]="K9s" [vscode]="Visual Studio Code" [whatsapp]="WhatsApp Desktop Linux (community)"
  [telegram]="Telegram Desktop" [chrome]="Google Chrome" [zoom]="Zoom"
  [copyq]="CopyQ" [flameshot]="Flameshot" [libreoffice]="LibreOffice"
)
declare -A SELECTED=()
declare -a SUCCEEDED=() FAILED=()
ACTION="install"

choose_action() {
  clear 2>/dev/null || true
  printf '%sUbuntu workstation setup%s\n\n' "$BOLD" "$RESET"
  printf '  1) Install or update software\n'
  printf '  2) Uninstall software\n'
  printf '  q) Quit\n\n'

  local answer
  while true; do
    read -r -p '> ' answer
    case "${answer,,}" in
      1|i|install) ACTION="install"; return ;;
      2|u|uninstall|remove) ACTION="uninstall"; return ;;
      q|quit) exit 0 ;;
      *) warn "Enter 1, 2, or q." ;;
    esac
  done
}

remove_apt_packages() {
  local installed=() package
  for package in "$@"; do
    dpkg-query -W -f='${db:Status-Abbrev}' "$package" 2>/dev/null | grep -q '^ii' && installed+=("$package") || true
  done
  ((${#installed[@]} > 0)) || return 0
  sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y "${installed[@]}"
}

remove_helm()      { remove_apt_packages helm; }
remove_kubectl()   {
  remove_apt_packages kubectl
  [[ ! -e /usr/local/bin/kubectl ]] || sudo rm -f /usr/local/bin/kubectl
}
remove_docker()    {
  remove_apt_packages docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  warn "Docker packages were removed. Images, containers, volumes, and /var/lib/docker were preserved."
}
remove_python3()   {
  remove_apt_packages python3-pip python3-venv
  warn "The Python 3 interpreter was preserved because Ubuntu system tools may depend on it."
}
remove_ansible()   {
  if pipx list --short 2>/dev/null | grep -q '^ansible '; then
    pipx uninstall ansible
  elif python3 -m pip show ansible >/dev/null 2>&1; then
    python3 -m pip uninstall -y ansible
  fi
}
remove_terraform() { remove_apt_packages terraform; }
remove_k9s()       {
  remove_apt_packages k9s
  [[ ! -e /usr/local/bin/k9s ]] || sudo rm -f /usr/local/bin/k9s
}
remove_vscode()    { snap list code >/dev/null 2>&1 && sudo snap remove code || true; }
remove_whatsapp()  { snap list whatsapp-desktop-linux >/dev/null 2>&1 && sudo snap remove whatsapp-desktop-linux || true; }
remove_telegram()  { snap list telegram-desktop >/dev/null 2>&1 && sudo snap remove telegram-desktop || true; }
remove_chrome()    { remove_apt_packages google-chrome-stable; }
remove_zoom()      { remove_apt_packages zoom; }
remove_copyq()     { remove_apt_packages copyq; }
remove_flameshot() { remove_apt_packages flameshot; }
remove_libreoffice() { remove_apt_packages libreoffice; }

print_menu() {
  clear 2>/dev/null || true
  printf '%sUbuntu workstation setup%s\n' "$BOLD" "$RESET"
  if [[ $ACTION == install ]]; then
    printf 'Choose software to install or update. Press d when finished.\n\n'
  else
    printf 'Choose installed software to uninstall. Press d when finished.\n\n'
  fi
  local i item mark version
  for i in "${!ITEMS[@]}"; do
    item=${ITEMS[$i]}; mark=' '
    [[ ${SELECTED[$item]:-0} == 1 ]] && mark='x'
    version=$(version_of "$item")
    [[ -z $version ]] && version='-'
    printf ' %2d) [%s] %-34s %s\n' "$((i+1))" "$mark" "${LABELS[$item]}" "$version"
  done
  printf '\n a) Select all    n) Select none    d) Done    q) Quit\n'
}

choose_items() {
  local answer index item
  while true; do
    print_menu
    read -r -p '> ' answer
    case "${answer,,}" in
      a) for item in "${ITEMS[@]}"; do SELECTED[$item]=1; done ;;
      n) SELECTED=() ;;
      d) break ;;
      q) exit 0 ;;
      ''|*[!0-9]*) warn "Enter a number, a, n, d, or q."; sleep 1 ;;
      *)
        index=$((answer-1))
        if ((index >= 0 && index < ${#ITEMS[@]})); then
          item=${ITEMS[$index]}
          [[ ${SELECTED[$item]:-0} == 1 ]] && unset 'SELECTED[$item]' || SELECTED[$item]=1
        else
          warn "Invalid item number."; sleep 1
        fi
        ;;
    esac
  done
  ((${#SELECTED[@]} > 0)) || die "Nothing selected."
}

confirm_selection() {
  printf '\n%sSelected action:%s %s\n' "$BOLD" "$RESET" "$ACTION"
  printf '%sSelected software:%s\n' "$BOLD" "$RESET"
  local item
  for item in "${ITEMS[@]}"; do
    [[ ${SELECTED[$item]:-0} == 1 ]] && printf '  - %s\n' "${LABELS[$item]}"
  done
  if [[ $ACTION == install ]]; then
    printf '\nInstalled items will be checked and upgraded using their managed source.\n'
  else
    printf '\nPackages will be removed, but user configuration and application data will be preserved.\n'
    printf 'Docker data in /var/lib/docker will also be preserved.\n'
  fi
  read -r -p 'Continue? [y/N] ' answer
  [[ ${answer,,} == y || ${answer,,} == yes ]] || exit 0
}

validate_installed() {
  local item=$1

  case "$item" in
    helm)      command -v helm >/dev/null 2>&1 && helm version --short >/dev/null 2>&1 ;;
    kubectl)   command -v kubectl >/dev/null 2>&1 && kubectl version --client >/dev/null 2>&1 ;;
    docker)    command -v docker >/dev/null 2>&1 && docker --version >/dev/null 2>&1 && docker compose version >/dev/null 2>&1 ;;
    python3)   command -v python3 >/dev/null 2>&1 && python3 --version >/dev/null 2>&1 ;;
    ansible)   command -v ansible >/dev/null 2>&1 && ansible --version >/dev/null 2>&1 ;;
    terraform) command -v terraform >/dev/null 2>&1 && terraform version >/dev/null 2>&1 ;;
    k9s)       command -v k9s >/dev/null 2>&1 && k9s version >/dev/null 2>&1 ;;
    vscode)    command -v code >/dev/null 2>&1 ;;
    whatsapp)  snap list whatsapp-desktop-linux >/dev/null 2>&1 ;;
    telegram)  snap list telegram-desktop >/dev/null 2>&1 ;;
    chrome)    command -v google-chrome >/dev/null 2>&1 ;;
    zoom)      dpkg-query -W -f='${db:Status-Abbrev}' zoom 2>/dev/null | grep -q '^ii' ;;
    copyq)     command -v copyq >/dev/null 2>&1 ;;
    flameshot) command -v flameshot >/dev/null 2>&1 ;;
    libreoffice) command -v libreoffice >/dev/null 2>&1 ;;
    *)         return 1 ;;
  esac
}

run_selected_actions() {
  local item before after
  for item in "${ITEMS[@]}"; do
    [[ ${SELECTED[$item]:-0} == 1 ]] || continue
    before=$(version_of "$item")
    if [[ $ACTION == uninstall ]]; then
      if [[ -z $before ]]; then
        info "${LABELS[$item]} is not installed; skipping."
        SUCCEEDED+=("${LABELS[$item]} (already absent)")
        continue
      fi
      info "Uninstalling ${LABELS[$item]} (current: $before)..."
      if "remove_$item"; then
        after=$(version_of "$item")
        if [[ -n $after && $item != python3 ]]; then
          error "${LABELS[$item]} still appears to be installed: $after"
          FAILED+=("${LABELS[$item]}")
        else
          success "${LABELS[$item]} removed."
          SUCCEEDED+=("${LABELS[$item]}")
        fi
      else
        error "Failed to uninstall ${LABELS[$item]}. Continuing."
        FAILED+=("${LABELS[$item]}")
      fi
    else
      info "Installing/updating ${LABELS[$item]}${before:+ (current: $before)}..."
      if "install_$item" && validate_installed "$item"; then
        after=$(version_of "$item")
        success "${LABELS[$item]}: ${after:-installed}"
        SUCCEEDED+=("${LABELS[$item]}")
      else
        error "${LABELS[$item]} installation or validation failed. Continuing with the next selection."
        FAILED+=("${LABELS[$item]}")
      fi
    fi
  done
}

mark_initialization_complete() {
  # Preserve compatibility with your existing main.sh flag, but only after the run succeeds.
  local config_dir=${COUSTOM_CONFIGURATION_DIR:-${CUSTOM_CONFIGURATION_DIR:-}}
  if [[ ${first_initialize:-true} == true && -n $config_dir && -f $config_dir/main.sh && ${#FAILED[@]} -eq 0 ]]; then
    sed -i 's/^export first_initialize=true$/export first_initialize=false/' "$config_dir/main.sh"
    success "Marked first_initialize=false in $config_dir/main.sh"
  fi
}

summary() {
  printf '\n%sSummary%s\n' "$BOLD" "$RESET"
  printf '  Successful: %d\n' "${#SUCCEEDED[@]}"
  printf '  Failed:     %d\n' "${#FAILED[@]}"
  ((${#FAILED[@]} == 0)) || printf '  Failed items: %s\n' "${FAILED[*]}"
  printf '  Log: %s\n' "$LOG_FILE"
  ((${#FAILED[@]} == 0))
}

main() {
  require_ubuntu
  choose_action
  choose_items
  confirm_selection
  ensure_sudo
  if [[ $ACTION == install ]]; then
    install_prerequisites
  fi
  run_selected_actions
  [[ $ACTION != install ]] || mark_initialization_complete
  summary
}

main "$@"
