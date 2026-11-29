# Technical notes

Background for [hp-rebar-sleeper-system](README.md). The README is the guide;
this is why it works and what was actually measured. Nothing here is needed to
use the tool.

- [Why Linux will not resize these BARs](#why-linux-will-not-resize-these-bars)
- [Why pci=nocrs, and why it is conditional](#why-pcinocrs-and-why-it-is-conditional)
- [Several host bridges](#several-host-bridges)
- [A card that holds no address](#a-card-that-holds-no-address)
- [36-bit machines](#36-bit-machines)
- [Measurements](#measurements)

---

## Why Linux will not resize these BARs

Arc cards put a PCIe switch between the GPU and its root port — device IDs
`8086:4fa1` upstream and `8086:4fa4` downstream, on A-series and B-series alike.

`pci_resize_resource()` only reprograms the bridge **directly above** the
device. With a switch in the way, that bridge is the switch's downstream port,
not the root port, so growing BAR 2 at runtime fails with `-ENOSPC` however much
address space the machine has. This is the real problem, and it is the same
whether or not the firmware offers Above 4G Decoding.

The way around it is to write the size into the card's Resizable BAR capability
first and then force a full re-enumeration, so Linux sizes every bridge window
in the chain at once:

1. Write the size index into the ReBAR control register (`setpci`, capability at
   `0x420`, entry-0 control at `0x428`, bits 13:8 = log2 of the size in MiB).
2. Ask plymouth to quit and unbind simpledrm, because the UEFI GOP framebuffer
   lives inside the old BAR 2 and is about to move.
3. `echo 1 > /sys/bus/pci/devices/<root port>/remove` for every affected port.
4. `echo 1 > /sys/bus/pci/rescan`, once, for all of them together.
5. Read the resource back. If it is unassigned, put the old size back and
   rescan again.

Step 3 is why the drivers have to be held back with `modprobe.blacklist=`.
Removing a root port under a live driver deadlocks in the driver's remove path
while `device_lock` is held, which wedges the machine. Unbinding by hand instead
of blacklisting is not a substitute: on a Z240 with a B580 as the primary card,
unbinding blacked the machine out and hung it.

---

## Why pci=nocrs, and why it is conditional

Some firmware publishes no MMIO window above 4 GiB at all. Re-enumeration alone
then has nowhere to put a large BAR. `pci=nocrs` makes Linux ignore the
firmware's ACPI `_CRS` description and treat the whole physical address space as
the root bus's resource.

**It is not always needed, and the BIOS setting is not how to tell.** The tool
reads `/proc/iomem` for a `PCI Bus` window starting at or above 4 GiB. The
Lenovo P520 has **Above 4G Decoding disabled** in its BIOS and publishes four
such windows regardless; it needs no `pci=nocrs`.

`pci=realloc` is a different thing and is not used here. It reassigns within the
windows the firmware already published, so on a machine that publishes nothing
above 4 GiB it has nothing to work with — on a Z240 it blacked the machine out
on every boot.

One caveat about diagnosis: once `pci=nocrs` is on the kernel command line, the
windows it creates are visible in `/proc/iomem`, so `check` can no longer tell
you whether the firmware would publish any of its own. It says so rather than
guessing. To find out, boot once without it.

---

## Several host bridges

Ordinary desktops and single-socket workstations have one PCI host bridge.
Server-class boards often have several, one per socket or per IIO stack, and the
firmware gives each its own slice of the address space.

`pci=nocrs` throws that description away. With one host bridge that is the whole
point. With several it is destructive.

**Measured.** Lenovo P520, four host bridges, `pci=nocrs` added by hand:
complete hang before the desktop, no picture on either graphics card, no console.
Recovered by deleting it from the kernel line at the GRUB menu.

The script counts host bridges by looking for `/sys/devices/pci*:*` entries, and
the installer refuses to proceed quietly on a machine that has more than one and
also needs `pci=nocrs`. No machine in that category has been tested.

---

## A card that holds no address

The size in the Resizable BAR control register is what the card **asks for**,
not what it **got**. A card can advertise its full size and hold no address at
all. When that happens the driver cannot even map its registers:

    pci 0000:03:00.0: BAR 2 [mem size 0x800000000 64bit pref]: can't assign; no space
    pci 0000:03:00.0: BAR 0 [mem size 0x01000000 64bit pref]: can't assign; no space
    pci 0000:03:00.0: ROM  [mem size 0x00200000 pref]:        can't assign; no space
    xe  0000:03:00.0: [drm] Attempting to resize bar from 0MiB -> 32768MiB
    xe  0000:03:00.0: [drm] *ERROR* Failed to map GTTMMADR_BAR
    xe  0000:03:00.0: probe with driver xe failed with error -5

`from 0MiB` is the tell. So is the 16 MiB BAR 0 failing for want of room: a
16 MiB allocation does not fail unless the bridge window above it was never
established at all.

### Why the Arc Pro B60 does this

Its 32 GiB BAR is not all it asks for. The card is an SR-IOV physical function,
so the kernel also sizes the BARs for seven virtual functions:

| Resource | Size |
|---|---|
| BAR 2 | 32 GiB |
| VF BAR 2 | 56 GiB (7 × 8 GiB) |
| BAR 0 | 16 MiB |
| VF BAR 0 | 112 MiB (7 × 16 MiB) |
| ROM | 2 MiB |

About 88 GiB, which has to be placed as one. Haswell addresses 39 bits, so
512 GiB is available in principle, but whether the allocator reaches it on the
first pass is another matter.

### It is a kernel difference, not SR-IOV itself

Both kernels tested size the VF BARs identically, and both fail the first pass.
They differ in what happens next.

**Ubuntu 26.04, kernel 7.0.0-43.** Fails, retries, succeeds:

    [0.128226] BAR 2    can't assign; no space
    ...
    [0.128787] BAR 2    [mem 0x1000000000-0x17ffffffff]: assigned
    [0.128799] VF BAR 2 [mem 0x1800000000-0x25ffffffff]: assigned
    [0.128806] BAR 0    [mem 0x2600000000-0x2600ffffff]: assigned

The successful pass reaches up to about 152 GiB.

**Bazzite, kernel 7.3.5-ogc3.1.fc45.** Fails and stops there. No successful
pass, no address, `xe` probe fails with `-5`. The A310 in the same machine was
placed at `0x900000000` (36 GiB) and nothing went higher.

### What fixes it

The re-enumeration, which is what this tool already does for a different reason.
Removing the root port and rescanning makes the kernel place the card again from
scratch, after the rest of the machine has settled.

**Measured on Bazzite:**

    removing 0000:00:01.0 subtree      (B60)
    removing 0000:00:1c.4 subtree      (A310)
    rescanning
    0000:03:00.0: BAR2 0x0000001000000000-...    32 GiB
    0000:0a:00.0: BAR2 0x0000002000000000-...     4 GiB

`0x1000000000` is the same address the Ubuntu kernel reached on its own. The
A310 moved from `0x900000000` to `0x2000000000` in the process and was fine.
`xe` then attached, reported 23.9 GiB of CPU-accessible VRAM, and the card drove
a display.

**No extra kernel argument was needed.** Not `pci=realloc`, nothing beyond what
was already on the command line.

The script therefore checks whether BAR 0 and BAR 2 hold an address, not just
what size the card advertises, and treats an unassigned card as work to do even
when there is nothing to resize.

---

## 36-bit machines

The HP Pavilion h8 is a 2011 Sandy Bridge desktop with an i7-2700K.

Sandy Bridge addresses 36 bits, so 64 GiB of physical address space, and this
machine has 32 GB of RAM. That leaves about 31 GiB free above the top of RAM and
only one 16 GiB-aligned slot inside it. A 16 GiB BAR needs that slot and about
8 MiB more, to cover the small BAR on the card's own PCIe switch within the same
bridge window.

On kernel 6.8 it fits. On kernel 7.0 it does not, and the service rolls back:

    BAR2 unassigned. 16 GiB does not fit here.
    rolling back to 256 MiB
    BAR2 after rollback: ...

The machine boots normally either way. To get the large BAR under 7.0: boot a
6.8 kernel, fit less RAM, or set `MAX_SIZE_IDX` to a size that does fit.

**Modified BIOS, for an unrelated reason.** This h8 runs `IPISB-CH_GPU-fix-v2`,
flashed from Windows. All it does is turn legacy mode off, which a 2011 consumer
board needs before an Arc card — which carries no legacy video BIOS — will start
at all. It adds no Above 4G Decoding and no Resizable BAR setting, and the large
BAR does not come from it. A machine that can be put into UEFI-only mode from
its own setup screen needs nothing of the kind.

**Coexistence on this machine:** an A770 held a 16 GiB BAR while an NVMe SSD on
a PCIe adapter card and a second Arc card were installed. All three were
enumerated and assigned resources, and the SSD was partitioned, written and read
back normally.

---

## Measurements

### HP Z230 (Haswell, 2013)

No integrated GPU in the processor fitted. Publishes no MMIO window above 4 GiB,
so `pci=nocrs` is required.

- B580 alone: 16 GiB.
- Pro B60 + A310: 32 GiB and 4 GiB, on different root ports under `xe` and
  `i915`. The A310 drove the display and handled POST.
- B60 + GT 1030: 32 GiB, the GT 1030 handling POST.
- A B580 in a PCH-connected slot, three bridges deep: 16 GiB at
  `0xC00000000`, root port `00:1c.4`. The method is not limited to CPU-attached
  slots.
- Three PCIe devices at once under `pci=nocrs`: B60, A310 and an NVMe SSD on an
  adapter card. All worked.

When a graphics card fails to initialise, this machine falls back to another one.

### HP Z240 (Skylake, 2015)

- B580: 16 GiB with `pci=nocrs`.
- **Integrated graphics enabled + any Arc card: will not start.** Diagnostic code
  3.3, with both an A310 and a B580. An NVIDIA card in the same slot is fine.
- **Pro B60: will not start in any arrangement.** Integrated graphics on or off,
  with or without a second graphics card, either slot. Always code 3.3. Where the
  Z230 falls back to another card, the Z240 waits and gives up.
- `pci=realloc` without `pci=nocrs`: blacked out on every boot.

<sub>There is a way around the firmware problem on the Z240, but it is not
something to rely on: start the machine once with a non-Intel card fitted and
integrated graphics on, shut down, and swap the Arc card in. The firmware keeps
that state until its settings are reset, and a CMOS clear or a BIOS update
undoes it.</sub>

### Lenovo ThinkStation P520 (Skylake-W, 2017)

Xeon W-2123, 32 GB RAM, Above 4G Decoding **disabled**, root filesystem on an
NVMe SSD in the board's own NVMe slot. Four PCIe cards fitted:

| Slot | Card |
|---|---|
| 1 | NVMe SSD on an adapter card, for data |
| 2 | Arc A310 |
| 5 | NVIDIA GT 1030 |
| 7 | USB port expansion card |

- **4 GiB at `0x48000000000` with no `pci=nocrs` and no `pci=realloc`.** The
  firmware publishes four windows above 4 GiB, one per host bridge, and the BAR
  landed in the one belonging to the card's own bridge. The re-enumeration alone
  was enough.
- The first run was with the A310 and no second graphics card. The GT 1030 and
  the data NVMe went in afterwards with the settings untouched; the machine came
  up, held the BAR, and both graphics cards worked.
- **`pci=nocrs` forced on by hand: complete hang.** See [several host
  bridges](#several-host-bridges).

### Bazzite (Fedora 45 base, kernel 7.3.5-ogc3.1)

On the Z230 with a Pro B60 and an A310.

- Kernel arguments through `rpm-ostree kargs`, SELinux enforcing, SDDM.
- A310: 4 GiB, same as Ubuntu.
- B60: held no address until the script was taught to re-enumerate an unassigned
  card. See [a card that holds no address](#a-card-that-holds-no-address).
- `plymouth quit` and the simpledrm unbind both work on this system.
- The service runs from `/usr/local/sbin` without an SELinux policy change;
  `restorecon` after install is enough.

Two kernel lines this far apart reaching the same result is the best evidence
here that the method does not depend on one kernel's behaviour.

### Rollback and failure handling

- Rollback exercised on kernels 7.0.0-30 and 7.0.0-43 on the h8: BAR restored to
  256 MiB, machine booted to the desktop, no crash.
- Service masked with `modprobe.blacklist=` left in place: no GPU driver, low
  resolution. `sudo modprobe i915` recovers the display in place; the large BAR
  needs a reboot.
- `pci=nocrs` left on its own, with the service removed: boots normally.

### Coexistence

**Worked.** NVMe SSDs on adapter cards on three machines, partitioned, written
and read back. A second graphics card — GT 1030 and Quadro K2000, both on
`nouveau`. A PCIe USB port expansion card on the P520, which does not use
`pci=nocrs`, so that says the re-enumeration leaves such a card alone, not that
`pci=nocrs` does. Onboard network, USB, SATA and audio throughout.

**Not tested.** Add-in network cards, HBA and RAID controllers.
