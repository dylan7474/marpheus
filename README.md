# Hybrid Cloud Orchestration & KVM Platform

A self-contained hybrid cloud management and orchestration web portal inspired by **Morpheus Data**, paired with an automated **Debian 13 + KVM/libvirt** virtualization backend.

---

## Project Overview

This repository provides a complete, lightweight cloud orchestration stack consisting of:
1. **Enterprise Web Console (`morpheus-clone.html`):** A responsive, single-file HTML/Tailwind/JavaScript portal featuring multi-cloud dashboards, a 3-step workload provisioning wizard, a self-service blueprint catalog, automation workflow pipelines, a simulated Web SSH console, and FinOps cost guidance.
2. **Automated KVM Host & Containerized Control Plane (`deploy-morpheus-kvm.sh`):** A single-command deployment script for **Debian 13 (Trixie)** that configures native QEMU/KVM hypervisor services on bare metal while running the Node.js REST API and web server inside a Docker container connected to the host's `libvirt` socket.

---

## Repository Contents

| File | Description |
| :--- | :--- |
| `morpheus-clone.html` | Standalone frontend application with full UI, simulated multi-cloud telemetry, provisioning wizard, and Web SSH modal. |
| `deploy-morpheus-kvm.sh` | Automated setup script for minimal Debian 13 hosts. Installs KVM/libvirt, Docker, caches an Ubuntu 24.04 cloud-init base image, and launches the containerized control plane. |
| `kvm-morpheus-host.md` | Architectural reference guide detailing bridged networking (`br0`), storage pool layout, `cloud-init` ISO generation, and REST API endpoints. |

---

## Quick Start

### Option A: Standalone Frontend Demo (No Backend Required)
Open `morpheus-clone.html` directly in any modern web browser. All instance provisioning, lifecycle actions, workflow executions, and SSH console sessions run client-side in demo mode.

### Option B: Full Debian 13 KVM Virtualization Deployment
Run the deployment script on a bare-metal or nested-virtualization-enabled **Debian 13 (Trixie) Minimal** server:

```bash
chmod +x deploy-morpheus-kvm.sh
sudo ./deploy-morpheus-kvm.sh
```

Once complete:
1. Access the web interface at `http://<YOUR-SERVER-IP>:8080`.
2. *(Optional)* Copy the full Enterprise UI into the live-mounted web directory without rebuilding the container:
   ```bash
   cp morpheus-clone.html /opt/morpheus-kvm/public/index.html
   ```

---

## Architecture

```text
+---------------------------------------------------------------+
|                    Browser (Morpheus Web UI)                  |
+-------------------------------+-------------------------------+
                                | HTTP / REST (:8080)
+-------------------------------v-------------------------------+
|  Docker Container: morpheus-orchestrator (Node.js + Express)  |
|  - Serves static UI (/app/public)                             |
|  - Translates REST requests to virsh / qemu-img / cloud-init  |
+-------------------------------+-------------------------------+
                                | Unix Socket (/var/run/libvirt/libvirt-sock)
+-------------------------------v-------------------------------+
|              Debian 13 Host (Native QEMU / KVM)               |
|  - libvirtd hypervisor daemon                                 |
|  - Storage Pool: /var/lib/libvirt/morpheus/{images,instances} |
|  - Fast QCOW2 linked-clones + cloud-init seed ISOs            |
+---------------------------------------------------------------+
```

---

## REST API Endpoints (KVM Backend)

When deployed with `deploy-morpheus-kvm.sh`, the containerized Node.js bridge exposes the following endpoints on port `8080`:

* **`GET /api/health`** — Verifies `libvirtd` connectivity and returns the hypervisor hostname.
* **`GET /api/instances`** — Lists all KVM domains (`virsh list --all`), power states, and DHCP/Guest-Agent IP addresses.
* **`POST /api/instances`** — Provisions a new VM using a QCOW2 overlay disk backed by Ubuntu 24.04 LTS and injects a `cloud-init` ISO (`morpheus` user configured with `sudo` and `qemu-guest-agent`).
  * *Payload:* `{ "name": "prod-web-01", "vcpu": 2, "ram": 4 }`
* **`POST /api/instances/:name/power`** — Executes Day-2 power state transitions (`start` or `shutdown`).
* **`DELETE /api/instances/:name`** — Force-stops, undefines, and removes all associated QCOW2 storage volumes for an instance.

---

## Default VM Credentials (Cloud-Init)

Virtual machines provisioned through the KVM backend are automatically configured via `cloud-init` with:
* **Username:** `morpheus`
* **Password:** `Morpheus123!`
* **Sudo:** Passwordless (`NOPASSWD:ALL`)
* **Guest Agent:** `qemu-guest-agent` pre-installed and enabled for IP reporting.

> **Security Note:** Change the default `plain_text_passwd` or inject your SSH public key in `/opt/morpheus-kvm/server.js` before exposing this environment to untrusted networks.
