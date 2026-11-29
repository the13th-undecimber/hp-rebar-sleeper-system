# hp-rebar-sleeper-system

Resizable BAR / Large BAR for Intel Arc cards that Linux will not resize by
itself. No BIOS modification, nothing written to firmware.

Why it works, and every measurement behind it: [TECHNICAL.md](TECHNICAL.md).

- [Read this first](#read-this-first)
- [Is this your problem?](#is-this-your-problem)
- [Install](#install)
- [Check it worked](#check-it-worked)
- [Uninstall](#uninstall)
- [Configuration file](#configuration-file)
- [When it does not work](#when-it-does-not-work)
- [Fedora, Bazzite and other rpm-ostree systems](#fedora-bazzite-and-other-rpm-ostree-systems)
- [Arc Pro B60](#arc-pro-b60)
- [Tested systems](#tested-systems)
- [Prior art](#prior-art)
- [License and credits](#license-and-credits)

---

## Read this first

1. **Linux only.** None of this applies to Windows.
2. **Four machines have been tested**, three HP and one Lenovo. The approach is
   not specific to a vendor, but nobody has tried it anywhere else.
3. **Only the BAR itself is verified.** The card ends up with a large BAR and
   software can then use it. That is all that was checked.
4. **Gaming performance was not measured.** There are no frame rates here.

Nothing here modifies your BIOS. No flashing, no `setup_var.efi`, no modified
firmware image. The change lives in the card's PCI configuration space, a power
cycle undoes it, and a boot-time service puts it back. To be rid of it, run the
uninstaller and reboot.

---

## Is this your problem?

- `lspci -vv` says `BAR 2: current size: 256MB` on a card with 12 GB or more.
- The kernel log says:

      Can't resize LMEM BAR - platform support is missing
      Using a reduced BAR size of 256MiB.
      Consider enabling 'Resizable BAR' or similar, if available in the BIOS.

- The driver reports only a couple of hundred megabytes of CPU-accessible VRAM,
  on a card that has far more.
- There is no **Above 4G Decoding** option anywhere in your BIOS, or there is
  one and turning it on changed nothing.

If your BIOS has **Above 4G Decoding**, turn it on and reboot before anything
else. On its own that is usually not enough, but it costs nothing.

Do not read too much into that setting. What matters is whether your firmware
publishes an MMIO window above 4 GiB, which is not the same thing — the Lenovo
P520 tested here has the option **disabled** and publishes four such windows
anyway. The tool looks at what is really there and tells you.

---

## Install

Download these three files into **one folder**:

    install.sh
    hp-rebar-sleeper.sh
    hp-rebar-sleeper.service

Or clone the repository, which does the same thing:

    git clone https://github.com/the13th-undecimber/hp-rebar-sleeper-system
    cd hp-rebar-sleeper-system

Open a terminal, go to that folder, and check the files are there:

    cd ~/Downloads
    ls

Your download folder is named in your system's language, so it may not be called
`Downloads`. If a file is missing, the installer stops and tells you which.

See what it would do. This changes nothing:

    sudo bash ./install.sh --dry-run

If the plan looks right:

    sudo bash ./install.sh

Then reboot.

The installer works the rest out by itself: which card, which driver, which root
port, how large a BAR the card advertises, and whether this machine needs
`pci=nocrs`. Kernel arguments go in `/etc/default/grub.d/hp-rebar-sleeper.cfg`,
so `/etc/default/grub` is not touched.

> **If you installed an earlier version of this by hand,** remove the arguments
> you added to `/etc/default/grub` first and run `update-grub`. Otherwise they
> will be there twice and the uninstaller cannot remove them.

## Check it worked

    journalctl -b -t hp-rebar-sleeper

A successful boot:

    0000:67:00.0: 256 MiB -> 4 GiB (driver i915, root port 0000:64:00.0)
    0000:67:00.0: ReBAR control 0x00000822 -> 0x00000c22
    asking plymouth to quit before the framebuffer moves
    unbinding simpledrm from simple-framebuffer.0
    removing 0000:64:00.0 subtree
    rescanning
    0000:67:00.0: BAR2 0x0000048000000000-0x00000480ffffffff (4096 MiB)
    loading i915

And the card agrees:

    $ sudo lspci -s 67:00.0 -vv | grep -E 'Region 2:|BAR 2'
      Region 2: Memory at 48000000000 (64-bit, prefetchable) [size=4G]
        BAR 2: current size: 4GB, supported: 256MB 512MB 1GB 2GB 4GB

To ask what the state of things is at any time, without changing anything:

    sudo /usr/local/sbin/hp-rebar-sleeper.sh check

## Uninstall

    sudo bash ./install.sh --uninstall

Then reboot. The service, the script and the GRUB drop-in go; a
`/etc/hp-rebar-sleeper.conf` you wrote stays. Your BAR goes back to what the
firmware gives it.

**If the machine will not start**, hold Shift during boot for the GRUB menu,
press `e`, and add this to the end of the line beginning `linux`:

    systemd.mask=hp-rebar-sleeper.service

Ctrl-X boots with this turned off, and you can uninstall from there.

## Configuration file

Optional, `/etc/hp-rebar-sleeper.conf`:

    SKIP="0000:0a:00.0"    # leave this card alone
    MAX_SIZE_IDX=13        # never ask for more than 2^13 MiB = 8 GiB
    ALLOW_SHARED_PORT=1    # resize even if the root port carries other devices

---

## When it does not work

| What you see | What to do |
|---|---|
| `driver 'xe' is already bound ... resizing now would hang the machine` | `modprobe.blacklist=` is missing or wrong. Compare `cat /proc/cmdline` with what `hp-rebar-sleeper.sh check` prints |
| `BAR2 unassigned. 16 GiB does not fit here.` then `rolling back` | Not enough address space above your RAM. The machine boots normally with the original BAR. Set `MAX_SIZE_IDX` to ask for less |
| `NOT TOUCHING THIS. Root port ... also carries:` | [Devices sharing a root port](#devices-sharing-a-root-port) |
| The card is in `lspci` but has no driver and nothing under `/sys/class/drm` | [The card holds no address](#the-card-holds-no-address) |
| Nothing on screen after adding `pci=nocrs` | [More than one host bridge](#more-than-one-host-bridge) |
| Wrong screen resolution and nothing can see the card, after uninstalling by hand | `modprobe.blacklist=` was left on the kernel command line. `sudo modprobe i915` (or `xe`) fixes the screen at once; remove the argument and reboot for the BAR |
| The machine stops before the OS, power LED blinking red and white | Firmware, not this project. Count the blinks: red is the major number, white the minor. `3.3` is a graphics initialisation timeout — see [Intel integrated graphics](#intel-integrated-graphics) |
| Blender's Cycles fails with a oneAPI initialization error | Blender, not the BAR. **Embree on GPU** needs a separate package: `sudo apt install libze-intel-gpu-raytracing` |

### Messages you can ignore

**`snd_hda_intel 0000:xx:xx.x: Unknown capability 0`** — the HDMI audio function
on the card. Audio works.

**`lspci` reporting a 2.5GT/s x1 link** — Arc cards drop their link when idle.
For the real width, ask the root port above the card:

    sudo lspci -vv -s 0000:00:01.0 | grep -E 'LnkCap:|LnkSta:'

### The card holds no address

**Symptom.** The card advertises its full size, but no driver attaches, nothing
appears under `/sys/class/drm`, and no software can see it. `dmesg` says
`can't assign; no space`, and the driver says `Attempting to resize bar from
0MiB`.

**Fix: install the service and reboot.** The re-enumeration is the whole of the
work — there is nothing to resize. `check` reports it as such.

**Measured.** Arc Pro B60 on a Z230 running Bazzite: no driver, no address. After
installing: 32 GiB BAR, driver attached, display output. No extra kernel
argument was needed. Why this happens: [TECHNICAL.md](TECHNICAL.md).

### More than one host bridge

**`pci=nocrs` is destructive on these machines.** On a Lenovo P520 with four host
bridges, adding it by hand hung the machine before the desktop appeared, with no
picture on either graphics card.

Machines like this usually do not need it, and the installer does not offer it
there. If yours needs it *and* has several host bridges, the installer stops and
warns you first. Nothing is written to firmware, so deleting `pci=nocrs` from
the kernel line at the GRUB menu gets you back.

That combination has never been tested. If you have one, an issue either way
would be useful.

### Other cards in the machine

**Worked.** NVMe SSDs on adapter cards, on three machines. A second graphics
card — NVIDIA GT 1030 and Quadro K2000, both on `nouveau`. A PCIe USB port
expansion card. Every onboard controller throughout: network, USB, SATA, audio.
Three PCIe devices at once on the Z230: a B60 at 32 GiB, an A310 at 4 GiB on
another root port, and an NVMe SSD.

**Not tested.** Add-in network cards, HBA and RAID controllers. Nothing is
written to firmware, so if one misbehaves, uninstall and reboot.

### Devices sharing a root port

Resizing removes and rescans **everything** under the card's root port. The
card's own HDMI audio coming back is fine; an NVMe holding your root filesystem
disappearing mid-boot is not.

The script refuses to touch a card whose root port carries anything that is not
a display or an audio device. To override, set `ALLOW_SHARED_PORT=1` in the
configuration file.

### Intel integrated graphics

**Z240 with integrated graphics enabled: did not start.** Diagnostic code 3.3,
before the OS, with both an A310 and a B580. An NVIDIA card in the same slot
started fine.

**Fix: turn integrated graphics off in the BIOS.**

Whether your machine has one depends on the **processor fitted, not the model**.
On a Z230, an E3-1245v3 or a Core i7-4790 has it; an E3-1271v3 has none. Check
with `lspci | grep VGA`. A Z230 with an integrated GPU was not tested.

There is a second reason this matters: `modprobe.blacklist=i915` would hold back
an integrated GPU as well, leaving you with no display if the service does not
run. Where one is present, the installer blacklists only what is needed.

---

## Fedora, Bazzite and other rpm-ostree systems

**Works, tested on Bazzite.** Fedora 45 base, kernel 7.3.5, on the Z230 with a
Pro B60 and an A310. Same result as Ubuntu.

`/etc/default/grub` is not where kernel arguments live on these systems, so the
installer uses `rpm-ostree kargs` instead and records what it added so
`--uninstall` can take it back out. The install builds a new deployment, which
is why the reboot is what puts it in place.

**To get back:** the deployment you were on before stays in the boot menu,
kernel arguments and all. Choose it, or run `rpm-ostree rollback`. This is more
reliable than editing the kernel line.

---

## Arc Pro B60

**There is nothing to resize.** The Pro B60 24GB advertises a 32 GiB BAR out of
the box. On a machine that needs `pci=nocrs`, that argument alone is enough.

**But advertising it is not the same as holding it.** The B60 can end up with no
address at all and no driver — see [the card holds no
address](#the-card-holds-no-address). The service fixes that, and on this card
that is the only thing it does.

**You need a second graphics card.** The B60 will not bring a machine up on its
own: the firmware hangs during graphics initialisation and the machine stops
before the OS. On the Z230 the fan does not even spin. Any second card works,
another Arc or an NVIDIA card, **as long as its video BIOS supports UEFI**.
Integrated graphics is not enough — the Z230 here has none at all and fails the
same way, so what it needs is a second PCIe graphics card, not a display.

**Two Arc cards together: worked.** A Pro B60 and an A310 on the Z230, different
root ports, different drivers, both with large BARs. The A310 drove the display
and handled startup; the B60 did the work. Blender rendered on each card alone
and on both at once.

**The Z240 will not start with one.** No arrangement works: integrated graphics
on or off, with or without a second graphics card, either slot. Diagnostic code
3.3 whenever a B60 is fitted.

<sub>My own take: if you are buying a machine for a B60, get a Z230 rather than
a Z240. Secondhand they cost less, and for an Arc card the extra years buy you
nothing. This is an opinion, not a measurement.</sub>

---

## Tested systems

| Machine | Generation | Cards | Driver | Result | Needed |
|---|---|---|---|---|---|
| HP Z230 | Haswell, 2013 | B580 | `xe` | 16 GiB | `pci=nocrs` |
| HP Z230 | | Pro B60 + A310 | `xe` + `i915` | 32 GiB + 4 GiB | `pci=nocrs` |
| HP Z240 | Skylake, 2015 | B580 | `xe` | 16 GiB | `pci=nocrs` |
| HP Pavilion h8 | Sandy Bridge, 2011 | A770 | `i915` | 16 GiB | `pci=nocrs`, and see below |
| Lenovo ThinkStation P520 | Skylake-W, 2017 | A310 | `i915` | 4 GiB | **nothing but the service** |

Ubuntu 26.04 throughout, and the Z230 again on Bazzite.

**The P520 needed no `pci=nocrs` at all.** Its firmware publishes four windows
above 4 GiB, one per host bridge, and the BAR landed in the one belonging to the
card's own bridge. Its BIOS has Above 4G Decoding **disabled** and publishes
them regardless.

**The Pavilion h8 is a 36-bit machine and only just fits.** A 16 GiB BAR works
on kernel 6.8 and does not on kernel 7.0, where the service rolls back and the
machine boots normally with the original BAR. That machine also runs a modified
BIOS, `IPISB-CH_GPU-fix-v2`, for an unrelated reason: it turns legacy mode off,
which a 2011 consumer board needs before an Arc card will start at all. It adds
no Above 4G Decoding and no Resizable BAR setting, and the large BAR does not
come from it.

Addresses, address maps and the arithmetic behind all of this:
[TECHNICAL.md](TECHNICAL.md).

---

## Prior art

The `setpci` plus remove-and-rescan approach is also documented in
[a gist by Anders Evenrud](https://gist.github.com/andersevenrud/eec93e9151117bc0d6b6133b40eaffa5)
for a Supermicro H11SSL-i.

## License and credits

Released under [CC0 1.0](LICENSE). Do what you like with it: modify it,
redistribute it, fold it into something else. No attribution required.

Written with the help of Claude (Anthropic), which also did most of the log
reading and the bisecting.

If it works on a machine not listed above, or fails on one, an issue saying so
would be useful. The output of

    sudo /usr/local/sbin/hp-rebar-sleeper.sh check

plus `cat /proc/cmdline` is enough to tell what happened.
