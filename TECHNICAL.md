# Technical notes

Background for [hp-rebar-sleeper-system](README.md). The README is the guide;
this is the reasoning and the evidence. Nothing here is needed to use the tool.

**A note on what is what.** Sections headed **Measured** describe something
observed on one of the machines listed at the end, with the output it produced.
Everything else is background: how the hardware and the kernel work in general,
which is there so the measurements mean something. Where the two disagree,
believe the measurement.

- [Troubleshooting](#troubleshooting)
- [What a large BAR is for](#what-a-large-bar-is-for)
- [The Resizable BAR capability](#the-resizable-bar-capability)
- [Why Linux will not resize these BARs](#why-linux-will-not-resize-these-bars)
- [How much address space you actually have](#how-much-address-space-you-actually-have)
- [What Above 4G Decoding really controls](#what-above-4g-decoding-really-controls)
- [Why pci=nocrs, and why it is conditional](#why-pcinocrs-and-why-it-is-conditional)
- [Several host bridges](#several-host-bridges)
- [A card that holds no address](#a-card-that-holds-no-address)
- [SR-IOV virtual-function BARs](#sr-iov-virtual-function-bars)
- [36-bit machines](#36-bit-machines)
- [Assessing a machine before you try](#assessing-a-machine-before-you-try)
- [Device IDs and drivers](#device-ids-and-drivers)
- [A game benchmark](#a-game-benchmark)
- [Measurements](#measurements)

---

## Troubleshooting

| What you see | What to do |
|---|---|
| `driver 'xe' is already bound ... resizing now would hang the machine` | `modprobe.blacklist=` is missing or wrong. Compare `cat /proc/cmdline` with what `hp-rebar-sleeper.sh check` prints |
| `BAR2 unassigned. 16 GiB does not fit here.` then `rolling back` | Not enough address space above your RAM. The machine boots normally with the original BAR. Set `MAX_SIZE_IDX` to ask for less. See [36-bit machines](#36-bit-machines) |
| `NOT TOUCHING THIS. Root port ... also carries:` | Something that is not a GPU lives under the same root port. Move the card, or set `ALLOW_SHARED_PORT=1` if you know what is down there |
| The card is in `lspci` but has no driver and nothing under `/sys/class/drm` | [A card that holds no address](#a-card-that-holds-no-address) |
| Nothing on screen at all after adding `pci=nocrs` | Your machine probably has [several host bridges](#several-host-bridges). Delete it from the kernel line at the GRUB menu |
| Wrong screen resolution and nothing can see the card, after uninstalling by hand | `modprobe.blacklist=` was left on the kernel command line, so no driver loads. `sudo modprobe i915` (or `xe`) fixes the screen at once; remove the argument and reboot for the BAR |
| The machine stops before the OS, power LED blinking red and white | Firmware, not this project. Count the blinks: red is the major number, white the minor. `3.3` is a graphics initialisation timeout, usually Intel integrated graphics left enabled alongside an Arc card |
| `check` says `pci=nocrs` is already on the kernel command line and it cannot tell whether you need it | Correct, it cannot. The windows it would look for are the ones `pci=nocrs` created. Boot once without it to find out |
| Blender's Cycles fails with a oneAPI initialization error | Blender, not the BAR. **Embree on GPU** needs a ray tracing library that ships as its own package, and Blender may switch that option on by itself after an update. `sudo apt install libze-intel-gpu-raytracing`, then confirm with `ldconfig -p \| grep ze_intel_gpu_raytracing` |

### Messages you can ignore

**`snd_hda_intel 0000:xx:xx.x: Unknown capability 0`** — the HDMI audio function
on the Arc card, not the graphics side. Audio works; HDMI sound was confirmed
playing on a monitor attached to the card.

**`lspci` reporting a 2.5GT/s x1 link** — Arc cards drop their link to save
power when idle, and `lspci` reports what the link is doing at that moment, not
what it can do. For the real width, ask the root port above the card:

    sudo lspci -vv -s 0000:00:01.0 | grep -E 'LnkCap:|LnkSta:'

**`Your graphics device 56a6 is not officially supported by xe driver`** — `xe`
declining an Alchemist card so that `i915` can take it. Expected, and the tool
relies on it.

---

## What a large BAR is for

A PCIe device exposes its memory to the host through Base Address Registers.
A graphics card's video memory lives behind one of them, and historically that
window was 256 MiB regardless of how much memory the card had. The CPU could
reach 256 MiB of VRAM at a time; anything else had to be moved through that
window or staged in system memory by the driver and the card's own DMA engines.

Resizable BAR lets the card advertise larger windows and the system pick one, so
the CPU can address **all** of the card's memory directly. AMD market the same
idea as Smart Access Memory. It removes a class of copying and of window
juggling, which matters most where the CPU touches large buffers: compute
workloads through oneAPI or Level Zero, and some rendering paths.

**What this project did not measure: whether it makes anything faster.** Not
once, on any machine. What was checked is that the BAR ends up large and that
the driver and userspace then see the full amount of CPU-accessible VRAM.

### Why it is worth the trouble anyway

Arc cards depend on this more than other vendors' do, and that is not a guess —
it is published and Intel say so themselves.

TechPowerUp measured an Arc A770 with Resizable BAR turned off and found average
performance at **77% of baseline at 1080p, 76% at 1440p and 80% at 4K**: a loss
of roughly a quarter. The review found **no title where the effect was small**,
and described one game as a stutter-fest without it. The penalty barely moves
with resolution, so it is not a case of running out of video memory.

Intel's position is blunter. Intel fellow Tom Petersen's advice for a machine
without Resizable BAR was to buy an NVIDIA card instead and not bother with Arc.
The cards and their drivers were designed around it being present.

Two caveats before carrying that number over to anything here. It was measured
on Alchemist, not Battlemage, and on Windows. **No published measurement of
Battlemage with Resizable BAR off was found**, which makes the question of what
it costs on a B580 or a Pro B60 an open one.

- [Intel Arc A770 Tested with PCIe 3.0 and Resizable BAR Off](https://techpowerup.com/review/intel-arc-a770-pcie-3-resizable-bar/30.html)
- [Arc A770 Loses Up to 24 Percent Performance Without Resizable Bar](https://www.tomshardware.com/news/arc-a770-loses-25-percent-performance-without-resizable-bar)

One benchmark was run on this hardware, and it does not answer that question
either. It is in its own section: [a game benchmark](#a-game-benchmark).

---

## The Resizable BAR capability

Resizable BAR is a PCI Express extended capability in the card's configuration
space. On every Arc card seen here it sits at offset `0x420`, with the first
entry's capability register at `0x424` and its control register at `0x428`.
That is where the `REBAR_CTL=428` in the script comes from.

The control register packs three things worth knowing:

| Bits | Meaning |
|---|---|
| 2:0 | Which BAR this entry controls |
| 7:5 | How many resizable BARs this capability describes |
| 13:8 | The current size, as log2 of the size in MiB |

**Measured.** An A310 reads `0x00000822` before and `0x00000c22` after:

- `0x22` → bits 2:0 = `2`, so this entry controls **BAR 2**, and bits 7:5 = `1`,
  so there is one resizable BAR on the card.
- bits 13:8 go from `0x08` to `0x0c`, so 2^8 MiB = 256 MiB becomes 2^12 MiB =
  4 GiB.

A Pro B60 reads `0x00000f22`: the same BAR 2, already at 2^15 MiB = 32 GiB.

The kernel exposes the sizes a card will accept as a bitmap in
`/sys/bus/pci/devices/<bdf>/resource2_resize`, where bit *n* means 2^*n* MiB is
supported. The script takes the highest set bit as its target, which is why it
needs no table of card models.

**Why BAR 2.** On these cards BAR 0 is the register aperture — 16 MiB, called
`GTTMMADR` in the driver's messages — and BAR 2 is the VRAM aperture. Only BAR 2
is resizable, and BAR 0 is the one whose failure stops a driver from attaching
at all, because a driver that cannot reach the registers cannot do anything.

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

## How much address space you actually have

Three things decide whether a large BAR can be placed at all.

**1. The processor's physical address width.** This is a hard ceiling. Check it
with:

    lscpu | grep -i "address sizes"

**Measured on the machines here:**

| Machine | Processor | Physical bits | Total space |
|---|---|---|---|
| Pavilion h8 | i7-2700K, Sandy Bridge | 36 | 64 GiB |
| Z230 | Xeon E3-1271v3, Haswell | 39 | 512 GiB |
| P520 | Xeon W-2123, Skylake-W | 46 | 64 TiB |

That single column explains most of what follows. The h8 has 64 GiB of address
space in total and 32 GB of RAM sitting in it, which is why a 16 GiB BAR only
just fits. The P520 placed a BAR at `0x48000000000` — 4.5 TiB — which simply is
not a place a Haswell machine can put anything.

**2. Alignment.** A BAR must sit at an address that is a multiple of its own
size. A 16 GiB BAR needs a 16 GiB-aligned address, not merely 16 GiB of free
space. This is why free space can be present and useless: the h8 has about
31 GiB free above its RAM but only one 16 GiB-aligned boundary inside it.

Bridge windows inherit the problem. Every bridge between the root port and the
card must have a window covering all of its children, aligned to the largest of
them. On Arc cards the switch has a small BAR of its own that has to live in the
same window, so the bridge window is slightly larger than the GPU's BAR — about
8 MiB more, measured on the h8.

**3. Whether anything is published up there at all.** A machine can have 512 GiB
of addressable space and still offer the kernel nothing above 4 GiB, because
what the kernel may use is what the firmware describes in ACPI `_CRS`. That is
the gap `pci=nocrs` closes.

---

## What Above 4G Decoding really controls

The BIOS option is about where the firmware is willing to place 64-bit BARs
during POST, and whether it describes space up there to the operating system.
It is not a switch for Resizable BAR, and the two are independent even though
boards that offer one usually offer the other.

**Measured, and the most useful single finding in this project:** the Lenovo
P520 has Above 4G Decoding **disabled** in its BIOS and publishes four separate
MMIO windows above 4 GiB regardless — one per host bridge. A card's BAR landed
inside the one belonging to its own bridge, and the machine needed no
`pci=nocrs` at all.

So the setting is not a reliable proxy for the thing that matters. The tool
reads `/proc/iomem` for a `PCI Bus` window starting at or above 4 GiB and
decides from that. If you are assessing a machine, do the same and ignore the
BIOS menu.

Note that `/proc/iomem` shows zeroes to an unprivileged user, so read it as
root.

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
and the total request is about 88 GiB, which has to be placed as one. See
[SR-IOV virtual-function BARs](#sr-iov-virtual-function-bars).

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

## SR-IOV virtual-function BARs

A card that supports SR-IOV can present itself as several devices. The ones it
hands out are virtual functions, and each needs its own slice of address space.

The part that surprises people: **the kernel reserves room for every virtual
function the card could ever produce, whether or not any are in use.** The VF
BARs are sized when the device is enumerated, long before anything decides to
enable SR-IOV, and a card with no virtual functions running still costs the
address space for all of them.

**Measured.** An Arc Pro B60 24GB on a Z230, with `sriov_numvfs` reading `0`:

| Resource | Size |
|---|---|
| BAR 2 | 32 GiB |
| VF BAR 2 | 56 GiB (7 × 8 GiB) |
| BAR 0 | 16 MiB |
| VF BAR 0 | 112 MiB (7 × 16 MiB) |
| ROM | 2 MiB |

About 88 GiB, of which the card itself uses 32 GiB. The other 56 GiB is held for
seven virtual functions that were never created.

Two things follow:

- **A workstation card is heavier than a consumer card of the same generation**,
  in a way its specifications do not show. A B580 is the same Battlemage silicon
  in the same sort of slot, but it does not ask for this.
- **`MAX_SIZE_IDX` cannot fix a shortage caused by VF BARs.** It shrinks the
  card's own BAR 2 and nothing else, so on a card like this it addresses about a
  third of the problem.

To see what a card is asking for on your own machine:

    sudo dmesg | grep -E "0000:03:00.0.*(BAR|ROM)"
    cat /sys/bus/pci/devices/0000:03:00.0/sriov_totalvfs

A card with no SR-IOV capability has no `sriov_totalvfs` file at all.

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

## Assessing a machine before you try

Five questions, answerable in a couple of minutes, that between them predict
most of what will happen. None of them changes anything.

**1. How much address space does the processor have?**

    lscpu | grep -i "address sizes"

39 bits or more and space is not your problem. 36 bits and it probably is: see
[36-bit machines](#36-bit-machines).

**2. Does the firmware publish anything above 4 GiB?**

    sudo grep "PCI Bus" /proc/iomem

Any window starting at or above `100000000` means the re-enumeration alone may
be enough and `pci=nocrs` is not needed. Nothing up there means it is. Read this
on a boot **without** `pci=nocrs`, or the answer is meaningless.

**3. How many host bridges?**

    ls -d /sys/devices/pci[0-9a-f]*:[0-9a-f]* | wc -l

More than one and `pci=nocrs` is dangerous: see [several host
bridges](#several-host-bridges). More than one *and* nothing published above
4 GiB is the untested combination.

**4. What is the card asking for?**

    sudo lspci -vv -s <bdf> | grep -E "current size|supported"
    cat /sys/bus/pci/devices/<bdf>/sriov_totalvfs

The supported list is the menu. If `sriov_totalvfs` exists, add roughly seven
times the per-VF size to what the card needs overall.

**5. What else is under the same root port?**

    sudo lspci -tv

Anything that is not a display or an audio function means the resize is refused,
because the whole branch is removed and rescanned. A root filesystem down there
is the case this protects you from.

### What this method cannot do

- **It cannot create address space.** If the request does not fit, it does not
  fit. The service detects that and puts the card back.
- **It cannot survive a power cycle on its own.** The ReBAR control register is
  volatile. That is what the boot-time service is for, and it is why removing
  the service removes the large BAR.
- **It cannot help a card that the firmware refuses to start.** Diagnostic code
  3.3 on an HP machine happens before Linux exists.
- **It is not a BIOS modification and does not pretend to be one.** Firmware
  that places BARs badly at POST still places them badly; what changes is what
  Linux does afterwards.

---

## Device IDs and drivers

Which driver claims a card is decided by its PCI device ID, and the script maps
them rather than guessing:

| Device ID pattern | Generation | Driver |
|---|---|---|
| `56xx`, `4f8x` | Alchemist (DG2): A310, A380, A580, A750, A770 | `i915` |
| `e2xx` | Battlemage (BMG): B580, Pro B60 | `xe` |

Two more IDs show up on every Arc card and are not graphics devices: `8086:4fa1`
and `8086:4fa4`, the upstream and downstream ports of the card's own PCIe
switch. They are the reason the kernel's own resize path fails, and they appear
on A-series and B-series alike.

**Measured.** On a kernel where both drivers are present, `xe` declines an
Alchemist card so that `i915` can take it:

    xe 0000:0a:00.0: Your graphics device 56a6 is not officially supported
    by xe driver in this kernel version.

This is expected. The script loads both drivers after the re-enumeration and
lets them sort it out, which is why `modprobe.blacklist=xe,i915` can be left on
the kernel command line permanently and cards can be swapped without editing
anything.

---

## A game benchmark

This section is about a game, not about Resizable BAR. It is here because people
ask, not because it demonstrates anything about the BAR.

**Setup.** Black Myth Wukong, its own built-in benchmark, run through Proton on
Bazzite. HP Z230, Xeon E3-1271v3, 32 GB, Arc Pro B60, 1920 × 1080, virtual
fullscreen, frame generation on, DX12.

| Preset | Upscaler | Ray tracing | Average | Min | 95th percentile |
|---|---|---|---|---|---|
| Medium | FSR | off | 59 | 32 | 55 |
| Medium | XeSS | off | 55 | 24 | 45 |
| High | XeSS | medium | 17 | 12 | 13 |

Frame generation was on in all three, so the figures include generated frames
and the rendered rate is roughly half of what is shown.

**What this does not tell you.**

The large BAR was in place for all three runs, and nothing was run without it.
The comparison that would have been informative is available and was not taken:
`MAX_SIZE_IDX=8` in the configuration file shrinks the card's BAR to 256 MiB and
leaves everything else alone, which is the same control condition the published
A770 figures come from. Running the benchmark with it set and again without it
would answer the Battlemage question on this hardware. The machine was stable
and its owner preferred to leave it that way.

A built-in benchmark is also not the same thing as playing the game. It runs a
fixed sequence under conditions of its own choosing, so **what any of these
numbers mean for actually playing is not something this can establish.**

Two things to know if you do run the comparison. Run each condition twice and
use the second run, because the first pass compiles shaders and the frame-rate
curve climbs throughout it. And virtual fullscreen appears to cap the frame rate
at the display's refresh rate, which flattens averages near 60 and makes the
minimum the more useful number.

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
