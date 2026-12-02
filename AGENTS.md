# Marpheus - Agent Handoff Document

## Project Status: Proof of Concept Complete ✅

**Last Updated:** $(date)
**Current Model:** openrouter/nvidia/nemotron-3-ultra-550b-a55b:free

---

## What's Working

### Backend API (`server/`)
- **Express.js** server on port 8080
- **KVM Integration** via `virsh` commands
- **Endpoints:**
  - `GET /api/health` - Hypervisor connectivity
  - `GET /api/instances` - List all VMs with IPs
  - `POST /api/instances` - Provision VM (linked clone + cloud-init)
  - `POST /api/instances/:name/power` - Start/shutdown
  - `DELETE /api/instances/:name` - Destroy + cleanup

### Frontend (`index.html` / `marpheus-clone.html`)
- Single-page app with Tailwind CSS
- **Real API calls** replacing simulated data
- Provisioning wizard (3-step)
- Instance lifecycle management
- Web SSH console (simulated)
- Service catalog, workflows, FinOps views

### Deployment
- `deploy-marpheus-kvm.sh` - Full Debian 13 automated install
- Installs KVM, libvirt, Docker, Node.js
- Downloads Ubuntu 24.04 cloud image
- Configures bridge networking (br0)
- Creates systemd service

---

## Quick Start Commands

```bash
# Local development
cd marpheus/server
npm install
npm start
# Open http://localhost:8080

# Deploy to KVM host (Debian 13)
chmod +x deploy-marpheus-kvm.sh
sudo ./deploy-marpheus-kvm.sh
```

---

## Next Steps (Priority Order)

### 1. Authentication & Security [HIGH]
- [ ] JWT-based auth (login, register, token refresh)
- [ ] RBAC roles (admin, operator, viewer)
- [ ] Replace hardcoded password with env vars / SSH keys
- [ ] Rate limiting, input validation (Zod)

### 2. Real-time Updates [HIGH]
- [ ] WebSocket for live VM status
- [ ] Server-sent events for provisioning progress
- [ ] Auto-refresh dashboard metrics

### 3. Frontend Refactor [MEDIUM]
- [ ] Split into components (Vite + TypeScript)
- [ ] Extract CSS, add build pipeline
- [ ] State management (Pinia/Zustand)
- [ ] Unit tests (Vitest)

### 4. Backend Hardening [MEDIUM]
- [ ] Better error handling & logging
- [ ] Database for persistence (SQLite/PostgreSQL)
- [ ] Audit logging
- [ ] API versioning

### 5. Testing [MEDIUM]
- [ ] Jest + Supertest for API
- [ ] Playwright for E2E
- [ ] Testcontainers for KVM integration tests

### 6. CI/CD [LOW]
- [ ] GitHub Actions workflow
- [ ] Docker image build
- [ ] Staging deployment

---

## Known Issues

1. **No authentication** - API is open
2. **Hardcoded defaults** - Password in systemd service
3. **Simulated SSH** - Web console is mock only
4. **No persistence** - Instances lost on server restart
5. **Single-node only** - No HA/clustering

---

## Key Files Reference

| File | Description |
|------|-------------|
| `server/server.js` | Main API server |
| `server/public/index.html` | Served frontend |
| `deploy-marpheus-kvm.sh` | Production deployment |
| `kvm_marpheus_host_deployment_guide.md` | Architecture docs |
| `README.md` | Project overview |

---

## Environment Variables

```bash
PORT=8080
BASE_IMG=/var/lib/libvirt/marpheus/images/ubuntu-24.04-base.qcow2
INST_DIR=/var/lib/libvirt/marpheus/instances
INIT_DIR=/var/lib/libvirt/marpheus/cloud-init
DEFAULT_USER=marpheus
DEFAULT_PASS=Marpheus123!
```

---

## Resume Instructions

1. Run `npm start` in `server/` to test locally
2. Check `lsof -i :8080` if port conflicts
3. For KVM testing, need Debian 13 with nested virt or bare metal
4. All Morpheus → Marpheus renaming complete

---

*Generated for opencode session continuity*