# pve-moosefs

MooseFS storage plugin for Proxmox VE.

The plugin adds MooseFS to Proxmox VE as a storage type named `moosefs`. One storage entry serves the whole Proxmox cluster: the plugin mounts MooseFS on each node that the entry covers. Raw disks can be presented to virtual machines as block devices. Snapshots, clones, and templates are made with MooseFS snapshots, so they take the same time for a disk of any size.

It works with both MooseFS Community Edition and MooseFS Pro.

<img width="597" alt="pve-moosefs in the Proxmox web interface" src="https://github.com/user-attachments/assets/a3d13281-344e-4ec4-9ed8-7556582e5d5b" />

## Requirements

- **Proxmox VE 9.3.1 or newer** on every node that has the plugin. The package depends on `pve-manager` 9.3.1 and `libpve-storage-perl` 9.1.26.
- **The MooseFS client package** on every node, from either edition: `moosefs-client` or `moosefs-pro-client`, from the MooseFS package repository.
- **An export entry that admits the nodes** with read-write access and `maproot=0`. Proxmox runs as `root`. Without `maproot`, MooseFS maps `root` to uid 999, and Proxmox cannot create disks.
- **`admin` on that export entry if you make templates.** A template disk gets the MooseFS `immutable` attribute, and only a session with `admin` can set it.

An export entry that meets all four requirements, in `mfsexports.cfg` on the Master Server:

```
192.0.2.0/24    /    rw,alldirs,admin,maproot=0
```

## Install

Install the package on every node that will use the storage:

```bash
curl -LO https://github.com/moosefs/pve-moosefs/releases/download/v0.4.1/libpve-storage-custom-moosefs-perl_0.4.1-1_amd64.deb
apt install ./libpve-storage-custom-moosefs-perl_0.4.1-1_amd64.deb
```

Use `apt`, not `dpkg -i`: `apt` also installs the dependencies, such as `patch`. To upgrade, install the package of the new release the same way.

### What the package changes on the node

- **Four Proxmox files get small patches.** The patches enable instant full clones and fix the storage totals in the GUI:

  | File | Package | Change |
  |---|---|---|
  | `/usr/share/perl5/PVE/QemuServer.pm` | `qemu-server` | full clones of VM disks on the same storage are made at once |
  | `/usr/share/perl5/PVE/LXC.pm` | `pve-container` | full clones of container volumes on the same storage are made at once |
  | `/usr/share/perl5/PVE/API2/LXC.pm` | `pve-container` | a failed volume move does not delete the source volume |
  | `/usr/share/pve-manager/js/pvemanagerlib.js` | `pve-manager` | the Datacenter summary counts each MooseFS instance once |

  The package re-applies the patches when an upgrade of one of those packages replaces a file. A patch that no longer applies is skipped with a warning in the system log (tag `pve-moosefs`). Proxmox then uses its default behavior for that feature. Removing the package reverts the patches. Because of the patches, `dpkg --verify` lists these four files as modified.
