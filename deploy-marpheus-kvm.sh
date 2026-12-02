#!/bin/bash
# Marpheus KVM Orchestration Platform - Automated Deployment Script
# For Debian 13 (Trixie) Minimal
# Run as root or with sudo

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok() { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err() { echo -e "${RED}[ERR]${NC} $*"; }

require_root() {
  if [[ $EUID -ne 0 ]]; then
    log_err "This script must be run as root (sudo ./deploy-marpheus-kvm.sh)"
    exit 1
  fi
}

check_debian() {
  if ! grep -q "Debian" /etc/os-release; then
    log_warn "This script is designed for Debian 13 (Trixie). Current OS:"
    cat /etc/os-release | grep PRETTY_NAME
    read -p "Continue anyway? (y/N) " -n 1 -r; echo
    [[ $REPLY =~ ^[Yy]$ ]] || exit 1
  fi
}

check_kvm() {
  local kvm_count=$(egrep -c '(vmx|svm)' /proc/cpuinfo || true)
  if [[ $kvm_count -eq 0 ]]; then
    log_err "No hardware virtualization support detected (VT-x/AMD-V)"
    log_err "Enable virtualization in BIOS or use nested virtualization"
    exit 1
  fi
  log_ok "Hardware virtualization supported ($kvm_count cores)"
}

install_packages() {
  log_info "Updating package index..."
  apt update -y

  log_info "Installing KVM, libvirt, Docker, and dependencies..."
  apt install -y \
    qemu-kvm libvirt-daemon-system libvirt-clients \
    bridge-utils virtinst cloud-image-utils genisoimage \
    docker.io docker-compose-plugin \
    nodejs npm \
    curl wget jq
}

setup_user() {
  local target_user=${SUDO_USER:-$(logname 2>/dev/null || echo $USER)}
  if [[ "$target_user" == "root" ]]; then
    log_warn "Running as root directly. Create a non-root user for production."
    return
  fi
  usermod -aG libvirt,kvm,docker "$target_user"
  log_ok "Added $target_user to libvirt, kvm, docker groups"
}

enable_services() {
  log_info "Enabling and starting libvirtd..."
  systemctl enable --now libvirtd
  systemctl enable --now docker

  log_info "Verifying libvirtd..."
  virsh list --all >/dev/null && log_ok "libvirtd is running"
}

setup_storage() {
  log_info "Creating Marpheus storage directories..."
  mkdir -p /var/lib/libvirt/marpheus/{images,instances,cloud-init}
  chown -R root:libvirt /var/lib/libvirt/marpheus
  chmod 775 /var/lib/libvirt/marpheus
  chmod 775 /var/lib/libvirt/marpheus/{images,instances,cloud-init}
  log_ok "Storage directories created"
}

download_base_image() {
  local base_img="/var/lib/libvirt/marpheus/images/ubuntu-24.04-base.qcow2"
  if [[ -f "$base_img" ]]; then
    log_info "Base image already exists, skipping download"
    return
  fi

  log_info "Downloading Ubuntu 24.04 cloud image (~600MB)..."
  wget -q --show-progress -O "$base_img" \
    "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"

  log_info "Resizing base image to 20G..."
  qemu-img resize "$base_img" 20G
  log_ok "Base image ready"
}

setup_bridge() {
  local netplan_file="/etc/netplan/01-netcfg.yaml"
  local primary_nic=$(ip route | awk '/default/ {print $5; exit}')

  if [[ -f "$netplan_file" ]] && grep -q "br0" "$netplan_file"; then
    log_info "Bridge br0 already configured"
    return
  fi

  log_warn "Configuring bridged networking (br0) on $primary_nic"
  log_warn "This will change your network configuration!"
  read -p "Continue? (y/N) " -n 1 -r; echo
  [[ $REPLY =~ ^[Yy]$ ]] || { log_warn "Skipping bridge setup"; return; }

  cat > "$netplan_file" <<EOF
network:
  version: 2
  renderer: networkd
  ethernets:
    $primary_nic:
      dhcp4: no
  bridges:
    br0:
      interfaces: [$primary_nic]
      dhcp4: yes
      parameters:
        stp: false
        forward-delay: 0
EOF

  netplan apply
  log_ok "Bridge br0 configured and applied"
}

deploy_app() {
  log_info "Deploying Marpheus application..."

  local app_dir="/opt/marpheus-kvm"
  mkdir -p "$app_dir/public"

  cp /home/djones/opencode/marpheus/marpheus-clone.html "$app_dir/public/index.html"
  cp -r /home/djones/opencode/marpheus/server/* "$app_dir/"

  cd "$app_dir"
  npm ci --production

  log_ok "Application deployed to $app_dir"
}

create_systemd_service() {
  log_info "Creating systemd service..."

  cat > /etc/systemd/system/marpheus-kvm.service <<'EOF'
[Unit]
Description=Marpheus KVM Orchestration Portal
After=network.target libvirtd.service docker.service
Requires=libvirtd.service

[Service]
Type=simple
User=root
WorkingDirectory=/opt/marpheus-kvm
Environment=BASE_IMG=/var/lib/libvirt/marpheus/images/ubuntu-24.04-base.qcow2
Environment=INST_DIR=/var/lib/libvirt/marpheus/instances
Environment=INIT_DIR=/var/lib/libvirt/marpheus/cloud-init
Environment=DEFAULT_USER=marpheus
Environment=DEFAULT_PASS=Marpheus123!
ExecStart=/usr/bin/node /opt/marpheus-kvm/server.js
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now marpheus-kvm
  log_ok "Systemd service created and started"
}

verify_deployment() {
  log_info "Verifying deployment..."
  sleep 3

  if systemctl is-active --quiet marpheus-kvm; then
    log_ok "Marpheus service is running"
  else
    log_err "Service failed to start"
    systemctl status marpheus-kvm --no-pager
    return 1
  fi

  local ip=$(hostname -I | awk '{print $1}')
  if curl -sf "http://localhost:8080/api/health" >/dev/null; then
    log_ok "API health check passed"
    echo
    echo "=========================================="
    echo "  Marpheus Deployment Complete!"
    echo "=========================================="
    echo "  Web UI: http://$ip:8080"
    echo "  API:    http://$ip:8080/api/health"
    echo "  Instances: http://$ip:8080/api/instances"
    echo
    echo "  Default VM Credentials:"
    echo "    User: marpheus"
    echo "    Pass: Marpheus123!"
    echo
    echo "  IMPORTANT: Change default password in"
    echo "  /etc/systemd/system/marpheus-kvm.service"
    echo "=========================================="
  else
    log_err "API health check failed"
    return 1
  fi
}

main() {
  echo "=========================================="
  echo "  Marpheus KVM Orchestration Deployment"
  echo "=========================================="
  echo

  require_root
  check_debian
  check_kvm
  install_packages
  setup_user
  enable_services
  setup_storage
  download_base_image
  setup_bridge
  deploy_app
  create_systemd_service
  verify_deployment
}

main "$@"