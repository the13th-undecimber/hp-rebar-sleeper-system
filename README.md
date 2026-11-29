# hp-rebar-sleeper-system

Resizable BAR / Large BAR for Intel Arc cards that Linux will not resize by
itself. No BIOS modification, nothing written to firmware.

- [Read this first](#read-this-first)
- [Is this your problem?](#is-this-your-problem)
- [What it actually does](#what-it-actually-does)
- [Enabling a large BAR](#enabling-a-large-bar)
- [Arc Pro B60](#arc-pro-b60)
- [Appendix: 36-bit machines](#appendix-36-bit-machines)
- [Prior art](#prior-art)
- [License and credits](#license-and-credits)

---

## Read this first

1. **Linux only.** None of this applies to Windows.
2. **Four machines have been tested**, three HP and one Lenovo. The approach is
   not specific to a vendor, but nobody has tried it anywhere else.
3. **Only the BAR itself is verified.** What is confirmed is that the card ends
   up with a large BAR and that software can then use it. That is all.
4. **Gaming performance was not measured.** Not once, on any machine. If you are
   here for frames per second, there are no numbers on this page.

Nothing here modifies your BIOS. There is no flashing, no `setup_var.efi`, no
modified firmware image. The change lives in the card's PCI configuration space,
a power cycle undoes it, and a boot-time service puts it back. To be rid of it
entirely, run the uninstaller and reboot.

---

## Is this your problem?

- `lspci -vv` says `BAR 2: current size: 256MB` on a card with 12 GB or more.
- The kernel log says:

      Can't resize LMEM BAR - platform support is missing
      Using a reduced BAR size of 256MiB.
      Consider enabling 'Resizable BAR' or similar, if available in the BIOS.

- The driver reports only a couple of hundred megabytes of CPU-accessible VRAM,
  on a card that has far more than that.
- There is no **Above 4G Decoding** option anywhere in your BIOS, or there is
  one and turning it on changed nothing.

If your BIOS has an **Above 4G Decoding** option, turn it on first and reboot.
On its own that is usually not enough — see below — but it costs nothing.

Do not read too much into that setting, though. What matters is not whether the
option exists or is switched on, but whether your firmware actually publishes an
MMIO window above 4 GiB. Those are not the same thing: the Lenovo P520 tested
here has Above 4G Decoding **disabled** in its BIOS and publishes four such
windows anyway. The tool looks at what is really there rather than at the
setting, and tells you.

---

## What it actually does

Arc cards put a PCIe switch between the GPU and its root port.
`pci_resize_resource()` only reprograms the bridge directly above a device, so
when the kernel tries to grow the BAR it fails with `-ENOSPC` no matter how much
address space the machine has. **That is the real problem, and it is the same
whether or not your firmware offers Above 4G Decoding.**

The fix is to write the size you want into the card's Resizable BAR capability
first, then remove and rescan the whole branch, so that Linux sizes every bridge
window in the chain at once.

There is a second problem on older machines: some firmware publishes no MMIO
window above 4 GiB at all, so even after re-enumeration there is nowhere to put
a large BAR. `pci=nocrs` makes Linux ignore the firmware's address map and use
the whole physical space instead.

**That second part is conditional, and the installer works out whether you need
it.** On a machine that already publishes a window above 4 GiB it is left off —
in particular on a machine with several host bridges, each holding its own slice
of the address space, discarding that description would be a step backwards.

---

# Enabling a large BAR

## Install

Download these three files into **one folder**:

    install.sh
    hp-rebar-sleeper.sh
    hp-rebar-sleeper.service

Or clone the repository, which does the same thing:

    git clone https://github.com/the13th-undecimber/hp-rebar-sleeper-system
    cd hp-rebar-sleeper-system

Now open a terminal, go to the folder you put them in, and look at what is
there:

    cd ~/Downloads
    ls

All three names should be in that list. Your download folder is named in your
system's language, so it may not be called `Downloads` — use whatever yours is
called. If one of the files is missing, the installer stops and tells you which.

See what it would do. This changes nothing:

    sudo bash ./install.sh --dry-run

If the plan looks right, do it:

    sudo bash ./install.sh

Then reboot.

The installer looks at the cards actually fitted and works out the rest: which
device, which driver, which PCIe root port, how large a BAR the card advertises,
and whether this machine needs `pci=nocrs`. It adds the kernel arguments through
`/etc/default/grub.d/hp-rebar-sleeper.cfg`, so `/etc/default/grub` is not
touched and nothing of yours is edited.

On **Fedora Silverblue, Bazzite, Bluefin** and the other rpm-ostree systems,
`/etc/default/grub` is not where kernel arguments live at all, so the installer
uses `rpm-ostree kargs` instead and writes down what it added so
`--uninstall` can take it back out. That builds a new deployment, which is why
the reboot is the part that puts it in place — and why the deployment you were
on before stays in the boot menu, kernel arguments and all, as a way back.
Tested on Bazzite; see [verified systems](#verified-systems).

> **If you installed an earlier version of this by hand,** remove the arguments
> you added to `/etc/default/grub` first and run `update-grub`. Otherwise they
> will be there twice, and the uninstaller will not be able to remove them.

## Check it worked

    journalctl -b -t hp-rebar-sleeper

A successful boot looks like this:

    0000:67:00.0: 256 MiB -> 4 GiB (driver i915, root port 0000:64:00.0)
    0000:67:00.0: ReBAR control 0x00000822 -> 0x00000c22
    asking plymouth to quit before the framebuffer moves
    unbinding simpledrm from simple-framebuffer.0
    removing 0000:64:00.0 subtree
    rescanning
    0000:67:00.0: BAR2 0x0000048000000000-0x00000480ffffffff (4096 MiB)
    loading i915
    loading xe

And the card agrees:

    $ sudo lspci -s 67:00.0 -vv | grep -E 'Region 2:|BAR 2'
      Region 2: Memory at 48000000000 (64-bit, prefetchable) [size=4G]
        BAR 2: current size: 4GB, supported: 256MB 512MB 1GB 2GB 4GB

You can ask what the state of things is at any time, without changing anything:

    sudo /usr/local/sbin/hp-rebar-sleeper.sh check

## Uninstall

    sudo bash ./install.sh --uninstall

Then reboot. That removes the service, the script and the GRUB drop-in, and
leaves `/etc/hp-rebar-sleeper.conf` alone if you wrote one. Your BAR goes back
to what the firmware gives it.

**If the machine will not start**, hold Shift during boot to get the GRUB menu,
press `e`, and add this to the end of the line beginning `linux`:

    systemd.mask=hp-rebar-sleeper.service

Press Ctrl-X to boot. That starts the machine with this turned off, and you can
uninstall from there.

## Verified systems

| Machine | Generation | Cards | Driver | Result | Needed |
|---|---|---|---|---|---|
| HP Z230 | Haswell, 2013 | B580 | `xe` | 16 GiB | `pci=nocrs` |
| HP Z230 | | Pro B60 + A310 | `xe` + `i915` | 32 GiB + 4 GiB | `pci=nocrs` |
| HP Z240 | Skylake, 2015 | B580 | `xe` | 16 GiB | `pci=nocrs` |
| HP Pavilion h8 | Sandy Bridge, 2011 | A770 | `i915` | 16 GiB | `pci=nocrs`, see the appendix |
| Lenovo ThinkStation P520 | Skylake-W, 2017 | A310 | `i915` | 4 GiB | **nothing but the service** |

All on Ubuntu 26.04, and the last Z230 row again on **Bazzite** — a Fedora 45
base running kernel 7.3.5, with the kernel arguments set through
`rpm-ostree kargs` rather than GRUB. Two kernel lines that far apart reaching
the same result is the best evidence here that the method does not depend on
one kernel's behaviour. It also turned up a failure the Ubuntu runs never
showed: [a card that advertises the right size and still does not
work](#a-card-that-advertises-the-right-size-and-still-does-not-work).

The P520 is the interesting row. Its firmware publishes four separate windows
above 4 GiB, one per host bridge, and the BAR landed inside the one belonging to
the card's own bridge. **No `pci=nocrs`, no `pci=realloc`** — the re-enumeration
on its own was enough. On the three HP machines, which publish nothing above
4 GiB, `pci=nocrs` was required.

Worth knowing: that P520 has **Above 4G Decoding disabled** in its BIOS and
publishes those windows regardless. Whatever that option controls on this
platform, it is not this. Go by what the firmware actually publishes, which is
what `check` reports.

What was in the machine. A Xeon W-2123, 32 GB of RAM, **Above 4G Decoding
disabled**, and the root filesystem on an NVMe SSD in the board's own NVMe slot
— not one of the PCIe slots, which held four cards:

| Slot | Card |
|---|---|
| 1 | NVMe SSD on an adapter card, for data |
| 2 | Arc A310 |
| 5 | NVIDIA GT 1030 |
| 7 | USB port expansion card |

The first run was with the A310 and no second graphics card: install, reboot, and
the BAR was 4 GiB at `0x48000000000` — inside the window belonging to the card's
own host bridge, with no kernel argument beyond the driver blacklist.

The GT 1030 and the data NVMe card went in afterwards, with those settings left
exactly as they were. The machine still came up, still held the 4 GiB BAR, and
both graphics cards worked. That is the configuration that was in the machine
when `pci=nocrs` was later forced on by hand and hung it, which is covered next.

### A card that advertises the right size and still does not work

There is a second way for this to go wrong, and it looks nothing like a small
BAR. The card advertises its full size — `lspci` and this script both agree it
is 32 GiB — and yet it does not work at all. No driver is attached, nothing
appears under `/sys/class/drm` for it, and software cannot see the card.

What happened is that the kernel never gave the card **an address**. The size in
the Resizable BAR register is what the card *asks for*, not what it *got*. If
the request does not fit when the machine starts, every one of the card's BARs
is left at zero, the driver cannot even reach the card's registers, and the
probe fails:

    pci 0000:03:00.0: BAR 2 [mem size 0x800000000 64bit pref]: can't assign; no space
    xe 0000:03:00.0: [drm] Attempting to resize bar from 0MiB -> 32768MiB
    xe 0000:03:00.0: [drm] *ERROR* Failed to map GTTMMADR_BAR
    xe 0000:03:00.0: probe with driver xe failed with error -5

`from 0MiB` is the tell. That is a card holding nothing.

An **Arc Pro B60** on the Z230 does exactly this on some kernels, because its
32 GiB BAR is not all it asks for. The card supports SR-IOV, so the kernel also
sizes the BARs for seven virtual functions — another 56 GiB — and the whole
request, about 88 GiB, has to be placed as one. Where it does not fit on the
first attempt, even the card's 16 MiB register BAR and its 2 MiB ROM fail with
`no space`, which is the signature: a 16 MiB BAR does not fail for want of room
unless the window above it was never established.

**The re-enumeration fixes this, and that is now part of what the service is
for.** Removing the root port and rescanning makes the kernel place the card
again from scratch, after the rest of the machine has settled, and on the Z230
that put the B60's BAR at `0x1000000000` where the boot-time attempt had placed
nothing. No extra kernel argument was needed — not `pci=realloc`, nothing beyond
what was already there.

So `check` will tell you when a card holds no address, and treat it as work to
do even though there is nothing to resize:

    0000:03:00.0: this card holds no address at all, so its driver cannot attach.
    0000:03:00.0: 32 GiB, unassigned -> re-enumerate  (driver xe, root port 0000:00:01.0)

It may still not fit. If it does not, the service puts the card back as it found
it and says so.

### Machines with more than one host bridge

Ordinary desktops and single-socket workstations have one PCI host bridge.
Server-class boards often have several — one per socket, or per IIO stack — and
the firmware gives each its own slice of the address space.

**`pci=nocrs` throws that description away.** With a single host bridge that is
the whole point and it works. With several it is destructive: on the P520, four
host bridges, adding `pci=nocrs` by hand hung the machine before the desktop
appeared, with no picture on either graphics card and no way to reach a console.

The P520 does not need `pci=nocrs`, so the installer never offers it there. But
a machine that has several host bridges **and** publishes nothing above 4 GiB
would be asked for it. If yours is one of those, the installer stops and says
so before doing anything. Nothing is written to firmware, so deleting
`pci=nocrs` from the kernel line at the GRUB menu gets you back.

No machine in that category has been tested. If you have one, the result either
way would be worth an issue.

### Will my other cards still work?

`pci=nocrs` changes how Linux assigns addresses to **every** PCIe device, not
just the graphics card. Where it is not needed, it is not used at all.

As this is written, the Z230 is running three PCIe devices at once under it: a
Pro B60 holding a 32 GiB BAR, an A310 holding a 4 GiB BAR on a different root
port and a different driver, and an NVMe SSD on an adapter card in a third slot.
All three work.

Beyond that: an NVMe SSD on an adapter card was partitioned, written and read
back normally on two different machines; a second graphics card — an NVIDIA
GT 1030 and a Quadro K2000, both on `nouveau` — kept working alongside a card
holding a large BAR; and every onboard controller on the test machines ran under
it throughout: network, USB, SATA, audio.

On the P520, a PCIe USB port expansion card sat in a fourth slot throughout and
kept working. That machine does not use `pci=nocrs`, so this says the
re-enumeration leaves such a card alone, not that `pci=nocrs` does.

Add-in network cards and HBA/RAID controllers were not tested. Nothing is
written to firmware, so if one of them misbehaves, uninstall and reboot.

### Devices sharing a root port

Resizing removes and rescans **everything** under the card's root port, so
anything else living there goes away for a moment too. The card's own HDMI audio
coming back is fine; an NVMe holding your root filesystem disappearing while the
machine is starting is not.

The script checks for this and refuses to touch a card whose root port carries
anything that is not a display or an audio device. If you know what is down
there and want it to go ahead anyway, put `ALLOW_SHARED_PORT=1` in
`/etc/hp-rebar-sleeper.conf`.

### Machines with Intel integrated graphics

Whether your machine has integrated graphics depends on the **processor fitted,
not on the model**. On a Z230 an E3-1245v3 or a Core i7-4790 has it, while an
E3-1271v3 has none at all. Check with `lspci | grep VGA`.

**On the Z240, turn it off.** With integrated graphics enabled in the BIOS that
machine will not start at all with an Intel Arc card fitted. It stops before the
OS with diagnostic code 3.3, "the embedded controller has timed out waiting for
BIOS to return from graphics initialization". Seen with both an A310 and a B580.
An NVIDIA card in the same slot starts fine with integrated graphics on, so this
is specific to having both an Intel integrated GPU and an Intel Arc card.

Whether a Z230 with an integrated-graphics processor does the same thing was not
tested; the Z230 here has none. If your machine stops with code 3.3, turning
integrated graphics off is the first thing to try.

There is a second, unrelated reason to keep this in mind.
`modprobe.blacklist=i915` holds back the integrated GPU as well as an Alchemist
card, so if the service does not run you are left with no display at all. The
installer notices an integrated Intel GPU and blacklists only what is strictly
needed, rather than both drivers.

<sub>On the Z240 there is a way around the firmware problem, but it is not
something to rely on: start the machine once with a non-Intel card fitted and
integrated graphics on, shut down, and swap the Arc card in. The firmware keeps
that state until its settings are reset, and a CMOS clear or a BIOS update
undoes it.</sub>

## Messages you can ignore

**`snd_hda_intel 0000:xx:xx.x: Unknown capability 0`**

This is the HDMI audio function on the Arc card, not the graphics side. Audio
works; HDMI sound was confirmed playing on a monitor attached to the card.

**`lspci` reporting a 2.5GT/s x1 link**

Arc cards drop their link to save power when idle, and `lspci` reports what the
link is doing at that moment, not what it is capable of. For the real width, ask
the root port above the card instead:

    sudo lspci -vv -s 0000:00:01.0 | grep -E 'LnkCap:|LnkSta:'

## When it does not work

| What you see | Why | What to do |
|---|---|---|
| `driver 'xe' is already bound ... resizing now would hang the machine` | The driver got there first; `modprobe.blacklist=` is missing or wrong | Check `cat /proc/cmdline` against what `hp-rebar-sleeper.sh check` prints |
| `BAR2 unassigned. 16 GiB does not fit here.` followed by `rolling back` | There is not enough address space above your RAM | The machine boots normally with the original BAR. See the appendix |
| `NOT TOUCHING THIS. Root port ... also carries:` | Something that is not a GPU lives under the same root port | Move the card to a slot of its own, or set `ALLOW_SHARED_PORT=1` if you know what is down there |
| The card is in `lspci` but has no driver, nothing under `/sys/class/drm`, and no software can see it | The kernel gave it no address at all. `dmesg` says `can't assign; no space` and the driver says `from 0MiB` | Install the service and reboot; the re-enumeration is what places it. See [above](#a-card-that-advertises-the-right-size-and-still-does-not-work) |
| Wrong screen resolution and nothing can see the card, after uninstalling by hand | `modprobe.blacklist=` was left on the kernel command line, so no driver loads | `sudo modprobe i915` (or `xe`) fixes the screen at once; remove the argument and reboot for the BAR |
| Nothing on screen at all after adding `pci=nocrs`, on any card | Your machine probably has more than one PCI host bridge | Delete `pci=nocrs` from the kernel line at the GRUB menu. See [above](#machines-with-more-than-one-host-bridge) |
| The machine stops before the OS, power LED blinking red and white | This is the firmware, not this project | Count the blinks: red is the major number, white the minor. `3.3` is a graphics initialisation timeout |
| Cycles fails with a oneAPI initialization error | Blender, not the BAR. **Embree on GPU** needs a ray tracing library that ships as its own package, and Blender may switch that option on by itself after an update | `sudo apt install libze-intel-gpu-raytracing`, then confirm with `ldconfig -p \| grep ze_intel_gpu_raytracing`. Turning Embree on GPU off avoids it too, but you lose hardware ray tracing |

## Configuration file

Optional, `/etc/hp-rebar-sleeper.conf`:

    SKIP="0000:0a:00.0"    # leave this card alone
    MAX_SIZE_IDX=13        # never ask for more than 2^13 MiB = 8 GiB
    ALLOW_SHARED_PORT=1    # resize even if the root port carries other devices

---

# Arc Pro B60

The B60 is a different case and most of the page above does not apply to it.

## There is nothing to resize

The Pro B60 24GB advertises a 32 GiB BAR out of the box. On a machine that needs
`pci=nocrs`, that argument alone is enough; on one that does not, the card works
as it is. No service, no `modprobe.blacklist=`, no `setpci`. Running
`hp-rebar-sleeper.sh check` on such a machine says so.

**That is not the same as the card working.** The B60 also asks for 56 GiB of
SR-IOV virtual-function BARs on top of its own 32 GiB, and on some kernels that
whole request cannot be placed at startup, which leaves the card with no address
and no driver. The service fixes it, but for a different reason than usual:
there is nothing to resize, and the re-enumeration is the whole of the work.
This is its own section: [a card that advertises the right size and still does
not work](#a-card-that-advertises-the-right-size-and-still-does-not-work).

## You need a second graphics card

The B60 will not bring a machine up on its own. The firmware hangs during
graphics initialisation and the machine stops before the OS loads — on the Z230
the fan does not even spin. Fit a second graphics card to handle startup and the
B60 works normally once Linux has loaded.

The second card can be anything, another Arc or an NVIDIA card, **as long as its
video BIOS supports UEFI**. A card old enough to have a legacy-only video BIOS
will not come up on a machine running without CSM.

Integrated graphics is not enough. The Z230 used here has no integrated GPU at
all and fails in exactly the same way, so what the B60 needs is a second PCIe
graphics card, not a display.

## Two Arc cards together

A Pro B60 and an A310 run together on the Z230, on different root ports, under
different drivers, both with large BARs:

    0000:03:00.0: BAR is already 32 GiB. Nothing to do.
    0000:0a:00.0: 256 MiB -> 4 GiB (driver i915, root port 0000:00:1c.4)
    0000:0a:00.0: ReBAR control 0x00000822 -> 0x00000c22
    unbinding simpledrm from simple-framebuffer.0
    removing 0000:00:1c.4 subtree
    rescanning
    0000:0a:00.0: BAR2 0x0000000900000000-0x00000009ffffffff (4096 MiB)
    loading xe
    loading i915

The A310 drove the display and handled startup; the B60 did the work. Blender
rendered on each card alone and on both at once.

## The Z240 will not start with one

No arrangement works. Integrated graphics on or off, with a second graphics card
or without, in either slot: the machine stops with diagnostic code 3.3 whenever
a B60 is fitted. The Z230 falls back to another graphics card when one fails to
initialise; the Z240 waits for it and gives up.

<sub>My own take: if you are buying a machine for a B60, get a Z230 rather than
a Z240. Secondhand they cost less, and for an Arc card the extra years buy you
nothing. This is an opinion, not a measurement.</sub>

---

# Appendix: 36-bit machines

The HP Pavilion h8 is a 2011 Sandy Bridge desktop with an i7-2700K. It works,
with two things worth understanding.

## This h8 has a modified BIOS, for an unrelated reason

The machine runs `IPISB-CH_GPU-fix-v2`, a modified BIOS flashed from Windows.
All it does is turn legacy mode off. It does not add Above 4G Decoding, it has
no Resizable BAR setting, and the large BAR described here does not come from
it — that comes from the method on this page, the same as on every other
machine listed.

It is there because an Arc card carries no legacy video BIOS and will not start
on a machine still booting in legacy mode. On a 2011 consumer board that has to
be dealt with before anything on this page is relevant. A newer machine that can
be put into UEFI-only mode from its own setup screen needs nothing of the kind.

If you are working on an h8 of your own and an Arc card gives you no picture at
all, that is the problem to solve first, and it is a different problem from the
one this project is about.

## There is only just enough address space

Sandy Bridge addresses 36 bits, so 64 GiB of physical address space, and the
machine has 32 GB of RAM in it. That leaves about 31 GiB free above the top of
RAM, and only one 16 GiB-aligned slot inside it. A 16 GiB BAR needs that slot
and about 8 MiB more, to cover the small BAR on the card's own PCIe switch
within the same bridge window.

On kernel 6.8 it fits. On kernel 7.0 it does not, and the service puts the
original BAR back:

    BAR2 unassigned. 16 GiB does not fit here.
    rolling back to 256 MiB
    BAR2 after rollback: ...

**The machine boots normally either way.** You simply do not get the large BAR
under 7.0. If you want it there, boot a 6.8 kernel, or fit less RAM, or set
`MAX_SIZE_IDX` in the configuration file to ask for a size that does fit.

For the record, on this machine an A770 held a 16 GiB BAR while an NVMe SSD on a
PCIe adapter card and a second Arc card were installed. All three were
enumerated and assigned resources, and the SSD was partitioned, written and read
back normally.

---

## Prior art

The `setpci` plus remove-and-rescan approach is also documented in
[a gist by Anders Evenrud](https://gist.github.com/andersevenrud/eec93e9151117bc0d6b6133b40eaffa5)
for a Supermicro H11SSL-i.

---

## License and credits

Released under [CC0 1.0](LICENSE). Do what you like with it: modify it,
redistribute it, fold it into something else. No attribution required.

Written with the help of Claude (Anthropic), which also did most of the log
reading and the bisecting.

If it works on a machine not listed above, or fails on one, an issue saying so
would be useful. The output of

    sudo /usr/local/sbin/hp-rebar-sleeper.sh check

plus `cat /proc/cmdline` is enough to tell what happened.
