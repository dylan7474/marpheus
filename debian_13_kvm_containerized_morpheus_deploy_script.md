#!/usr/bin/env bash
# ==============================================================================
# Morpheus Orchestration + KVM Hypervisor Automated Deployment Script
# Target OS: Debian 13 (Trixie) Minimal
# Architecture: Native Host QEMU/KVM + Containerized Node.js Orchestrator API/UI
# ==============================================================================
set -euo pipefail

# Color formatting for clear terminal output
CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

log()  { echo -e "${CYAN}[MORPHEUS-DEPLOY]${NC} $1"; }
ok()   { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
err()  { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# 1. Pre-flight Checks
if [[ $EUID -ne 0 ]]; then
   err "This script must be run as root (e.g., sudo bash deploy-morpheus-kvm.sh)"
fi

if ! grep -Eq 'vmx|svm' /proc/cpuinfo; then
   warn "Hardware virtualization (VT-x/AMD-V) not detected in /proc/cpuinfo. VMs will fall back to slow TCG emulation if nested virt is disabled."
fi

APP_DIR="/opt/morpheus-kvm"
LIBVIRT_DIR="/var/lib/libvirt/morpheus"
BASE_IMAGE_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
BASE_IMAGE_PATH="${LIBVIRT_DIR}/images/ubuntu-24.04-base.qcow2"

log "Updating Debian 13 package repositories and installing base utilities..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq \
    ca-certificates curl gnupg lsb-release wget jq \
    qemu-kvm libvirt-daemon-system libvirt-clients \
    virtinst cloud-image-utils genisoimage bridge-utils

# 2. Enable and Verify Host Libvirt / KVM
log "Enabling libvirtd service and default NAT network..."
systemctl enable --now libvirtd
if ! virsh net-info default >/dev/null 2>&1; then
    virsh net-define /usr/share/libvirt/networks/default.xml || true
fi
virsh net-start default >/dev/null 2>&1 || true
virsh net-autostart default >/dev/null 2>&1 || true

# 3. Install Docker Engine (Official Debian Repo)
if ! command -v docker >/dev/null 2>&1; then
    log "Installing Docker Engine & Docker Compose plugin..."
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc

    # Use Debian bookworm/trixie docker repo dynamically
    CODENAME=$(. /etc/os-release && echo "$VERSION_CODENAME")
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${CODENAME} stable" \
        > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
    systemctl enable --now docker
else
    log "Docker is already installed. Skipping installation."
fi

# 4. Prepare Storage Pools & Cloud-Init Base Image
log "Configuring Morpheus KVM storage directories at ${LIBVIRT_DIR}..."
mkdir -p "${LIBVIRT_DIR}"/{images,instances,cloud-init}
chmod -R 775 "${LIBVIRT_DIR}"

if [[ ! -f "${BASE_IMAGE_PATH}" ]]; then
    log "Downloading Ubuntu 24.04 LTS Cloud Image (base template for fast linked-clones)..."
    wget -q --show-progress -O "${BASE_IMAGE_PATH}" "${BASE_IMAGE_URL}"
else
    log "Base cloud image already exists at ${BASE_IMAGE_PATH}."
fi

# 5. Build Containerized Morpheus API & Web UI Stack
log "Generating containerized Morpheus Orchestrator stack in ${APP_DIR}..."
mkdir -p "${APP_DIR}/public"

# Create package.json
cat <<'EOF' > "${APP_DIR}/package.json"
{
  "name": "morpheus-kvm-orchestrator",
  "version": "1.0.0",
  "description": "Containerized Morpheus UI and Libvirt KVM API Bridge",
  "main": "server.js",
  "dependencies": {
    "cors": "^2.8.5",
    "express": "^4.19.2"
  }
}
EOF

# Create Node.js Backend API connected to Host Libvirt Socket
cat <<'EOF' > "${APP_DIR}/server.js"
const express = require('express');
const { exec } = require('child_process');
const fs = require('fs');
const path = require('path');
const cors = require('cors');

const app = express();
app.use(cors());
app.use(express.json());
app.use(express.static(path.join(__dirname, 'public')));

const BASE_IMG = '/var/lib/libvirt/morpheus/images/ubuntu-24.04-base.qcow2';
const INST_DIR = '/var/lib/libvirt/morpheus/instances';
const INIT_DIR = '/var/lib/libvirt/morpheus/cloud-init';

// Execute virsh/qemu commands against the host libvirt daemon via mounted socket
const runCmd = (cmd) => new Promise((resolve, reject) => {
    exec(cmd, { env: { ...process.env, LIBVIRT_DEFAULT_URI: 'qemu:///system' } }, (err, stdout, stderr) => {
        if (err) return reject(stderr || err.message);
        resolve(stdout.trim());
    });
});

// Health & Hypervisor Info
app.get('/api/health', async (req, res) => {
    try {
        const hostname = await runCmd('virsh hostname');
        res.json({ status: 'online', hypervisor: 'KVM/QEMU', host: hostname });
    } catch (e) {
        res.status(500).json({ status: 'error', error: e });
    }
});

// List all KVM Virtual Machines
app.get('/api/instances', async (req, res) => {
    try {
        const output = await runCmd('virsh list --all --name');
        const names = output.split('\n').filter(Boolean);
        const instances = await Promise.all(names.map(async (name) => {
            const state = await runCmd(`virsh domstate ${name}`);
            let ip = 'DHCP Pending';
            try {
                const domif = await runCmd(`virsh domifaddr ${name} --source agent 2>/dev/null || virsh domifaddr ${name}`);
                const match = domif.match(/(\d+\.\d+\.\d+\.\d+)/);
                if (match) ip = match[1];
            } catch (_) {}
            return {
                id: name,
                name,
                env: 'Production',
                cloud: 'KVM Hypervisor (Debian 13)',
                tech: 'Ubuntu 24.04 LTS (Cloud-Init)',
                status: state.includes('running') ? 'running' : 'stopped',
                ip
            };
        }));
        res.json(instances);
    } catch (error) {
        res.status(500).json({ error });
    }
});

// Provision a new KVM Virtual Machine using QCOW2 Linked-Clone + Cloud-Init
app.post('/api/instances', async (req, res) => {
    const { name, vcpu = 2, ram = 4 } = req.body;
    if (!name) return res.status(400).json({ error: 'Instance name is required' });

    const safeName = name.replace(/[^a-zA-Z0-9-_]/g, '');
    const ramMb = Number(ram) * 1024;
    const diskPath = `${INST_DIR}/${safeName}.qcow2`;
    const seedIso = `${INIT_DIR}/${safeName}-seed.iso`;
    const userDataPath = `${INIT_DIR}/${safeName}-user-data`;
    const metaDataPath = `${INIT_DIR}/${safeName}-meta-data`;

    try {
        await runCmd(`qemu-img create -f qcow2 -F qcow2 -b ${BASE_IMG} ${diskPath} 20G`);

        const userData = `#cloud-config
hostname: ${safeName}
manage_etc_hosts: true
users:
  - name: morpheus
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: users, admin
    shell: /bin/bash
    lock_passwd: false
    plain_text_passwd: 'Morpheus123!'
ssh_pwauth: true
packages:
  - qemu-guest-agent
runcmd:
  - systemctl enable --now qemu-guest-agent
`;
        const metaData = `instance-id: ${safeName}\nlocal-hostname: ${safeName}\n`;

        fs.writeFileSync(userDataPath, userData);
        fs.writeFileSync(metaDataPath, metaData);
        await runCmd(`cloud-localds ${seedIso} ${userDataPath} ${metaDataPath}`);

        const virtCmd = `virt-install --name ${safeName} \
            --memory ${ramMb} \
            --vcpus ${vcpu} \
            --disk path=${diskPath},device=disk,bus=virtio \
            --disk path=${seedIso},device=cdrom \
            --os-variant ubuntu24.04 \
            --virt-type kvm \
            --graphics none \
            --network network=default,model=virtio \
            --import --noautoconsole`;

        await runCmd(virtCmd);
        res.json({ status: 'provisioning', name: safeName });
    } catch (error) {
        res.status(500).json({ error });
    }
});

// Day-2 Power Operations (Start / Shutdown)
app.post('/api/instances/:name/power', async (req, res) => {
    const safeName = req.params.name.replace(/[^a-zA-Z0-9-_]/g, '');
    const { action } = req.body;
    try {
        await runCmd(`virsh ${action === 'start' ? 'start' : 'shutdown'} ${safeName}`);
        res.json({ ok: true });
    } catch (error) {
        res.status(500).json({ error });
    }
});

// Decommission & Delete VM + Storage
app.delete('/api/instances/:name', async (req, res) => {
    const safeName = req.params.name.replace(/[^a-zA-Z0-9-_]/g, '');
    try {
        await runCmd(`virsh destroy ${safeName} 2>/dev/null || true`);
        await runCmd(`virsh undefine ${safeName} --remove-all-storage`);
        res.json({ deleted: safeName });
    } catch (error) {
        res.status(500).json({ error });
    }
});

app.listen(8080, '0.0.0.0', () => {
    console.log('Containerized Morpheus KVM Orchestrator listening on port 8080');
});
EOF

# Create Placeholder Portal HTML if user hasn't copied morpheus-clone.html yet
cat <<'EOF' > "${APP_DIR}/public/index.html"
<!DOCTYPE html>
<html lang="en" class="dark">
<head>
  <meta charset="UTF-8">
  <title>Morpheus KVM Orchestrator</title>
  <script src="https://cdn.tailwindcss.com"></script>
</head>
<body class="bg-slate-950 text-slate-200 font-sans p-8">
  <div class="max-w-4xl mx-auto space-y-6">
    <div class="flex items-center justify-between border-b border-slate-800 pb-4">
      <div>
        <h1 class="text-2xl font-bold text-cyan-400">MORPHEUS KVM ORCHESTRATOR</h1>
        <p class="text-xs text-slate-400">Containerized Control Plane &bull; Debian 13 Libvirt Backend</p>
      </div>
      <span id="status-badge" class="px-3 py-1 rounded-full text-xs bg-emerald-500/20 text-emerald-400">Checking KVM...</span>
    </div>

    <div class="bg-slate-900 border border-slate-800 rounded-xl p-5 flex gap-3">
      <input id="vm-name" type="text" placeholder="new-vm-hostname" class="bg-slate-950 border border-slate-700 rounded-lg px-3 py-2 text-sm flex-1">
      <select id="vm-size" class="bg-slate-950 border border-slate-700 rounded-lg px-3 py-2 text-sm">
        <option value="2,4">2 vCPU / 4 GB RAM</option>
        <option value="4,8">4 vCPU / 8 GB RAM</option>
      </select>
      <button onclick="provisionVm()" class="bg-cyan-600 hover:bg-cyan-500 text-white px-4 py-2 rounded-lg text-sm font-medium">Provision KVM VM</button>
    </div>

    <div class="bg-slate-900 border border-slate-800 rounded-xl overflow-hidden">
      <table class="w-full text-left text-sm">
        <thead class="bg-slate-950 text-slate-400 text-xs uppercase">
          <tr><th class="p-3">VM Name</th><th class="p-3">IP Address</th><th class="p-3">State</th><th class="p-3 text-right">Actions</th></tr>
        </thead>
        <tbody id="vm-list" class="divide-y divide-slate-800"></tbody>
      </table>
    </div>
    <p class="text-xs text-slate-500">Tip: Replace <code>/opt/morpheus-kvm/public/index.html</code> with your full <code>morpheus-clone.html</code> file for the complete Enterprise UI.</p>
  </div>

  <script>
    async function loadVms() {
      const health = await fetch('/api/health').then(r => r.json()).catch(() => ({status: 'offline'}));
      document.getElementById('status-badge').textContent = health.status === 'online' ? `KVM Online (${health.host})` : 'KVM Offline';
      const vms = await fetch('/api/instances').then(r => r.json()).catch(() => []);
      document.getElementById('vm-list').innerHTML = vms.map(vm => `
        <tr>
          <td class="p-3 font-medium text-white">${vm.name}</td>
          <td class="p-3 font-mono text-cyan-400 text-xs">${vm.ip}</td>
          <td class="p-3">${vm.status}</td>
          <td class="p-3 text-right space-x-2">
            <button onclick="powerVm('${vm.name}', '${vm.status === 'running' ? 'shutdown' : 'start'}')" class="px-2 py-1 bg-slate-800 rounded text-xs">${vm.status === 'running' ? 'Stop' : 'Start'}</button>
            <button onclick="deleteVm('${vm.name}')" class="px-2 py-1 bg-rose-900/50 text-rose-300 rounded text-xs">Delete</button>
          </td>
        </tr>
      `).join('');
    }
    async function provisionVm() {
      const name = document.getElementById('vm-name').value.trim();
      const [vcpu, ram] = document.getElementById('vm-size').value.split(',');
      if (!name) return;
      await fetch('/api/instances', { method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({ name, vcpu, ram }) });
      document.getElementById('vm-name').value = '';
      setTimeout(loadVms, 1500);
    }
    async function powerVm(name, action) {
      await fetch(`/api/instances/${name}/power`, { method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({ action }) });
      setTimeout(loadVms, 1500);
    }
    async function deleteVm(name) {
      await fetch(`/api/instances/${name}`, { method: 'DELETE' });
      setTimeout(loadVms, 1500);
    }
    loadVms();
    setInterval(loadVms, 5000);
  </script>
</body>
</html>
EOF

# Create Dockerfile with libvirt-clients & cloud-image-utils inside the container
cat <<'EOF' > "${APP_DIR}/Dockerfile"
FROM node:20-bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    libvirt-clients \
    qemu-utils \
    virtinst \
    cloud-image-utils \
    genisoimage \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY package.json ./
RUN npm install --production
COPY server.js ./
COPY public ./public

EXPOSE 8080
CMD ["node", "server.js"]
EOF

# Create Docker Compose file mounting the host libvirt socket and storage pools
cat <<'EOF' > "${APP_DIR}/docker-compose.yml"
services:
  morpheus-orchestrator:
    build: .
    container_name: morpheus-orchestrator
    restart: unless-stopped
    ports:
      - "8080:8080"
    volumes:
      - /var/run/libvirt/libvirt-sock:/var/run/libvirt/libvirt-sock
      - /var/lib/libvirt/morpheus:/var/lib/libvirt/morpheus
      - ./public:/app/public
    environment:
      - LIBVIRT_DEFAULT_URI=qemu:///system
EOF

# 6. Build and Start the Containerized Control Plane
log "Building and launching Morpheus Orchestrator container..."
cd "${APP_DIR}"
docker compose up -d --build

HOST_IP=$(hostname -I | awk '{print $1}')
echo ""
ok "========================================================================="
ok " Deployment Complete on Debian 13!"
ok "-------------------------------------------------------------------------"
ok " Web Portal URL : http://${HOST_IP}:8080"
ok " App Directory  : ${APP_DIR}"
ok " VM Storage Pool: ${LIBVIRT_DIR}"
ok "========================================================================="
echo -e "${YELLOW}Next Step:${NC} Copy your full 'morpheus-clone.html' into '${APP_DIR}/public/index.html'"
echo -e "           (No container rebuild needed; './public' is live-mounted!)"