- **Its own `mfsbdev`**, at `/usr/libexec/pve-moosefs/mfsbdev`. The plugin uses this build for block devices, not the `mfsbdev` from the client package. It is MooseFS CE 4.59.3 with the password-retention fix from [Zorlin/moosefs-mfsbdev-patches](https://github.com/Zorlin/moosefs-mfsbdev-patches).
- **`/etc/logrotate.d/pve-moosefs`**, which rotates the debug log weekly. See [Troubleshooting](#troubleshooting).
- **`/usr/lib/modprobe.d/pve-moosefs-nbd.conf`**, which sets `nbds_max=64` for the `nbd` module. A node can map up to 64 block devices. To change this, put another value in `/etc/modprobe.d/pve-moosefs-nbd.conf`.

## Add a storage

**GUI:** Datacenter → Storage → Add → MooseFS. MooseFS is listed under the custom plugins.

**Command line:**

```bash
pvesm add moosefs moosefs-vm --path /mnt/pve/moosefs-vm --mfsmaster mfsmaster.example.com --content images,rootdir
```

| Option | Dialog field | Meaning | Default |
|---|---|---|---|
| `--path` | Path | Mount point on each node. Cannot be changed later. | required |
| `--mfsmaster` | MooseFS Master | Host name or address of the Master Server | `mfsmaster` |
| `--mfsport` | Master Port | Client port of the Master Server | `9421` |
| `--mfssubfolder` | Subfolder | Directory of the instance to mount as the storage root. Create it first. | `/` |
| `--mfspassword` | Password | Password of the export entry | none |
| `--mfsbdev` | Use Block Device | Present raw disks as block devices | off |
| `--mfsnbdlink` | NBD Socket | Socket of the block device daemon for this storage | `/dev/mfs/nbdsock` |

The usual Proxmox options such as `--content` and `--nodes` work as for any storage. A new storage is marked as shared. The dialog does not show that option. To change it, run `pvesm set <ID> --shared 0`.

The password is stored in `/etc/pve/priv/storage/<ID>.pw`, which only `root` can read, and not in `storage.cfg`. Set the password in the storage even if `/etc/mfs/mfsmount.cfg` has one: the NBD bridge does not read that file. The mount does, as `mfsmount` always does, so options in it apply to the storage's mount unless the storage sets them. A password that an older version saved in `storage.cfg` moves when you set it again with `pvesm set`.

### How the storage is mounted

Do not mount MooseFS yourself and do not add it to `/etc/fstab`. When Proxmox activates the storage on a node, the plugin mounts it as the systemd unit `pve-moosefs-mount@<escaped path>.service`.

The mount uses `mfsioretries=99999999`, so an operation waits through a MooseFS outage instead of failing. A Proxmox command with its own time limit reports a timeout instead. For example, if MooseFS cannot store a new chunk, creating a disk ends with `command timed out`.

## Block devices or files

With `--mfsbdev 1`, each raw disk is presented to its VM as `/dev/nbdN` instead of as a file on the mount. For the default socket, the daemon runs as `pve-moosefs-bdev.service`. The plugin loads the `nbd` module when it needs it. Such a storage accepts only raw disks. These volumes stay files on the mount: volumes of 8 MiB or less (such as EFI disks, TPM state, and cloud-init drives), VM state, and snapshots.

Every disk is mapped with `map -i` (ignore locks), so the target node of a live migration can map a disk that the source node still has mapped.

The choice applies to the whole storage. To choose for each disk, create two storages, each with its own subfolder (create the subfolders first):

```bash
pvesm add moosefs moosefs-bdev --path /mnt/pve/moosefs-bdev --mfsmaster mfsmaster.example.com --mfssubfolder bdev --content images,rootdir --mfsbdev 1
pvesm add moosefs moosefs-file --path /mnt/pve/moosefs-file --mfsmaster mfsmaster.example.com --mfssubfolder files --content images,rootdir
```

To switch a disk later, use Move disk, or Move volume for a container. The move copies the data. Do not point two storages at the same subfolder. A second block device storage with another Master Server, port, or subfolder needs its own `--mfsnbdlink`. The plugin refuses to use a socket that another block device storage on the node needs for a different Master Server, port, or subfolder, and the error names the storage to give its own socket.

## Snapshots, clones, and templates

For raw and qcow2 disks, the plugin uses `mfsmakesnapshot`. A MooseFS snapshot copies a file of any size at once. The copy shares data with the original until either is written.

- **Snapshots** are files in `images/<VMID>/snaps/<snapshot>/` under the mount point. A rollback replaces the disk with that file.
- **Clones**, linked or full, on the same storage are made at once, from the current state or from a snapshot. Proxmox reports `copied at once on MooseFS`. A clone is an independent disk.
- **Templates**: the disk is renamed from `vm-` to `base-`, becomes read-only, and gets the `immutable` attribute. This needs `admin` on the export entry. If the attribute can't be set, the disk is put back as it was.

A qcow2 disk's snapshots are taken this way, also while its VM runs, and not inside the qcow2 file. Some qcow2 disks keep taking snapshots inside the file, as Proxmox does by default:

- A disk that already has snapshots inside it keeps them together. Once they are all deleted, its next snapshot is a MooseFS snapshot.
- A linked clone made by an earlier version names its template disk as a backing file, which a copy elsewhere could not find.

A storage migration that would take the snapshots along is refused for a disk with MooseFS snapshots, as for raw disks.

These still copy block by block: clones and moves to another storage, a full clone to another format, a full clone of a running VM without a snapshot, EFI disks, TPM state, vmdk disks, and qcow2 disks that keep snapshots inside the file.

## Remove a storage

`pvesm remove <ID>` deletes the entry and its password file. On the node where you run it, it also unmounts the storage and stops its NBD bridge. The bridge keeps running if another storage on the node uses the same socket, or if a disk is still mapped, so that no guest loses its disk. It then says how to stop it.

Proxmox runs the removal only on that node. On every other node that the storage covered, unmount it, and for a block device storage, stop its bridge:

```bash
umount <path>
systemctl stop pve-moosefs-bdev.service   # default socket
systemctl stop "$(systemd-escape --path --template=pve-moosefs-bdev@.service <socket>)"   # --mfsnbdlink
```

## Check that it works

```bash
pvesm status --storage moosefs-vm
```

The storage is `active`. Its total is the space of the MooseFS instance, not of the node's disk. `df <path>` shows `mfs#<master>:<port>/<subfolder>`. For a block device storage, `pvesm path <volume>` returns a `/dev/nbdN` device.

## Troubleshooting

- **`cannot change MooseFS flag 'immutable' … Operation not permitted`** when you make a template: the export entry lacks `admin`. The disk is left as it was, but Proxmox has already marked the VM as a template. Add `admin`, then run `qm set <VMID> --delete template` and make the template again.
- **`Permission denied` when you create a disk:** the export entry lacks `maproot=0`.
- **`command timed out` when you create or write a disk:** MooseFS cannot store the data. Check the Chunkservers and the storage class of the directory. The `qemu-img` process stays waiting until MooseFS can write.
- **Logs:** patching messages are in the system log under the tag `pve-moosefs`. The plugin can also write a debug log, `/var/log/mfsplugindebug.log`. It is off by default. To turn it on for a node, run `mkdir -p /etc/pve-moosefs && touch /etc/pve-moosefs/debug`. Delete that file to turn it off.

## Build from source

```bash
git clone https://github.com/moosefs/pve-moosefs.git
cd pve-moosefs
make
apt install ./libpve-storage-custom-moosefs-perl_*.deb
```

The build fetches the `mfsbdev` fork with `git` and compiles it, so the build host needs `git`, a C toolchain, and `lintian`.

## Credits

- [@Zorlin](https://github.com/Zorlin): principal author, testing, automation, and quality control
- [@anwright](https://github.com/anwright): major fixes, snapshots, and cleanup
- [@pkonopelko](https://github.com/pkonopelko): general advice and support

Plugin skeleton and packaging were inspired by [mityarzn/pve-storage-custom-mpnetapp](https://github.com/mityarzn/pve-storage-custom-mpnetapp), the [ServeTheHome forums](https://forums.servethehome.com/index.php?threads/custom-storage-plugins-for-proxmox.12558/), and the GlusterFS and CephFS storage plugins of Proxmox.

## License

The plugin is licensed under the GNU Affero General Public License v3.0, see [LICENSE](LICENSE). The bundled `mfsbdev` is MooseFS code under GPL-2.0, see `copyright`.
