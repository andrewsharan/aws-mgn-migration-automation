```markdown
# Azure-to-AWS MGN Agent Installation Automation

Automated bulk installation of the **AWS Application Migration Service (AWS MGN) Replication Agent** across **Microsoft Azure** Linux and Windows virtual machines using **Azure Run Command** (`az vm run-command invoke`).

> **Scope:** Covers automated discovery and non-interactive agent installation (`--no-prompt`) to initiate block-level replication. Test launches and production cutovers are performed separately in the AWS MGN Console.

---

## Directory Structure

```text
aws-mgn-migration-automation/     # Branch: azure
├── generate_inventory.sh         # Discovers running Azure VMs and writes vm_inventory.json
├── migrate_vm.sh                 # Orchestrates parallel agent deployment across Linux & Windows VMs
├── install_mgn_linux.sh          # Downloads and runs the AWS MGN Linux agent installer
├── install_mgn_windows.ps1       # Downloads and runs the AWS MGN Windows agent installer (TLS 1.2)
├── .gitignore                    # Excludes vm_inventory.json, logs/, *.csv, and .env
└── README.md
```
