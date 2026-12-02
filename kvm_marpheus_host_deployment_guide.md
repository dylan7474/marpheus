# Deploying the Marpheus Orchestration Platform on a Linux KVM Host

To turn your Marpheus Orchestration UI from a frontend simulation into a real virtualization controller on Linux, you need three layers:

1. **Hypervisor Layer:** Ubuntu Server 24.04 LTS running **QEMU/KVM + libvirt** with a bridged network (`br0`) so VMs get real LAN/IPAM IP addresses.

2. **Backend Orchestration API:** A lightweight **Node.js + Express** service that hosts your `marpheus-clone.html` UI and translates REST API calls into `virsh` / `virt-install` / `cloud-init` commands.

3. **Cloud-Init Image Pool:** Pre-cached QCOW2 cloud images so new instances boot in \~15 seconds.

## Step 1: Prepare the Linux KVM Hypervisor (Ubuntu 24.04 LTS)

Run the following commands on your bare-metal Linux host to verify hardware virtualization (`VT-x`/`AMD-V`) and install KVM, libvirt, and cloud-init utilities:

```
# 1. Verify CPU virtualization support (must return > 0)
egrep -c '(vmx|svm)' /proc/cpuinfo

# 2. Update and install KVM, Libvirt, and Cloud-Init tools
sudo apt update && sudo apt upgrade -y
sudo apt install -y qemu-kvm libvirt-daemon-system libvirt-clients \
                    bridge-utils virtinst cloud-image-utils genisoimage \
                    nginx nodejs npm

# 3. Add your user to libvirt & kvm groups
sudo usermod -aG libvirt,kvm $USER
newgrp libvirt

# 4. Enable and verify libvirtd
sudo systemctl enable --now libvirtd
sudo virsh list --all

```

## Step 2: Configure Bridged Networking (`br0`) & Storage Pools

For provisioned VMs to receive reachable IPs on your network (matching the Marpheus IPAM behavior), configure a Linux bridge via Netplan.

Edit `/etc/netplan/01-netcfg.yaml` (replace `eno1` with your physical NIC name):

```
network:
  version: 2
  renderer: networkd
  ethernets:
    eno1:
      dhcp4: no
  bridges:
    br0:
      interfaces: [eno1]
      dhcp4: yes
      parameters:
        stp: false
        forward-delay: 0

```

Apply the bridge and create a dedicated storage directory for Marpheus VM disks and cloud images:

```
sudo netplan apply

# Create Marpheus KVM storage directories
sudo mkdir -p /var/lib/libvirt/marpheus/{images,instances,cloud-init}
sudo chown -R $USER:libvirt /var/lib/libvirt/marpheus

# Download Ubuntu 24.04 Cloud Image as your base template
wget -O /var/lib/libvirt/marpheus/images/ubuntu-24.04-base.qcow2 \
  https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img

```

## Step 3: Create the Node.js KVM Orchestration Backend

Create a project directory `/opt/marpheus-kvm` and place your `marpheus-clone.html` inside `/opt/marpheus-kvm/public/index.html`.

```
sudo mkdir -p /opt/marpheus-kvm/public
sudo chown -R $USER:$USER /opt/marpheus-kvm
cd /opt/marpheus-kvm
npm init -y
npm install express cors

```

Create `/opt/marpheus-kvm/server.js` to serve the UI and execute real KVM provisioning, power state changes, and teardown:

