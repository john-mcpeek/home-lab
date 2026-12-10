# Proxmox Home Lab Automation

## Proxmox Installation

There are two ways to install Proxmox VE:

### Option A: Manual Installation

- Install Proxmox VE 9.x Terminal UI
- Agree to license terms
- Target disk — `next`
- Region
    - Country: `United States`
    - Timezone: `America/New_York`
    - Keyboard: `US English`
- Admin
    - Password: `password123`
    - Confirm: `password123`
    - Email: `admin@pve.lab`
- Management Interface
    - Hostname: `pve.lab`
    - IP: `10.0.0.10`/`24`
    - Gateway: `10.0.0.1`
    - DNS: `1.1.1.1`
- Install — `next`
- When install completes, remove the USB drive. It will auto-reboot.

### Option B: Automated Installation (USB)

Use `proxmox/auto-install/` to build a custom ISO that installs Proxmox unattended:

```bash
cd proxmox/auto-install
# Edit answer.toml with your desired settings, then:
./create-proxmox-auto-iso.sh
# Flash the resulting ISO to a USB drive and boot the target machine from it.
```

The script downloads the latest Proxmox VE ISO, injects `answer.toml`, writes the result to a detected USB drive, and
ejects it when done.

---

**Note:** If you have connected to `pve.lab` or `10.0.0.10` before, remove the old SSH entry first:

```bash
ssh-keygen -R "10.0.0.10"
```

## Prerequisites

- **Proxmox VE 9.x**
- Network: 10.0.0.0/24 subnet with `vmbr0` bridge
- Storage: `local` configured (`lvm.maxvz = 0`)
- Ed25519 SSH key at `~/.ssh/id_ed25519`
- Ansible SSH key auto-generated if missing
- `./root-password` file containing the Proxmox root password
- `./postgres-password` file containing the desired PostgreSQL password

## Quick Start

Create the password files, then run the main init script:

```bash
echo "yourRootPassword" > ./root-password
echo "yourPostgresPassword" > ./postgres-password
./init-proxmox.sh 10.0.0.10
```

1. You will be prompted to accept the Proxmox host as a known SSH host.
2. The script reads both passwords from their respective files — no interactive prompts after that.

### Re-runs and base template rebuild

Re-running `./init-proxmox.sh` is safe for host setup and **skips recreating base template 9999** if it already exists. Durable lab VMs (blank, postgres, cluster-api-manager) are **full clones**, so they do not pin the template disk.

| Flag | Effect |
|------|--------|
| *(default)* | Skip base template if VM 9999 exists; recreate blank/postgres/capi-manager |
| `--force-rebuild-base` | Destroy and recreate template 9999 (fails with a clear error if linked clones still exist) |
| `--nuke-vms` | Destroy VMs 777, 100, 10000 and any linked clones of 9999 first (destructive) |
| `--nuke-vms --force-rebuild-base` | Full lab VM wipe + new base template, then recreate VMs |

```bash
# Keep existing base template; finish/recreate other VMs
./init-proxmox.sh 10.0.0.10

# Rebuild base only when nothing still depends on it
./init-proxmox.sh 10.0.0.10 --force-rebuild-base

# Nuclear option (destroys postgres data and other lab VMs)
./init-proxmox.sh 10.0.0.10 --nuke-vms --force-rebuild-base
```

## What Gets Created

### Proxmox Host Configuration

- Subscription repos disabled; no-subscription repos enabled
- Packages installed: `bind9`, `jq`, `vim`, `snapd`, `cloud-init`, `apparmor-utils`
- SSH keys copied to Proxmox host
- Resource pools created: `infra`, `dev`, `uat`, `prod`, `templates`
- `image-builder@pve` user with `capi` API token (token saved to `~/image-builder.token` on Proxmox)
- Tag style configured (ordered, full-shape)
- `/var/lib/vz/snippets` directory created for cloud-init snippets

### DNS Server

- BIND9 configured as authoritative for the `.lab` domain
- Dynamic DNS (DDNS) with TSIG key at `/etc/bind/keys/ddns.key`
- Static zone files in `/etc/bind/`; journal/writable files in `/var/lib/bind/`
- AppArmor profile patched with `abi/4.0` header for unix socket rules
- Proxmox host resolves as `pve.lab` / `10.0.0.10`

