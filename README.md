<div align="center">

<pre style="display: inline-block; text-align: left;">
    ___         __          _____           _       __      
   /   |  __  _/ /_____    / ___/__________(_)___  / /______
  / /| | / / / / __/ __ \  \__ \/ ___/ ___/ / __ \/ __/ ___/
 / ___ |/ /_/ / /_/ /_/ / ___/ / /__/ /  / / /_/ / /_(__  ) 
/_/  |_|\__,_/\__/\____/ /____/\___/_/  /_/ .___/\__/____/  
                                         /_/                
</pre>

[![macOS](https://img.shields.io/badge/macOS-000000?style=for-the-badge&logo=apple&logoColor=white)](https://apple.com)
[![Windows](https://img.shields.io/badge/Windows-0078D6?style=for-the-badge&logo=windows&logoColor=white)](https://microsoft.com)

</div>

---

## 📂 Project Structure

### 🍎 macOS Tools (`mac/`)

| Script                                                              | Description                                                                            |
| :------------------------------------------------------------------ | :------------------------------------------------------------------------------------- |
| 📋 [get_system_info.sh](mac/get_system_info.sh)                     | Hardware, display Hz, battery, disk, network, security, auto-detected dev tools.       |
| 🍺 [list_homebrew_inventory.sh](mac/list_homebrew_inventory.sh)     | Lists all Homebrew formulae, casks, taps, and services configured.                     |
| 🧾 [list_installed_software.sh](mac/list_installed_software.sh)     | Audits user-installed apps, Homebrew packages, PATH entries, executables, and receipts. |
| 🔎 [check_application_updates.sh](mac/check_application_updates.sh) | Read-only: lists pending updates for Homebrew, other apps, App Store, macOS, npm/pnpm. |
| 🔄 [update_homebrew_packages.sh](mac/update_homebrew_packages.sh)   | Upgrades Homebrew (incl. self-updating casks), reports failures, auto-cleans.          |
| 🧰 [update_standalone_tools.sh](mac/update_standalone_tools.sh)     | Updates tools installed outside Homebrew (codex, agy, rustup, uv tools).               |
| 🟢 [manage_node_version.sh](mac/manage_node_version.sh)             | Updates Node.js via brew, pnpm, fnm, nvm, n, volta, asdf or mise, and verifies it.     |
| 🐍 [manage_python_version.sh](mac/manage_python_version.sh)         | Detects every Python install and EOL status; updates, jumps series, installs, cleans.  |
| 📦 [list_global_node_packages.sh](mac/list_global_node_packages.sh) | Audits global NPM and PNPM packages with versions and file paths.                      |
| 🧹 [clean_residual_app_data.sh](mac/clean_residual_app_data.sh)     | Cleans orphaned app data, old versions, broken links, receipts, junk (never Downloads). |
| ⚡ [manage_pnpm.sh](mac/manage_pnpm.sh)                             | Checks, updates, installs, or repairs PNPM safely.                                     |
| 🧹 [manage_npm.sh](mac/manage_npm.sh)                               | Checks, updates, or repairs NPM isolated to its active release line.                   |

### 🪟 Windows Tools (`win/`)

| Script                                                                  | Description                                                                                  |
| :---------------------------------------------------------------------- | :------------------------------------------------------------------------------------------- |
| 🛒 [manage-application-updates.ps1](win/manage-application-updates.ps1) | Consolidated Winget, Microsoft Store, and NPM app update check.                              |
| 🚗 [manage-driver-updates.ps1](win/manage-driver-updates.ps1)           | Checks Windows Update and, on Dell/Alienware, Dell's catalog for drivers, BIOS and apps.     |
| 🟢 [manage-node-version.ps1](win/manage-node-version.ps1)               | Reports active Node.js release and updates via detected manager or official installer.       |
| 📦 [list-global-node-packages.ps1](win/list-global-node-packages.ps1)   | Lists globally installed NPM and PNPM packages cleanly.                                      |
| ⚡ [manage-pnpm.ps1](win/manage-pnpm.ps1)                               | Controls PNPM installation and updates without mixed methods.                                |
| 🧹 [manage-npm.ps1](win/manage-npm.ps1)                                 | Inspects or updates NPM safely without elevation side-effects.                               |
| 🗑️ [clean-system-junk.ps1](win/clean-system-junk.ps1)                   | Scans and removes temp files, caches and crash dumps to free space (scan-only default).      |
| 🚀 [free-system-resources.ps1](win/free-system-resources.ps1)           | Explains what uses RAM/CPU and, opt-in, stops vendor bloat until reboot (read-only default). |

---

## 🛠️ Setup & Requirements

### 🍎 macOS Setup

- **Shell**: Zsh (default on macOS).
- **Dependencies**: `curl`. Individual utilities utilize `brew`, `node`, `python3`, or `pnpm` if available on PATH. `check_application_updates.sh` also needs `python3` and optionally `mas` (`brew install mas`) to check Mac App Store apps.

```zsh
# Make scripts executable
chmod +x mac/*.sh
```

### 🪟 Windows Setup

- **PowerShell**: Windows PowerShell 5.1 or PowerShell 7+.
- **Package Managers**: `winget` for Windows application management.
- **Privileges**: Normal user privileges for audits. Elevation prompt occurs only upon explicit driver update installation.
- **Dell / Alienware**: `manage-driver-updates.ps1` also reads the official catalog from `downloads.dell.com` (the service tag is not sent; it is only used to print your support page link). Only newer versions are offered, installers must match the catalog SHA256 and carry a Dell signature, and Dell applications are updated only if already installed. BIOS/firmware updates require the charger and their own confirmation, even with `-Yes`. SSD firmware and other vendors' catalogs are not covered.

If script execution is blocked on Windows, enable local script execution for the current user:

```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
```

---

## 🚀 Usage Guide

> 📌 **Note**: Scripts that modify your system always ask for confirmation first (`--yes` / `-Yes` to skip it). `manage_node_version`, `manage_python_version`, the cleanup scripts and the Windows application/driver scripts are read-only unless you pass an explicit flag (`--update` / `-Update` / `--clean` / `-Clean`; for `manage_python_version` also `--jump` / `--install-latest`); `manage_npm` and `manage_pnpm` (and their Windows versions) report and then **ask** before updating, so use `--check` / `-Check` for a strictly read-only run.
>
> 📌 **Exit codes**: `manage_node_version`, `manage_npm` and `manage_pnpm` (macOS and Windows) exit with **10** when an update is available in read-only mode (`manage_python_version` also exits **10** when `--update` runs without confirmation and installs nothing), `0` when up to date, `1` on error and `2` on invalid usage. Update scripts that perform several operations (`clean_residual_app_data`, `update_homebrew_packages`, `update_standalone_tools`, `manage-application-updates.ps1`) exit with `1` if any operation failed.

### 🍎 macOS Terminal Commands

<details open>
<summary><b>System Audit & Inventory</b></summary>

```zsh
# Complete hardware & OS diagnostic report (per-display resolution and refresh rate in Hz, memory use,
# security status, and developer tools auto-detected from PATH, Homebrew and user bin dirs)
./mac/get_system_info.sh

# Concise summary or JSON export for automation
./mac/get_system_info.sh --brief
./mac/get_system_info.sh --json

# Complete Homebrew formula, cask & service inventory
./mac/list_homebrew_inventory.sh

# List installed macOS applications and Homebrew software (interactive pause per section)
./mac/list_installed_software.sh

# Run continuously without prompting between sections
./mac/list_installed_software.sh --no-pause

# Include macOS system apps and system commands (hidden by default)
./mac/list_installed_software.sh --all

# List all global npm and pnpm packages
./mac/list_global_node_packages.sh

# Audit orphaned residual files from uninstalled applications (Read-only)
./mac/clean_residual_app_data.sh

# Interactively clean (each category asks for confirmation):
#  - orphaned app data in ~/Library and /Library (Containers, Caches, Preferences, Cookies...), moved to Trash
#  - orphaned LaunchAgents/LaunchDaemons & package receipts (apps whose bundle is gone; Apple receipts are skipped)
#  - old versioned folders in Application Support, broken symlinks in bin dirs, leftover Homebrew npm
#  - PATH report (duplicates / missing entries and the rc file that sets them; never edited)
#  - general junk: caches, logs, Xcode iOS DeviceSupport cache, npm cache, Trash, iOS backups, Time Machine snapshots
# ~/Downloads is never touched. /Library items and snapshots require sudo.
# iOS backups, the Trash and snapshots always ask for manual confirmation, even with --yes.
# Launch items are only moved to the Trash (never deleted permanently); relative or /Volumes targets are not judged.
# Old-version folders are only flagged when their parent app is no longer installed.
# Any failed operation is printed with the real system error and repeated in a final summary.
# Items macOS protects (Apple caches, Microsoft/Shortcuts group containers) are skipped, not reported as orphans.
./mac/clean_residual_app_data.sh --clean
```

</details>

<details open>
<summary><b>Package & Runtime Updates</b></summary>

```zsh
# List which apps/packages have updates (Homebrew, other apps, App Store, macOS, npm/pnpm).
# Read-only: never installs anything. Exit status 10 = updates available.
./mac/check_application_updates.sh
./mac/check_application_updates.sh --show-untracked   # also list apps that cannot be checked

# Dry-run Homebrew update check
./mac/update_homebrew_packages.sh --dry-run

# Interactive Homebrew upgrade: greedy by default (--no-greedy to skip self-updating casks),
# per-package failure report, deprecated-package warnings, automatic autoremove + cleanup
./mac/update_homebrew_packages.sh

# Update tools installed outside Homebrew (codex, agy, rustup, uv tools)
./mac/update_standalone_tools.sh --dry-run
./mac/update_standalone_tools.sh --only codex --yes

# Check Node.js and Python status (Read-only)
./mac/manage_node_version.sh
./mac/manage_python_version.sh

# Same, without listing packages per Python interpreter
./mac/manage_python_version.sh --no-packages

# Perform Node.js or Python update via detected manager
./mac/manage_node_version.sh --update
./mac/manage_python_version.sh --update   # updates every outdated install that has a supported manager
# Non-interactive --update without --yes installs nothing and exits 10; add --yes to apply.

# Move to the next / latest Python series with the same manager, then keep or fully remove the old one
./mac/manage_python_version.sh --jump next --dry-run    # preview only
./mac/manage_python_version.sh --jump latest --from 3.14
./mac/manage_python_version.sh --jump 3.15 --remove-old   # asks before deleting anything
# If the manager's uninstall fails, nothing is deleted from disk.

# Install the newest Python series next to the existing ones (nothing is removed)
./mac/manage_python_version.sh --install-latest [--manager brew|pyenv|asdf|uv|mise] [--dry-run]

# Remove every Python except the system ones (Apple/Xcode) and the newest installed one
./mac/manage_python_version.sh --clean --dry-run   # preview; python.org/conda installs are listed, never removed
./mac/manage_python_version.sh --clean             # asks before deleting (--yes skips the prompt)

# Check/Repair NPM or PNPM
./mac/manage_pnpm.sh --check   # exit status 10 = update available (also for manage_node_version.sh without --update)
./mac/manage_npm.sh --check
./mac/manage_pnpm.sh
./mac/manage_npm.sh
```

</details>

---

### 🪟 Windows PowerShell Commands

<details open>
<summary><b>Read-Only System & Package Audits</b></summary>

```powershell
# Consolidated Winget & Microsoft Store inventory check
powershell -NoProfile -File .\win\manage-application-updates.ps1 -Inventory

# List installed programs Winget cannot track (it can't update them)
powershell -NoProfile -File .\win\manage-application-updates.ps1 -ShowUntracked

# Skip apps with an unknown installed version (included by default)
powershell -NoProfile -File .\win\manage-application-updates.ps1 -ExcludeUnknown

# Query driver updates (Windows Update; plus BIOS and Dell apps on Dell/Alienware)
powershell -NoProfile -File .\win\manage-driver-updates.ps1 -ListDevices

# Node.js, NPM, and PNPM status audit (Read-only)
powershell -NoProfile -File .\win\manage-node-version.ps1 -Check
powershell -NoProfile -File .\win\list-global-node-packages.ps1
powershell -NoProfile -File .\win\manage-npm.ps1 -Check
powershell -NoProfile -File .\win\manage-pnpm.ps1 -Check

# Scan how much junk (temp, caches, crash dumps) could be freed; deletes nothing
powershell -NoProfile -File .\win\clean-system-junk.ps1

# Explain what consumes RAM/CPU (apps, svchost, startup items); changes nothing
powershell -NoProfile -File .\win\free-system-resources.ps1
```

</details>

<details open>
<summary><b>Application & Driver Updates</b></summary>

```powershell
# Update installed applications
powershell -NoProfile -File .\win\manage-application-updates.ps1 -Update

# Interactive Windows driver updates (prompts for UAC elevation)
powershell -NoProfile -File .\win\manage-driver-updates.ps1 -Update

# Update Node.js, NPM, or PNPM
powershell -NoProfile -File .\win\manage-node-version.ps1 -Update
powershell -NoProfile -File .\win\manage-npm.ps1 -Update
powershell -NoProfile -File .\win\manage-pnpm.ps1 -Update

# Driver update with opt-in automatic system reboot
powershell -NoProfile -File .\win\manage-driver-updates.ps1 -Update -Restart -Yes

# Explicit PNPM installation by standalone installer, npm, or corepack
powershell -NoProfile -File .\win\manage-pnpm.ps1 -Install -InstallMethod Standalone
powershell -NoProfile -File .\win\manage-pnpm.ps1 -Install -InstallMethod Npm
powershell -NoProfile -File .\win\manage-pnpm.ps1 -Install -InstallMethod Corepack

# Delete junk files (run as Administrator to include system caches)
powershell -NoProfile -File .\win\clean-system-junk.ps1 -Clean
# Also empty the Recycle Bin and run Windows component store cleanup
powershell -NoProfile -File .\win\clean-system-junk.ps1 -Clean -IncludeRecycleBin -Deep
# Close browsers/apps that lock caches without asking (otherwise it asks)
powershell -NoProfile -File .\win\clean-system-junk.ps1 -Clean -CloseApps

# Free RAM/CPU until next reboot: stop Razer/Alienware/Dell services (prompts for UAC)
powershell -NoProfile -File .\win\free-system-resources.ps1 -Free
# Stop vendor services/processes without asking (user apps are still asked one by one)
powershell -NoProfile -File .\win\free-system-resources.ps1 -Free -Yes
```

**Run it from any folder** by adding a function to your PowerShell profile (once):

```powershell
if (-not (Test-Path $PROFILE)) { New-Item -ItemType File -Path $PROFILE -Force | Out-Null }
Add-Content $PROFILE "`nfunction clean-junk { & 'C:\dev\auto-scripts\win\clean-system-junk.ps1' @args }"
. $PROFILE

clean-junk                  # scan only
clean-junk -Clean -CloseApps
```

> ⚠️ **Browser caches and security software**: some antivirus suites (for example ESET) block deletion of browser profile folders even for their owner. The script reports these files as `access denied` and does not bypass the protection. Clear those caches from the browser itself instead (`chrome://settings/clearBrowserData`, `edge://settings/clearBrowserData`, `brave://settings/clearBrowserData`, keeping only "Cached images and files" checked).

</details>

> 💡 **Tip**: Use `-Yes` or `--yes` only in automated environments where non-interactive execution is intended.

---

<div align="center">

Made with ❤️ by **[GonzaDev](https://github.com/GanzytoX)**

</div>
