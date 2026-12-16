```markdown
# GCP-to-AWS MGN Agent Installation Automation

Automated bulk installation of the **AWS Application Migration Service (AWS MGN) Replication Agent** across **Google Cloud Compute Engine** Linux and Windows virtual machines over **Identity-Aware Proxy (IAP-SSH)** (`--tunnel-through-iap`, requiring zero public IP addresses).

> **Scope:** Covers automated discovery and non-interactive agent installation (`--no-prompt`) to initiate block-level replication. Test launches and production cutovers are performed separately in the AWS MGN Console.

---

## Directory Structure

```text
aws-mgn-migration-automation/     # Branch: gcp
├── generate_inventory.sh         # Discovers RUNNING Compute Engine VMs and writes vm_inventory.json
├── migrate_vm.sh                 # Orchestrates parallel IAP-SSH/SCP agent deployment across Linux & Windows
├── install_mgn_linux.sh          # Downloads and runs the AWS MGN Linux agent installer
├── install_mgn_windows.ps1       # Downloads and runs the AWS MGN Windows agent installer (TLS 1.2)
├── .gitignore                    # Excludes vm_inventory.json, logs/, *.csv, and .env
└── README.md