### Base VM Template (VM ID 9999)

- Ubuntu 24.04 cloud image, 10GB disk, DHCP
- QEMU guest agent, SSH keys for `john` and `ansible` users
- Auto-registers hostname with DNS on boot via DDNS
- **Auto-shuts down after first boot** so `qm template` can convert it unattended.
  Clone it and use a cloud-init "topper" to override the shutdown (see `blank` VM example).

### VMs

| VM                  | ID    | Pool      | Cores | RAM   | Disk   | IP              |
|---------------------|-------|-----------|-------|-------|--------|-----------------|
| Base template       | 9999  | templates | 2     | 2 GB  | 10 GB  | DHCP            |
| Blank (example)     | 777   | dev       | 1     | 1 GB  | 10 GB  | DHCP            |
| PostgreSQL          | 100   | dev       | 4     | 16 GB | 100 GB | 10.0.0.100/24   |
| Cluster API Manager | 10000 | infra     | 2     | 2 GB  | 20 GB  | DHCP (auto-DNS) |

#### Blank VM (ID 777)

- Minimal example showing how to clone the base template with a cloud-init topper
- Topper cancels the auto-shutdown so the VM stays running

#### PostgreSQL (ID 100)

- PostgreSQL 18 + pgvector
- `scram-sha-256` authentication, listens on all interfaces (10.0.0.0/8 allowed)
- `shared_buffers` tuned to 1 GB

#### Cluster API Manager (ID 10000)

- Bootstrap host for Cluster API + CAPMOX
- Runs `kind` cluster with Cluster API controllers
- Uses `image-builder@pve` token to provision Kubernetes node VMs on Proxmox
- CAPI node VM IDs are derived from the Kubernetes version (e.g. `v1.35.3` → VM ID `101353`)

## Architecture

### Network

| Setting        | Value                    |
|----------------|--------------------------|
| Subnet         | 10.0.0.0/24              |
| Gateway        | 10.0.0.1                 |
| Bridge         | vmbr0                    |
| DNS (primary)  | Proxmox host (10.0.0.10) |
| DNS (fallback) | 8.8.8.8                  |

### Directory Structure

```
.
├── init-proxmox.sh                  # Main entry point — runs all init-*.sh scripts
├── root-password                    # Proxmox root password (gitignored)
├── postgres-password                # PostgreSQL password (gitignored)
├── Set-LabDNS.ps1                   # Windows: send only *.lab lookups to lab BIND (NRPT rules; adapters untouched)
├── Reset-DNS.ps1                    # Windows: remove lab rules + undo anything the old scripts changed
├── proxmox/
│   ├── proxmox-setup.sh             # Runs on Proxmox: repos, packages, BIND9, pools, users
│   ├── auto-install/
│   │   ├── answer.toml              # Unattended install config (root hash filled in by init-proxmox.sh)
│   │   └── create-proxmox-auto-iso.sh  # Builds a bootable auto-install USB ISO
│   └── dns/
│       ├── named.conf.local         # BIND9 zone declarations + DDNS policy
│       ├── named.conf.options       # BIND9 options (forwarders, recursion)
│       ├── db.lab                   # Forward zone template for .lab
│       ├── db.10.0.0                # Reverse zone template for 10.0.0.x
│       ├── resolv.conf              # resolv.conf template (points to Proxmox)
│       └── apparmor-named-local     # AppArmor local override for named
├── k8s/
│   └── cluster-api/
│   ├── utils/
│   │   └── k8s_utils.sh             # Shared functions: k8s version, CAPI version, VM ID derivation
│       ├── clusterctl.yaml          # clusterctl config for CAPMOX
│       ├── kind-cluster-with-extramounts.yaml
│       └── proxmox-env.sh           # CAPMOX environment variables
└── vms/
    ├── init-base.sh                 # Creates base template (VM 9999)
    ├── init-blank.sh                # Creates blank example VM (VM 777)
    ├── init-postgres.sh             # Creates PostgreSQL VM (VM 100)
    ├── init-capi-manager.sh         # Creates Cluster API Manager VM (VM 10000)
    ├── base/                        # Base template cloud-init files
    ├── blank/                       # Blank VM cloud-init files
    ├── postgres/                    # PostgreSQL VM cloud-init files
    └── cluster-api-manager/         # Cluster API Manager cloud-init files
```

