# AWS MGN Migration Automation

Reusable automation framework for bulk onboarding of Linux and Windows source virtual machines into **AWS Application Migration Service (AWS MGN)** from **Microsoft Azure** and **Google Cloud Platform (GCP)**.

> **Scope:** Automates **Phase 1 (Agent Installation & Replication Initiation)** across source VMs. Subsequent MGN lifecycle phases—replication settings tuning, launch template configuration, test launches, and production cutover—are managed separately in AWS MGN.

---

## Repository Branch Architecture

Each cloud provider is maintained in an isolated branch so operators can clone only the environment needed for a customer engagement:

| Branch | Cloud Source | Remote Execution Transport | Key Scripts |
| :--- | :--- | :--- | :--- |
| **`main`** | Documentation & Overview | N/A | `README.md` |
| **`azure`** | Microsoft Azure VMs | Azure Managed Run Command (`az vm run-command invoke`) | `generate_inventory.sh`, `migrate_vm.sh`, `install_mgn_linux.sh`, `install_mgn_windows.ps1` |
| **`gcp`** | Google Cloud Compute Engine VMs | GCP IAP-SSH (`gcloud compute ssh --tunnel-through-iap`) | `generate_inventory.sh`, `migrate_vm.sh`, `install_mgn_linux.sh`, `install_mgn_windows.ps1` |

---

## Quick Start

Clone only the target cloud branch for your migration wave:

```bash
# For Azure-to-AWS migrations
git clone -b azure --single-branch [https://github.com/andrewsharan/aws-mgn-migration-automation.git](https://github.com/andrewsharan/aws-mgn-migration-automation.git) azure-mgn-migration

# For GCP-to-AWS migrations
git clone -b gcp --single-branch [https://github.com/andrewsharan/aws-mgn-migration-automation.git](https://github.com/andrewsharan/aws-mgn-migration-automation.git) gcp-mgn-migration
