const express = require('express');
const { exec } = require('child_process');
const fs = require('fs');
const path = require('path');
const cors = require('cors');
const morgan = require('morgan');
const helmet = require('helmet');

const app = express();
const PORT = process.env.PORT || 8080;

app.use(helmet({ crossOriginResourcePolicy: { policy: 'cross-origin' } }));
app.use(cors());
app.use(morgan('dev'));
app.use(express.json());
app.use(express.static(path.join(__dirname, '../public')));

const BASE_IMG = process.env.BASE_IMG || '/var/lib/libvirt/marpheus/images/ubuntu-24.04-base.qcow2';
const INST_DIR = process.env.INST_DIR || '/var/lib/libvirt/marpheus/instances';
const INIT_DIR = process.env.INIT_DIR || '/var/lib/libvirt/marpheus/cloud-init';
const DEFAULT_USER = process.env.DEFAULT_USER || 'marpheus';
const DEFAULT_PASS = process.env.DEFAULT_PASS || 'Marpheus123!';

const runCmd = (cmd) => new Promise((resolve, reject) => {
  exec(cmd, { timeout: 60000 }, (err, stdout, stderr) => {
    if (err) return reject(stderr || err.message);
    resolve(stdout.trim());
  });
});

const safeName = (name) => name.replace(/[^a-zA-Z0-9-_]/g, '');

app.get('/api/health', async (req, res) => {
  try {
    const hostname = await runCmd('virsh hostname');
    const version = await runCmd('virsh version | head -1');
    res.json({ status: 'ok', hypervisor: hostname, version });
  } catch (error) {
    res.status(503).json({ status: 'error', error: error.message });
  }
});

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
        ip,
        vcpu: 0,
        ram: 0
      };
    }));
    res.json(instances);
  } catch (error) {
    res.status(500).json({ error: error.message });
  }
});

app.post('/api/instances', async (req, res) => {
  const { name, vcpu = 2, ram = 4 } = req.body;
  if (!name) return res.status(400).json({ error: 'name is required' });

  const sName = safeName(name);
  const ramMb = ram * 1024;
  const diskPath = `${INST_DIR}/${sName}.qcow2`;
  const seedIso = `${INIT_DIR}/${sName}-seed.iso`;
  const userDataPath = `${INIT_DIR}/${sName}-user-data`;
  const metaDataPath = `${INIT_DIR}/${sName}-meta-data`;

  try {
    await runCmd(`qemu-img create -f qcow2 -F qcow2 -b ${BASE_IMG} ${diskPath} 20G`);

    const userData = `#cloud-config
hostname: ${sName}
manage_etc_hosts: true
users:
  - name: ${DEFAULT_USER}
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: users, admin
    shell: /bin/bash
    lock_passwd: false
    plain_text_passwd: '${DEFAULT_PASS}'
ssh_pwauth: true
packages:
  - qemu-guest-agent
runcmd:
  - systemctl enable --now qemu-guest-agent
`;
    const metaData = `instance-id: ${sName}\nlocal-hostname: ${sName}\n`;

    fs.writeFileSync(userDataPath, userData);
    fs.writeFileSync(metaDataPath, metaData);
    await runCmd(`cloud-localds ${seedIso} ${userDataPath} ${metaDataPath}`);

    const virtCmd = `virt-install --name ${sName} \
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
    res.json({ status: 'provisioning', name: sName });
  } catch (error) {
    res.status(500).json({ error: error.message });
  }
});

app.post('/api/instances/:name/power', async (req, res) => {
  const sName = safeName(req.params.name);
  const { action } = req.body;
  if (!['start', 'shutdown'].includes(action)) {
    return res.status(400).json({ error: 'action must be start or shutdown' });
  }
  try {
    await runCmd(`virsh ${action === 'start' ? 'start' : 'shutdown'} ${sName}`);
    res.json({ ok: true });
  } catch (error) {
    res.status(500).json({ error: error.message });
  }
});

app.delete('/api/instances/:name', async (req, res) => {
  const sName = safeName(req.params.name);
  try {
    await runCmd(`virsh destroy ${sName} 2>/dev/null || true`);
    await runCmd(`virsh undefine ${sName} --remove-all-storage`);
    res.json({ deleted: sName });
  } catch (error) {
    res.status(500).json({ error: error.message });
  }
});

app.get('*', (req, res) => {
  res.sendFile(path.join(__dirname, '../public/index.html'));
});

app.listen(PORT, '0.0.0.0', () => {
  console.log(`Marpheus KVM Orchestrator running on http://0.0.0.0:${PORT}`);
});