## Individual Component Setup

```bash
cd vms

# Base template only
./init-base.sh $PROXMOX_IP

# Blank VM only
./init-blank.sh $PROXMOX_IP

# PostgreSQL VM (reads password from ../postgres-password)
./init-postgres.sh $PROXMOX_IP $POSTGRES_PASSWORD

# Cluster API Manager
./init-capi-manager.sh $PROXMOX_IP
```

## VM Creation Pattern

All durable lab VMs **full-clone** from the base template (VM ID 9999) so the template disk can be replaced without tearing down children:

```bash
# Full clone of template (preferred for lab VMs that should outlive base rebuilds)
qm clone 9999 <VM_ID> --name <VM_NAME> --full --pool <POOL>

# Configure resources
qm set <VM_ID> --cores <CORES>
qm set <VM_ID> --memory <MEMORY_MB>

# Resize disk (optional)
qm resize <VM_ID> scsi0 <SIZE>G

# Attach cloud-init topper
qm set <VM_ID> --cicustom "user=local:snippets/<your-cloud-init>.mime"

# Configure networking
qm set <VM_ID> --ipconfig0 "ip=10.0.0.<LAST_OCTET>/24,gw=10.0.0.1"
qm set <VM_ID> --nameserver "<DNS_IP> 8.8.8.8"

# Add tags and start
qm set <VM_ID> --tags "tag1 tag2"
qm start <VM_ID>
```

VM IDs match the last octet of their static IP for easy identification.

## Windows Host Setup

One elevated PowerShell script makes `*.lab` names (and reverse lookups for `10.0.0.x`) resolve
through the lab BIND9 server at `10.0.0.10`. It uses a Windows **NRPT** (Name Resolution Policy
Table) rule, so **only** `.lab` queries go to the lab server. Your network adapters, DHCP, IP
address, normal DNS servers and DNS-over-HTTPS settings are **not changed**.

```powershell
# Run once, in an elevated PowerShell (persists across reboots)
.\Set-LabDNS.ps1

# Preview only
.\Set-LabDNS.ps1 -WhatIf

# Optional: also let short names work ("pve" -> pve.lab) by adding "lab" to the global suffix search list
.\Set-LabDNS.ps1 -AddSearchSuffix

# Remove everything (and undo anything the older versions of these scripts changed)
.\Reset-DNS.ps1
```

**Laptop behaviour:** at home, `pve.lab` etc. resolve via BIND. On any other network (coffee shop,
VPN, hotspot) nothing needs resetting: all non-lab names use that network's DHCP-provided DNS as
normal, and `*.lab` simply fails to resolve. Because the rule is name-based, it does not matter which
adapter (Wi-Fi, Ethernet, dock) you are on.

Notes:

- Test with `Resolve-DnsName` or `ping`. `nslookup` **bypasses NRPT** by design, so it will not show
  the rule working; use `nslookup pve.lab 10.0.0.10` to query BIND directly.
- `Set-LabDNS.ps1` never adds public resolvers or changes the NIC's DNS list. (The older approach of
  pinning the NIC to `10.0.0.10` as its only DNS server broke all name resolution away from home.)
- `-AddSearchSuffix` trade-off: off-network, a mistyped single-word name is also tried as
  `<name>.lab` (fails harmlessly, may add a short delay). `Reset-DNS.ps1` removes only the `lab` entry.
- Many home/guest networks also use `10.0.0.0/24`. On such a network `.lab` queries would be sent to
  whatever device has `10.0.0.10` there (only `.lab` names are affected). Run `Reset-DNS.ps1` if that matters.
- `Set-StaticIPandDNS.ps1` was removed: a static IP only works on one network and was the main cause
  of "no network away from home". For a stable address, make a DHCP reservation on the router.
- Windows 11 DNS-over-HTTPS: NRPT rules take precedence over DoH and adapter DNS, and Windows only
  upgrades to DoH for resolvers in its DoH server list (Cloudflare/Google/Quad9), not `10.0.0.10`,
  so no DoH changes are needed.

## DNS Testing

