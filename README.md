# pve-moosefs

**MooseFS integration for Proxmox VE**

This plugin enables native support for MooseFS as a storage backend in Proxmox VE.

## ⚠️ Disclaimer

**This project is under active development but should still be considered beta.**

> ⚠️ **Keep backups of your data**. Snapshots are unsafe and may result in data loss. Snapshot support is still under active development and will remain experimental until this warning is removed.
> ⚠️⚠️⚠️ **There is currently a known snapshotting issue with pve-moosefs running in mfsbdev mode discovered 2025-10-04 - a fix is coming ASAP**, eta 1-3 days.

## 📷 Preview

<img width="597" alt="image" src="https://github.com/user-attachments/assets/a3d13281-344e-4ec4-9ed8-7556582e5d5b" />

## ✨ Features

[![Ask DeepWiki](https://deepwiki.com/badge.svg)](https://deepwiki.com/Zorlin/pve-moosefs)

* Native MooseFS support in Proxmox VE
* Support for MooseFS clusters with passwords and subfolders
* Live VM migration across Proxmox hosts with MooseFS-backed storage
* Clean unmounting when MooseFS storage is removed
* MooseFS block device (`mfsbdev`) support for high performance
* Instant snapshots and near instant rollbacks

## 🚧 Planned Features
* Instant cloning

## 🚀 Installation & Usage

### Prerequisites

* **Proxmox VE 9.0 or newer**

### Option 1: Easy Install

1. Upgrade to Proxmox 9.0
2. Download and install both `.deb` packages together from the [Releases](../../releases) page.

### Option 2: Manual Build

1. Upgrade to Proxmox 9.0
2. Clone this repository:

   ```bash
   git clone https://github.com/yourusername/pve-moosefs.git
   cd pve-moosefs
   ```
3. Build both packages:

   ```bash
   make
   ```
4. Install them:

   ```bash
   dpkg -i *.deb
   ```

### Container move fix (issue #50)

Without this fix, if a destination volume can't be deactivated during
`pct move-volume --delete 1`, `pve-container` can delete the source and still
report success. The plugin package patches `/usr/share/perl5/PVE/API2/LXC.pm`
so the move fails and keeps the source. It reapplies the fix when a
`pve-container` upgrade replaces the file, and reverts it when the plugin is
removed. `dpkg -V pve-container` lists the file as modified.

Only an exact match is patched. If Proxmox changes the code, the file is left
alone, the upgrade still finishes, and a warning goes to the terminal and the
system log (`journalctl -t pve-moosefs`). Avoid `pct move-volume --delete` on
that node until the plugin is updated. To check a new version of the file:

```bash
tests/pve-container-patch.sh /path/to/unmodified/LXC.pm
```

### Building the packaged NBD bridge

`make deb` builds the plugin and `pve-moosefs-mfsbdev` companion package.
Build on Debian 13 with a C toolchain, Git, make, the Linux userspace headers
and the usual Debian package tools, including Lintian. The bridge build fetches the pinned
commit over HTTPS from the MooseFS source mirror. For an offline build, pass
`MFSBDEV_SOURCE=/path/to/moosefs` with the pinned commit present in that
checkout.

Install both packages together. The packaged bridge is at
`/usr/libexec/pve-moosefs/mfsbdev`. Existing daemons continue serving their
current devices. Stop and drain a legacy bridge during maintenance so the
next activation starts the packaged executable. Drain legacy bridges on each host before relying on slot reservations across multiple daemons. New mappings on that
bridge use MooseFS shared-access mode for live migration. VM ownership
and fencing remain with Proxmox.


## 🖥️ Mounting MooseFS Storage

### Via GUI

1. Open the **Proxmox Web Interface**
2. Navigate to **Datacenter → Storage**
3. Click **Add → MooseFS** and complete the wizard

### Via Command Line

```bash
pvesm add moosefs moosefs-vm-storage --path /mnt/mfs
```

This command creates a custom storage named `moosefs-vm-storage` using the MooseFS plugin.

#### Optional parameters:

* `--mfsmaster <hostname>` — specify the MooseFS metadata server
* `--mfspassword <password>` — use if your MooseFS export requires authentication
* `--mfssubfolder <folder>` — mount a subfolder rather than the root of the MooseFS volume
* `--mfsport <port>` — mount a MooseFS filesystem that uses a custom master port

## 🙏 Credits

**Contributors:**

* [@Zorlin](https://github.com/Zorlin) — Principal author, testing, automation and quality control
* [@anwright](https://github.com/anwright) — major fixes, snapshots, and cleanup
* [@pkonopelko](https://github.com/pkonopelko) — general advice and support

**Inspiration and references (for plugin skeleton and packaging):**

* [mityarzn/pve-storage-custom-mpnetapp](https://github.com/mityarzn/pve-storage-custom-mpnetapp)
* [ServeTheHome Forums](https://forums.servethehome.com/index.php?threads/custom-storage-plugins-for-proxmox.12558/)
* Official Proxmox GlusterFS and CephFS storage plugins

## Changelog

### v0.1.11 - Major Reliability and Safety Release (2025-11-07)

**Critical Fixes:**
* **Fixed:** Multi-disk VMs can now hot-migrate successfully ([#54](https://github.com/moosefs/pve-moosefs/issues/54))
  - Added intelligent retry logic with exponential backoff for NBD mapping
  - Resolves "link exists" errors when migrating VMs with multiple disks
  - Improved race condition handling during concurrent disk operations

* **Fixed:** Windows VMs with TPM 2.0 now start correctly ([#51](https://github.com/moosefs/pve-moosefs/issues/51))
  - Enhanced TPM state directory path resolution
  - Automatic creation of TPM directories with proper permissions
  - Ensures compatibility with Windows 11 TPM requirements

* **Fixed:** LXC storage migration safety and data corruption ([#50](https://github.com/moosefs/pve-moosefs/issues/50))
  - Graceful cleanup on allocation failures prevents orphaned resources
  - Improved error handling prevents cascade failures during cleanup
  - Snapshot operations now safely unmap NBD before execution

* **Fixed:** LXC resize and creation with mfsbdev ([#52](https://github.com/moosefs/pve-moosefs/issues/52))
  - Create image files before NBD mapping (mfsbdev requirement)
  - Better error messages for NBD module and device availability
  - Improved NBD device handling and LXC compatibility

* **Fixed:** LXC snapshot backups with taint mode ([#48](https://github.com/moosefs/pve-moosefs/issues/48))
  - Proper path untainting for vzdump compatibility
  - Enhanced snapshot operation safety

* **Fixed:** NBD daemon crashes during snapshot operations ([#53](https://github.com/moosefs/pve-moosefs/issues/53))
  - Added `with_nbd_unmapped` wrapper for safe snapshot operations
  - Prevents daemon crashes by unmapping before snapshots

* **Fixed:** Helpful error messages when MooseFS master unreachable ([#38](https://github.com/moosefs/pve-moosefs/issues/38))
  - Clearer diagnostics for connection issues

**New Features:**
* Multiple MooseFS cluster support via `mfsnbdlink` property
* Rust-based patch generator tool for easier development
* UI support for mfsnbdlink configuration

**Reliability Enhancements:**
* Graceful cleanup on allocation failures
* Snapshot safety wrapper prevents daemon crashes
* Improved NBD device collision detection
* Better error handling for concurrent storage operations
* Enhanced logging for troubleshooting

**Known Issues:**
* [#47](https://github.com/moosefs/pve-moosefs/issues/47): Post-migration mfsbdev state preservation under investigation

**Note:** This release represents a major step toward production-grade reliability. As always, maintain backups and test in non-production environments first.

### v0.1.10 - Critical bug fixes

  * Improve mount detection, fix subfolder bug in bdev adapter
  * Improve NBD handling
  * Only allow "raw" image type in bdev mode
  * Further NBD logic fixes and tuning
  * Fix issue with free_image SUPER delegation
  * Fix volume attributes/notes
  * Switch to mfsrmsnapshot instead of rm for snapshots
  * Add mfsport support
  * Support optional password for mfsbdev

### v0.1.7 - Critical Bug Fixes

* Fixes rare but major crash condition for VMs and LXCs
* Adds support for Proxmox VE 9.0

### v0.1.5 - Bug Fixes

* Improvements to LXC snapshot support
* Reduced debugging log noise

### v0.1.4 – Bug Fixes

* Multiple small and defensive fixes
* Improved support for LXC
* Enhancements for live migration, unmapping, and cloning

### v0.1.3 – New Features

* Full support for MooseFS block device (`mfsbdev`)

### v0.1.2 – Initial Block Device Support

* Basic `mfsbdev` support added

### v0.1.1 – Enhancements

* GUI support for container storage
* Allowed leading `/` in `mfssubfolder` paths

### v0.1.0 – Initial Release

* Core features implemented
* MooseFS mount/unmount and shared storage setup
* **Snapshots not functional in this version**