```
const express = require('express');
const { exec } = require('child_process');
const fs = require('fs');
const path = require('path');
const cors = require('cors');

const app = express();
app.use(cors());
app.use(express.json());
app.use(express.static(path.join(__dirname, 'public')));

const BASE_IMG = '/var/lib/libvirt/marpheus/images/ubuntu-24.04-base.qcow2';
const INST_DIR = '/var/lib/libvirt/marpheus/instances';
const INIT_DIR = '/var/lib/libvirt/marpheus/cloud-init';

// Helper to run shell commands safely
const runCmd = (cmd) => new Promise((resolve, reject) => {
    exec(cmd, (err, stdout, stderr) => {
        if (err) return reject(stderr || err.message);
        resolve(stdout.trim());
    });
});

// 1. LIST ALL KVM INSTANCES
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
                cloud: 'KVM Hypervisor (Local)',
                status: state.includes('running') ? 'running' : 'stopped',
                ip
            };
        }));
        res.json(instances);
    } catch (error) {
        res.status(500).json({ error });
    }
});

// 2. PROVISION NEW KVM VIRTUAL MACHINE (Linked Clone + Cloud-Init)
app.post('/api/instances', async (req, res) => {
    const { name, vcpu = 2, ram = 4, sshKey = '' } = req.body;
    const safeName = name.replace(/[^a-zA-Z0-9-_]/g, '');
    const ramMb = ram * 1024;
    const diskPath = `${INST_DIR}/${safeName}.qcow2`;
    const seedIso = `${INIT_DIR}/${safeName}-seed.iso`;
    const userDataPath = `${INIT_DIR}/${safeName}-user-data`;
    const metaDataPath = `${INIT_DIR}/${safeName}-meta-data`;

    try {
        // Create overlay QCOW2 disk backed by Ubuntu base image
        await runCmd(`qemu-img create -f qcow2 -F qcow2 -b ${BASE_IMG} ${diskPath} 20G`);

        // Generate Cloud-Init configuration
        const userData = `#cloud-config
hostname: ${safeName}
manage_etc_hosts: true
users:
  - name: marpheus
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: users, admin
    shell: /bin/bash
    lock_passwd: false
    plain_text_passwd: 'Marpheus123!'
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

        // Deploy VM via virt-install
        const virtCmd = `virt-install --name ${safeName} \
            --memory ${ramMb} \
            --vcpus ${vcpu} \
            --disk path=${diskPath},device=disk,bus=virtio \
            --disk path=${seedIso},device=cdrom \
            --os-variant ubuntu24.04 \
            --virt-type kvm \
            --graphics none \
            --network bridge=br0,model=virtio \
            --import --noautoconsole`;

        await runCmd(virtCmd);
        res.json({ status: 'provisioning', name: safeName });
    } catch (error) {
        res.status(500).json({ error });
    }
});

// 3. DAY-2 POWER & TEARDOWN LIFECYCLE
app.post('/api/instances/:name/power', async (req, res) => {
    const safeName = req.params.name.replace(/[^a-zA-Z0-9-_]/g, '');
    const { action } = req.body; // 'start' or 'shutdown'
    try {
        await runCmd(`virsh ${action === 'start' ? 'start' : 'shutdown'} ${safeName}`);
        res.json({ ok: true });
    } catch (error) {
        res.status(500).json({ error });
    }
});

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
    console.log('Marpheus KVM Orchestrator running on http://0.0.0.0:8080');
});

```

## Step 4: Run as a Systemd Service & Secure with Nginx

Create `/etc/systemd/system/marpheus-kvm.service` so the orchestrator starts automatically on boot:

```
[Unit]
Description=Marpheus KVM Orchestration Portal
After=network.target libvirtd.service

[Service]
Type=simple
User=root
WorkingDirectory=/opt/marpheus-kvm
ExecStart=/usr/bin/node /opt/marpheus-kvm/server.js
Restart=always

[Install]
WantedBy=multi-user.target

```

Enable and start the service:

```
sudo systemctl daemon-reload
sudo systemctl enable --now marpheus-kvm

```

## Step 5: Connect the Frontend UI to the KVM API

In your `marpheus-clone.html`, update the `submitProvisioning()`, `togglePowerState()`, and `deleteInstance()` functions to call your new local endpoints (`/api/instances`):

* **`GET /api/instances`** $\rightarrow$ Fetches live `virsh list --all` VMs and IP addresses.

* **`POST /api/instances`** $\rightarrow$ Triggers `qemu-img` + `cloud-localds` + `virt-install` on your KVM host.

* **`POST /api/instances/:name/power`** $\rightarrow$ Executes `virsh start` or `virsh shutdown`.

* **`DELETE /api/instances/:name`** $\rightarrow$ Runs `virsh undefine --remove-all-storage` to clean up QCOW2 disks.