```bash
# Forward lookup
dig @10.0.0.10 pve.lab

# Reverse lookup
dig @10.0.0.10 -x 10.0.0.10

# From Proxmox host itself
dig @localhost pve.lab
named-checkzone lab /var/lib/bind/db.lab
named-checkzone 0.0.10.in-addr.arpa /var/lib/bind/db.10.0.0
```

From Windows (PowerShell):

```powershell
Resolve-DnsName pve.lab -Server 10.0.0.10   # direct to BIND
Resolve-DnsName pve.lab                     # system resolver (what ping uses)
Test-NetConnection 10.0.0.10 -Port 53
ping pve.lab
```

## SSH Access

```bash
ssh john@<VM_IP>
ssh -i ~/.ssh/ansible ansible@<VM_IP>
```

## Troubleshooting

### Windows can reach 10.0.0.10 but `ping pve.lab` fails

1. Confirm BIND answers: `Resolve-DnsName pve.lab -Server 10.0.0.10` (or `dig @10.0.0.10 pve.lab` from WSL/Proxmox).
2. Confirm the rules exist: `Get-DnsClientNrptRule | Where-Object Comment -eq 'home-lab'` (re-run `.\Set-LabDNS.ps1` if not).
   Show the effective policy: `Get-DnsClientNrptPolicy -Effective`.
3. Test with `Resolve-DnsName pve.lab` / `ping pve.lab`, **not** `nslookup` (nslookup ignores NRPT).
4. Flush cache: `Clear-DnsClientCache`.
5. A third-party VPN or security client may install its own NRPT/DNS policy; check
   `Get-DnsClientNrptPolicy -Effective`. A domain Group Policy NRPT overrides local rules.
6. On Proxmox: `systemctl status named`; open UDP/TCP 53 if the host firewall is enabled.

### Internet DNS broken / no name resolution after running the old lab scripts

The old `Set-LabDNS.ps1` / `Set-StaticIPandDNS.ps1` pinned the adapter(s) to `10.0.0.10` as the only DNS
server (and could set a static IP, disable IPv6 and turn off auto-DoH), which only works at home. Fix:

```powershell
.\Reset-DNS.ps1            # elevated; restores automatic DNS/IP, DoH defaults, removes lab rules
.\Reset-DNS.ps1 -AllAdapters -RenewDhcp   # if an adapter is still without DNS
ipconfig /all               # verify DNS Servers are provided by DHCP
```

Then run the new `.\Set-LabDNS.ps1` if you still want `.lab` names. A reboot may be needed for the
DoH registry restore to take effect.

### BIND9 Not Starting

```bash
systemctl status named
journalctl -u named --no-pager | tail -30
apparmor_parser -r /etc/apparmor.d/usr.sbin.named
```

### `pve.lab` SERVFAIL / "DNS server failure" (zone not loaded)

Symptom: ICMP to `10.0.0.10` works; `Resolve-DnsName pve.lab -Server 10.0.0.10` returns
server failure; reverse may still work.

Cause: after zone files are overwritten, a stale BIND journal can fail load:

```text
zone lab/IN: journal rollforward failed: journal out of sync with zone
zone lab/IN: not loaded due to errors.
```

Fix on Proxmox:

```bash
rm -f /var/lib/bind/db.lab.jnl /var/lib/bind/db.10.0.0.jnl
systemctl restart named
rndc zonestatus lab
dig @10.0.0.10 pve.lab +short   # expect 10.0.0.10
```

`proxmox-setup.sh` now removes these journals whenever it redeploys zone files.
DDNS-registered VM names will re-register on next VM boot / nsupdate.

### Base Template Auto-Shutdown

Expected behavior — the template shuts down after first boot so `qm template` can convert it unattended. Clone the
template and include a cloud-init topper that overrides the shutdown (see `vms/blank/`).

### Cloud-init Not Applying

```bash
# Verify snippet is present
ls -la /var/lib/vz/snippets/

# Check VM config
qm config <VM_ID>

# Force regenerate
qm cloudinit update <VM_ID>
```

### DDNS Key Rotation

The TSIG key at `/etc/bind/keys/ddns.key` is generated once and never rotated by `proxmox-setup.sh` (re-running skips
generation if the file exists). Rotating the key invalidates the secret baked into existing VM templates — rebuild
templates after a rotation.
