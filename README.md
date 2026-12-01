![OneSwap Logo Color](https://github.com/OpenNebula/one-swap/assets/92747003/a770a3e2-2774-4682-ab36-c18d6e75f442)

# OneSwap

OneSwap is a command-line tool designed to simplify converting Virtual Machines from vCenter to OpenNebula. It supports `virt-v2v` and `qemu-img` conversion and is able to import Open Virtual Appliances (OVAs) previously exported from vCenter/ESXi environments.

OneSwap has been used in the field with a 96% success rate in converting VMs automatically, greatly simplifying and speeding up the migration process.

When OpenNebula Image or VM Template allocation fails, OneSwap reports the
OpenNebula API error directly and stops the current conversion. OneSwap waits
until OpenNebula has copied each image (`img_wait` limits the wait), and a
failed copy stops the conversion with the OpenNebula error. The images that the
failed conversion created are deleted once OpenNebula has finished copying
them, so that a retry can use their names; when OneSwap is interrupted, the
images still being copied are named for a later deletion instead.

VM names may contain spaces and shell special characters. Without
`http_transfer`, OpenNebula imports the disks from local paths that hold the VM
name, and its datastore drivers do not accept an apostrophe in such a path, so
a VM name with an apostrophe is refused before the conversion starts: enable
`http_transfer` or rename the VM.

The full documentation is available in the in the [OpenNebula documentation](https://docs.opennebula.io/stable/):

  - For guide on converting Virtual Machines from vCenter to OpenNebula, see [Migrating VMs with OneSwap](https://docs.opennebula.io/stable/software/migration_from_vmware/oneswap/)
  - For guides on importing OVAs and VMDKs, see [Managing OVAs and VMDKs](https://docs.opennebula.io/stable/software/migration_from_vmware/import_ova/)

## System Requirements

The following packages must be installed on the conversion host:

| Package | Required for |
|---------|-------------|
| `virt-v2v` | All standard conversion modes |
| `guestfs-tools` | Context injection, `--virtio`, `--win-qemu-ga` (requires ≥ 1.49.9 for those options) |
| `qemu-img` | All conversion modes |
| `ovmf` | Migrating UEFI guests (provides OVMF firmware for x86-64); without it `virt-v2v` will fail with *"cannot find firmware for UEFI guests"* |
| `guestfish` / `virt-inspector` | Windows context injection and disk inspection |
| `nbdkit` (with VDDK plugin) | `--vddk` transfers; Debian/Ubuntu packages do not ship the VDDK plugin — see [VDDK Transfer Support](#vddk-transfer-support) |

When installing OneSwap via the provided packages all dependencies are installed automatically. If deploying from source, the dependencies listed in the table above must be installed manually using the system package manager.

### Non-root libguestfs

When OneSwap is executed as a non-root user, libguestfs/supermin may fail if
the user cannot read the host kernel image under `/boot/vmlinuz-*`. In that
case, configure a prebuilt libguestfs appliance with `:libguestfs_path:` or
pass `--libguestfs-path`.

Detailed setup steps are documented in the OpenNebula documentation.

## Windows CompactOS Support

Windows guests that use NTFS system compression (CompactOS / WOF) fail
conversion with `inspection could not detect the source guest` /
`No root device found`, because the ntfs-3g inside the libguestfs appliance
cannot read WOF-compressed system files. You can check a guest from an
elevated prompt with:

```
compact /compactos:query
```

To enable CompactOS support, run once on each migration host (as root):

```
/usr/lib/one/oneswap/scripts/setup_ntfs_wof.sh
```

The script reuses an already installed `ntfs-plugin-80000017.so`, or you can
provide one explicitly:

```
/usr/lib/one/oneswap/scripts/setup_ntfs_wof.sh --plugin /path/to/ntfs-plugin-80000017.so
```

If no plugin is available, Debian/Ubuntu hosts build the
[ntfs-3g-system-compression](https://github.com/ebiggers/ntfs-3g-system-compression)
plugin from source. The plugin is packed as a supermin.d overlay so every
libguestfs appliance rebuild includes it automatically (no fixed appliance or
`LIBGUESTFS_PATH` needed). The source-build fallback requires internet access,
or an internal mirror via the `NTFS_WOF_REPO_URL` environment variable.

Windows guests using the `vd` device prefix require VirtIO block drivers to
boot. OneSwap warns before conversion when no `virtio_path` is configured for
that case; configure it in `oneswap.yaml` or pass the existing VirtIO CLI option.

## VDDK Transfer Support

`--vddk` transfers require the nbdkit VDDK plugin, which Debian/Ubuntu
packages do not ship (on RHEL install the `nbdkit-vddk-plugin` package). To
build and install it, run once on each migration host (as root):

```
/usr/lib/one/oneswap/scripts/setup_nbdkit_vddk.sh
```

The script builds the nbdkit version matching the installed distro package
and copies only the VDDK plugin into nbdkit's plugin directory. It requires
internet access, or an internal mirror via the `NBDKIT_REPO_URL` environment
variable.

VDDK mode is also required for VMware vSAN-backed VMDKs. vSAN disks are
object-backed and are not available through the classic vCenter datastore
`*-flat.vmdk` download path used by the non-VDDK and hybrid transfer modes.

To convert VMs stored on a vSAN datastore, configure VDDK:

```yaml
:vddk_path: '/opt/vmware-vix-disklib-distrib/'
```

Optionally pass `--vddk-config /path/to/vddk.conf` or set
`:vddk_config: '/path/to/vddk.conf'` in YAML. This option requires VDDK transfer mode (`--vddk` or `:vddk_path:`).
It works with both VMware VDDK and OpenVDDK, including Delta base transfers.
Use an absolute path to a readable configuration file. Without it, behavior
is unchanged.

VMware VDDK example:

```ini
vixDiskLib.nfcAio.Session.BufSizeIn64KB = "32"
```

OpenVDDK example:

```ini
OpenVDDK.nbd.sessions = "4"
vixDiskLib.nfcAio.Session.BufSizeIn64KB = "32"
```

Here `32` means a 2 MiB buffer; multiple NFC sessions are specific to OpenVDDK.
Tuning mainly benefits NBD/NBDSSL reads. Values depend on storage, network,
CPU and concurrent migrations; larger buffers and more sessions consume
additional ESXi NFC memory. Increased disk read performance does not necessarily
imply the same improvement in total migration time. See the
[OpenVDDK tuning guide](https://github.com/openvddk/openvddk/blob/main/docs/TUNING.md).

## VM Hardware Profile Options

OneSwap can override the target KVM machine type and CPU model settings used in
the generated OpenNebula VM template.

Example:

```yaml
:cpu_model: 'Skylake-Server-noTSX-IBRS'
:cpu_features:
  - arch-capabilities
  - ssbd
  - stibp
  - md-clear
:machine: 'q35'
```

The generated template contains:

```text
CPU_MODEL=[
  MODEL="Skylake-Server-noTSX-IBRS",
  FEATURES="arch-capabilities,ssbd,stibp,md-clear" ]

OS=[
  MACHINE="q35" ]
```

`cpu_features` can be provided either as a YAML array or as a comma-separated
string and requires `cpu_model` to be set.

VDDK can also be used with `--delta` for the initial/base disk transfer on
non-vSAN VMware datastores:

```
oneswap convert <vm> --delta --vddk /opt/vmware-vix-disklib-distrib/
```

Delta migration with VDDK requires the same relevant vCenter disk-access
permissions as full VDDK conversion. SSH access to the ESXi host is still
required, either passwordless or with `--esxi-user`/`--esxi-pass`: VDDK is
used only for the initial/base disk transfer; the snapshot handling and the
final delta synchronization still use SSH.

The `:vddk_path:` setting in `oneswap.yaml` can be used instead of the CLI
option. vSAN-backed disks still do not support `--delta`; use full VDDK
conversion for vSAN. With `--delta`, the `:esxi_ip:`, `:custom_convert:`,
`:hybrid:`, `:download_stripes:`, `:fallback:`, `:clone:` and `:shift:`
settings of `oneswap.yaml` are ignored; given on the command line, these
options cannot be combined with `--delta`.

Delta migration applies SEsparse snapshot deltas. ESXi creates them on VMFS6
datastores, and for disks of 2 TB or larger on VMFS5. Other snapshot formats,
such as those of NFS datastores without native snapshot support, are rejected
before the base disk copy starts. The `sesparse` tool installed with OneSwap
must be built from this repository to read the snapshot headers of ESXi 8.

## Dry-run Estimates

OneSwap can estimate migration time without running the full conversion. Dry-run
reports estimate basis, rates, phase durations, and confidence.

Regular dry-run:

```
oneswap convert <vm> --dry-run
```

Optional OpenNebula import benchmark:

```
oneswap convert <vm> --dry-run --benchmark-import
```

Optional source export benchmark:

```
oneswap convert <vm> --dry-run --benchmark-export
```

`--benchmark-import` measures the OpenNebula image import path using a
temporary image. `--benchmark-export` creates a temporary file on the VM's
source datastore and measures the VMware datastore download path. Both store
mode-specific metrics for future estimates.

### Delta Dry-run Workflow

Staged delta migration can prepare the base disks while the source VM keeps
running, estimate the final phase, and then commit during the downtime window.

```
oneswap convert <vm> --delta --delta-prepare
oneswap convert <vm> --dry-run --delta
oneswap convert <vm> --dry-run --delta --benchmark-import
oneswap convert <vm> --delta --delta-commit
oneswap convert <vm> --delta --delta-cleanup
```

When OneSwap runs on a worker host, enable `http_transfer` so the OpenNebula
frontend can fetch images over HTTP. Local-path mode requires OneSwap to run on
the OpenNebula frontend, or `work_dir` to be shared at the same absolute path
on the frontend.

Do not leave the VMware snapshot created by `--delta --delta-prepare` active
indefinitely. Either finish with `--delta --delta-commit` or run
`--delta-cleanup` if aborting or postponing the migration.

Prepare also runs `virt-v2v-in-place` on throwaway overlays of the base disk
copies, so a guest it cannot convert stops the prepare, while the VM still
runs, instead of failing the commit after the shutdown. This check cannot write
to a filesystem that the running guest keeps in use, such as the NTFS of a
running Windows guest; the conversion of such a guest is then only checked by
the commit. Running
`--delta-prepare` again replaces the previous prepare, also an interrupted one,
and removes its snapshot. Before and after shutting the VM
down, `--delta-commit` checks that the prepared snapshot is still the active
one: if a snapshot was taken or removed, or a disk was added or removed after
the prepare, prepare again. A commit that fails before the guest conversion can
be retried with `--delta-commit`. If the guest conversion fails or is
interrupted, the base disk copies are discarded and the migration has to start
again. If the import into OpenNebula fails afterwards, the migrated disks are
kept and the images of the failed import are deleted: retry the import with
`--delta-commit` while the VM stays powered off. Once the VM has run again,
its migrated disks are outdated and the retry is refused. When `--img-wait`
ends the wait for the image copies first, the migrated disks stay until the
images are READY; `--delta-cleanup --delete-after` then removes them.
To roll back, power the VM on and run `--delta-cleanup`. The commit shuts the
guest down through VMware Tools, and powers it off only when they are not
installed; with Tools installed but not running, shut the guest down first.
Independent disks are not part of VMware snapshots, so delta migration does not
support them.

For detailed behavior, metric selection, confidence levels, and examples, see
the official OpenNebula documentation.

## NetApp Shift Conversion

With `--shift`, the VMDK-to-qcow2 disk conversion is delegated to a
[NetApp Shift Toolkit](https://docs.netapp.com/us-en/netapp-solutions/shift-toolkit/shift-overview.html)
appliance instead of virt-v2v. Shift converts on the ONTAP storage side
(FlexClone based), so the disks never travel through the OneSwap worker.
OneSwap still gathers VM properties from vCenter, runs the guest
customization (context, VirtIO, QEMU Guest Agent) and creates the OpenNebula
images and template.

Prerequisites:

- Two sites: a source site (the vCenter OneSwap gets as `--vcenter`, matched by
  name or address, plus its ONTAP), and a destination site with
  hypervisor KVM on the same ONTAP. OneSwap uses them if they exist, and
  creates whichever is missing when given the ONTAP cluster management address
  and credentials (`--shift-ontap`, `--shift-ontap-user`, `--shift-ontap-pass`);
  the source site gets the `--vcenter` credentials. They can also be created in
  the Shift UI.
- The source NFS datastore mounted locally on the OneSwap host
  (`--shift-mount`); Shift writes `<vm-name>.qcow2` (plus
  `<vm-name>_1.qcow2`, ... for additional disks) at the root of its volume.
- `virt-v2v-in-place` installed on the conversion host. **NOTE:** You may need
  to add `/usr/libexec` to your path after installing this package.
- vCenter credentials, same as any other conversion mode: the VM properties,
  NICs and tags the OpenNebula template is built from still come from vCenter,
  even though the disks do not.

Power state is awkward, and the two Shift operations disagree about it:

- The **compliance check** wants the VMs powered **on**, and reports
  powered-off ones as failed. The conversion then runs perfectly well, so
  OneSwap only prints that check as a warning. Any other failed check stops
  the run, naming the check and the VMs; `--shift-skip-compliance` skips the
  check altogether. Shift runs the check in the background, so OneSwap gives
  a new blueprint 20 seconds to settle first, then waits up to 5 minutes for
  the result.
- The **convert** execution wants them powered **off**, and rejects the
  trigger otherwise (`ERSCSTEX022`, naming the offenders, and checking every
  VM in the blueprint rather than just the one being imported). This is the
  dismissable warning the Shift UI shows with a "Continue" button;
  `--shift-ignore-running-vms` is the same override, and OneSwap names the
  flag in the error so a failed run tells you how to retry.

Converting a running VM uses a point-in-time snapshot, so the resulting disks
are crash-consistent rather than quiesced — fine for most guests, but not for
a database you care about. Powering the VM down first is still the safer path.

So powered-off VMs need nothing extra, and running ones need the override:

```
# Any mix of running and powered-off VMs; the running ones are converted from a snapshot
oneswap convert $VOPTS $SOPTS --shift-ignore-running-vms
```

Importing is unaffected by either: once the disks exist, OneSwap only reads
qcow2 files from the mount, so power state and snapshots are irrelevant. That
is why the powered-off/no-snapshot preconditions the other modes enforce are
skipped in Shift mode — and Shift's own clone leaves a snapshot behind anyway.

For each batch, OneSwap creates a resource group and a blueprint holding
exactly the requested VMs (named `oneswap-<date>-<time>-rg` and `-bp`), so
that one execution converts them all in parallel. A single VM gets a blueprint
of its own. How many VMs go in a batch is up to you; OneSwap sets no limit.
By default OneSwap deletes nothing afterwards: the resource group, the
blueprint and the converted disks stay until you remove them.
With `--shift-cleanup`, once every VM of the run is imported, OneSwap clears
the blueprint's executions, deletes the blueprint and its resource groups
(unless they hold VMs the run didn't import), and deletes the converted disks
still on the mount. A later run for the same VMs then creates a new blueprint,
and Shift converts them again from their current disks. If OneSwap creates the
resource group but Shift then refuses the blueprint, the resource group is
deleted again, so the same command can simply be re-run.

The VMs of a batch must all be on one NFS datastore, since `--shift-mount`
covers one. Shift writes to the root of the ONTAP volume behind it; OneSwap
takes the volume name from the end of its NFS path, or from `--shift-volume`
when the volume is mounted elsewhere than its default junction path. A VM can
be in one resource group only, so converting it again means deleting the
group holding it first, which `--shift-cleanup` does after each import.

```
# Unless you define these in the config file
SOPTS='--shift https://<shift-ip> --shift-user admin --shift-pass ... --shift-mount /mnt/shift'

# Which VMs Shift can convert (every disk on an NFS datastore), their
# datastore, and the resource group already holding any of them
oneswap list vms $SOPTS --vcenter <vcenter>

# Check everything first and see what would happen, without changing anything
oneswap convert $VOPTS $SOPTS --vms vm-web-01,vm-db-01 --dry-run

# Create a blueprint for these VMs, convert them in one execution, and import them
oneswap convert $VOPTS $SOPTS --vms vm-web-01,vm-db-01
oneswap convert $VOPTS $SOPTS --vm-list wave1.txt
```

With `--dry-run`, OneSwap runs the checks a conversion would make and prints
what it would do, without creating anything on Shift, converting or
importing. It checks:

- OpenNebula, and that the image datastores can take the disks
- the VMs in vCenter
- the Shift sites, or that they would be created
- whether Shift has discovered the VMs, and that none is already in a resource
  group
- the datastore, ONTAP volume and export Shift writes to, and that
  `--shift-mount` is that export
- which VMs are running

It then shows the resource group and blueprint it would create, and whether
the disks would be moved into the image datastore or copied. Every problem is
listed, not just the first, and the exit code is 1 if there is any.

While Shift converts, OneSwap prints each step as it starts, one line per VM
for the steps Shift runs in parallel, and every five minutes the step a long
one is still on.

A blueprint built in the Shift UI can still be run instead, with
`--shift-blueprint`:

```
# Which blueprints exist, and how many VMs each covers
oneswap list blueprints $SOPTS

# Which VMs a blueprint named bp1 would convert
oneswap list vms $SOPTS --shift-blueprint bp1

SOPTS="$SOPTS --shift-blueprint bp1"

# Convert and import every VM in the blueprint
oneswap convert $VOPTS $SOPTS

# Convert the blueprint once, but only import selected VMs (in this order)
oneswap convert $VOPTS $SOPTS --vms vm-web-01,vm-db-01

# Import more VMs later; the blueprint is not executed again
oneswap convert vm-app-01 $VOPTS $SOPTS

# Import without contacting Shift at all (disks known to be on the mount)
oneswap convert vm-web-01 $VOPTS $SOPTS --shift-skip-conversion

# Trigger the blueprint but skip the compliance check (already checked, or resuming)
oneswap convert $VOPTS $SOPTS --shift-skip-compliance

# Import without the OS morph, for guests virt-v2v refuses to convert or is not needed
oneswap convert alpine-vm $VOPTS $SOPTS --shift-skip-morph
```

After the disks are converted, OneSwap runs `virt-v2v-in-place` on them to
install virtio drivers and fix the initramfs and bootloader for KVM. If that
fails, OneSwap prints a warning with the command that failed and its error,
and imports the disks without the morph so that you can fix the guest by
hand; `--shift-strict-morph` fails the VM instead. virt-v2v only recognises
guests it has support for, and rejects the rest with `virt-v2v is unable to
convert this guest type`. Alpine is an example. Guests like that usually boot
on KVM unmodified because virtio is already built in, so `--shift-skip-morph`
imports the converted disks as they are, without trying.

### Shift scripts

Two scripts for the Shift appliance itself are installed in
`/usr/lib/one/oneswap/scripts`. Both read `:shift:`, `:shift_user:`,
`:shift_pass:` and `:shift_verify_cert:` from `/etc/one/oneswap.yaml`, or from
the file named in `CONFIG`.

```
# List every blueprint, resource group and site on the appliance; deletes nothing
/usr/lib/one/oneswap/scripts/shift_reset.rb

# Delete them all, after typing the appliance address to confirm
/usr/lib/one/oneswap/scripts/shift_reset.rb --delete

# Same, without asking (for scripted test runs)
/usr/lib/one/oneswap/scripts/shift_reset.rb --delete --yes

# Download the appliance's logs of the last 24 hours (or 6) as a zip
/usr/lib/one/oneswap/scripts/shift_logs.rb
/usr/lib/one/oneswap/scripts/shift_logs.rb 6

# Use another config file
CONFIG=/root/shift-lab.yaml /usr/lib/one/oneswap/scripts/shift_reset.rb
```

`shift_reset.rb` starts Shift over empty. It deletes every blueprint with its
executions, every resource group and every site, including those made in the
Shift UI or by other tools. Converted disks, OpenNebula images and the VMs in
vCenter are left alone, and the next `oneswap convert` creates the sites again
(given the `:shift_ontap*:` keys). It is a separate script on purpose, so that
wiping the appliance is always a deliberate step; `--shift-cleanup` only
deletes the blueprint its own run used.

When Shift refuses or fails a request, its own logs usually say why, more
precisely than its API error. `shift_logs.rb` saves them as a zip in the
current directory; the conversion's own steps are in
`recovery-combined-<date>.log`. The zip is also what NetApp support asks for.

### Importing without a copy

Shift's qcow2 files are as long as the disk is big: a 25 GiB disk holding
8 GiB is a 25 GiB file with holes. OpenNebula imports a disk by reading the
whole file, and over NFS the holes are read as zeros, so it reads all 25 GiB.

When OneSwap runs on the OpenNebula front-end and the image datastore uses
`DS_MAD=fs`, OneSwap puts the disks into their images itself instead: it
creates an empty qcow2 image of each disk's size, then

- moves the disk over it, when the datastore's directory is on the Shift
  mount (below). A rename takes no time at any size, and the image is
  persistent, since it is the only copy of the disk.
- otherwise copies it in with `qemu-img convert`, which reads only the data
  the disk holds (8 GiB of the 25 above) and writes a sparse copy.

Neither goes through OpenNebula's copy, so the datastore's `SAFE_DIRS` need
not include the Shift mount. Over `http_transfer` or on another kind of
datastore, OpenNebula imports the disks as usual, and `SAFE_DIRS` must include
the mount; OneSwap checks that before converting.

A rename only works within one mount (and ONTAP refuses it across qtrees), so
the datastore directory has to be a plain directory on the Shift mount, linked
into place, not a second mount:

```
mount -o lookupcache=positive <ontap-lif>:/<volume> /mnt/shift   # the one mount, volume root
mkdir -p /mnt/shift/one/100                        # plain directory, not a qtree
ln -s /mnt/shift/one/100 /var/lib/one/datastores/100
```

`lookupcache=positive` stops the NFS client from remembering that a file
didn't exist, so the disks Shift writes show up on the mount as soon as they
are there. Without it they can take up to a minute to appear. OneSwap waits up
to 5 minutes for them after a conversion either way.

The image datastore must use `DS_MAD=fs`. Only the front-end needs the mount;
the KVM hosts get the images through the datastore's transfer driver, as
usual. OneSwap checks all of this before each VM, by renaming a probe file,
and copies otherwise, printing why. If an import fails after a disk was
moved, the disk is moved back before the images are deleted.

Notes:

- A blueprint execution converts **every** VM in its resource group(s), in
  parallel, regardless of which VMs are then imported. With a blueprint from
  the Shift UI, keep it aligned with what you intend to import — `oneswap list
  blueprints` and `oneswap list vms --shift-blueprint <name>` show what you
  are committing to before you run anything.
- With `--shift` (or `:shift:` in the config file), `oneswap list vms` still
  lists the VMs from vCenter, only those with every disk on NFS, and adds the
  Shift resource group each one is in. With `--shift-blueprint` it lists that
  blueprint's VMs instead. Before the vCenter has a Shift source site, it says
  so and leaves out the resource group column.
- If vCenter has VMs Shift hasn't discovered yet (created since the source
  site was last discovered), listing or converting them makes OneSwap
  rediscover the source site once.
- Shift appliances ship self-signed certificates, so OneSwap accepts them by
  default. `--shift-verify-cert` verifies the appliance's certificate against
  the system trust store instead (add a private CA with `update-ca-trust` or
  `update-ca-certificates`, or point `SSL_CERT_FILE` at a bundle), and makes
  the sites OneSwap creates have Shift verify vCenter's and ONTAP's
  certificates too, against Shift's own trust store.
- One execution serves every later `oneswap convert` against that blueprint.
  OneSwap checks the blueprint state first and, if it has already converted,
  reuses the disks on the mount instead of executing again. Shift rejects a
  second execution of a blueprint whose VMs it already converted
  (`ERSCSTEX009`, `ERSCSTEX019`), but a new blueprint for the same VMs
  converts them again. If an execution is
  still running, OneSwap attaches to it and waits instead of starting another.
  `--shift-skip-conversion` is only needed to skip talking to Shift entirely.
- The OS morph (`virt-v2v-in-place`) and context injection modify the qcow2
  files on the datastore in place, there is no local copy. To regenerate a disk,
  convert the VM again with a new blueprint, after deleting the one holding it
  (`--shift-cleanup` does that after each import); re-importing an already
  imported VM without regenerating it is unsupported (the guest would be
  morphed twice). Disks moved into their images are no longer on the mount to
  re-import.
- The wait for the blueprint execution runs until it finishes; interrupt
  with Ctrl+C or bound it with `:shift_wait_timeout:` in `oneswap.yaml`.
- Every `--shift` option has a key in `oneswap.yaml` (`--shift-cleanup` is
  `:shift_cleanup:`, and so on), so a site's settings can live there and the
  commands only name the VMs.
- OneSwap logs in to Shift once per run, reuses that session for every call,
  and logs out when it exits. If Shift ends the session during a long wait, it
  logs in again and carries on.
- `--shift` cannot be combined with `--delta`, `--hybrid`, `--custom`,
  `--fallback`, `--vddk`, `--esxi` or `--clone`.

## vCenter Permissions Requirements

OneSwap requires specific vCenter permissions depending on the conversion mode used. Below are the required privileges for vCenter 8.

### Minimum Permissions (All Conversion Modes)

**Datastore**:
- **Browse datastore** - Required to discover VMDK files and VM storage configuration
- Used by: All conversion modes (standard virt-v2v, custom, hybrid, clone)

**Network**:
- **Assign network** - Required to read VM NIC configuration and network mappings
- Used by: All conversion modes

**Resource**:
- **Assign virtual machine to resource pool** - Required to read VM placement and resource allocation
- Used by: All conversion modes

**Virtual machine > Change Configuration**:
- **Change Settings** - Required to read VM hardware configuration (CPU, RAM, disks)
- **Query unowned files** - Required to access VM configuration files
- Used by: All conversion modes

**Virtual machine > Edit Inventory**:
- **Create from existing** - Required to read VM metadata and state
- Used by: All conversion modes

**Virtual machine > Guest operations**:
- **Guest operation queries** - Required to read guest OS information, IP addresses, and installed tools
- Used by: All conversion modes

### Additional Permissions for Clone Mode (`--clone`)

**Datastore**:
- **Allocate space** - Required to provision storage for the cloned VM (thin provisioning)
- Used by: `--clone` mode only

**Folder**:
- **Create folder** - **CRITICAL** - Required to create the cloned VM in the same folder as the original
  - Without this permission, clone operations will fail with `FileLocked: Unable to access file since it is locked`
- Used by: `--clone` mode only

**Virtual machine > Edit Inventory**:
- **Create new** - Required to create the cloned VM
- **Remove** - Required to delete the clone after successful conversion
- Used by: `--clone` mode only

**Virtual machine > Provisioning**:
- **Clone virtual machine** - Required to execute the CloneVM_Task operation
- **Customize guest** - Required for VM customization during cloning
- Used by: `--clone` mode only

### Additional Permissions for Custom/Fallback/Hybrid Modes

**Datastore**:
- **Low level file operations** - Required to download VMDK files directly from datastores
- Used by: `--custom`, `--fallback`, `--hybrid` modes

### Permission Setup Example

Create a custom role in vCenter 8:

```
Role Name: OneSwap-Standard
Description: Minimum permissions for standard virt-v2v conversions

Permissions:
  - Datastore > Browse datastore
  - Network > Assign network
  - Resource > Assign virtual machine to resource pool
  - Virtual machine > Change Configuration > Change Settings
  - Virtual machine > Change Configuration > Query unowned files
  - Virtual machine > Edit Inventory > Create from existing
  - Virtual machine > Guest operations > Guest operation queries
```

For clone mode support, create an extended role:

```
Role Name: OneSwap-Clone
Description: Permissions for clone-based conversions (zero production impact)

Includes all permissions from OneSwap-Standard, plus:
  - Datastore > Allocate space
  - Folder > Create folder
  - Virtual machine > Edit Inventory > Create new
  - Virtual machine > Edit Inventory > Remove
  - Virtual machine > Provisioning > Clone virtual machine
  - Virtual machine > Provisioning > Customize guest
```

For download-based conversions (custom/fallback/hybrid):

```
Role Name: OneSwap-Download
Description: Permissions for custom conversion modes

Includes all permissions from OneSwap-Standard, plus:
  - Datastore > Low level file operations
```

**Important Notes**:
- Assign roles at vCenter root level with **"Propagate to children"** enabled
- For `--clone` mode, the VM **must NOT have any snapshots** (remove all snapshots before cloning)
- For `--delta` without VDDK and `--esxi`, vCenter permissions are minimal as operations run via direct ESXi SSH. Delta migration with VDDK additionally requires the relevant vCenter disk-access permissions used by full VDDK conversion.

## Contributing

* [Development and issue tracking](https://github.com/OpenNebula/one/issues?q=sort%3Aupdated-desc%20is%3Aissue%20is%3Aopen%20label%3A%22Category%3A%20OneSwap%22).
* `oneswap.1` is generated from `oneswap --help`. After changing the options
  or help text, regenerate it with `make man`, on a host where OneSwap is
  installed and with ronn 0.7.3 (`gem install ronn -v 0.7.3`).

## Contact Information

* [OpenNebula web site](https://opennebula.io)
* [Enterprise Services](https://opennebula.io/enterprise)

## License

Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and limitations under the License.

## Author Information

Copyright 2002-2025, OpenNebula Project, OpenNebula Systems

## Acknowledgements

Some of the software features included in this repository have been made possible through the funding of the following innovation project: [ONEnextgen](http://onenextgen.eu/).

### Storpool sesparse tool

This tool allows to apply vmdk snapshots to vmdk disks converted to raw format. This tool is used in the delta transfer feature.


Copyright (c) 2019  StorPool.
 All rights reserved.

  Redistribution and use in source and binary forms, with or without
  modification, are permitted provided that the following conditions
  are met:
  1. Redistributions of source code must retain the above copyright
     notice, this list of conditions and the following disclaimer.
  2. Redistributions in binary form must reproduce the above copyright
     notice, this list of conditions and the following disclaimer in the
     documentation and/or other materials provided with the distribution.

  THIS SOFTWARE IS PROVIDED BY THE AUTHOR AND CONTRIBUTORS ``AS IS'' AND
  ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
  IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
  ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE LIABLE
  FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
  DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
  OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
  HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
  LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
  OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
  SUCH DAMAGE.
