# hp-rebar-sleeper-system

Resizable BAR / Large BAR for Intel Arc cards that Linux will not resize by
itself. No BIOS modification, nothing written to firmware.

Why it works, what was measured, and what to do when it goes wrong:
[TECHNICAL.md](TECHNICAL.md).

- [Read this first](#read-this-first)
- [Is this your problem?](#is-this-your-problem)
- [Install](#install)
- [Check it worked](#check-it-worked)
- [Uninstall](#uninstall)
- [Settings that need your attention](#settings-that-need-your-attention)
- [Tested setups](#tested-setups)
- [Prior art](#prior-art)
- [License and credits](#license-and-credits)

---

## Read this first

1. **Linux only.** None of this applies to Windows.
2. **Four machines have been tested**, three HP and one Lenovo. The approach is
   not specific to a vendor, but nobody has tried it anywhere else.
3. **Only the BAR itself is verified.** The card ends up with a large BAR and
   software can then use it. That is all that was checked.
4. **Gaming performance was not compared.** One game was run and the numbers
   are in [tested setups](#tested-setups), but nothing was ever run on the same
   machine with a small BAR, so none of it says what the large BAR is worth.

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

Do not read too much into that setting. The installer looks at what your
firmware actually does rather than at the setting, and tells you.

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
`pci=nocrs`. On Fedora, Bazzite and the other rpm-ostree systems it uses
`rpm-ostree kargs`; everywhere else it writes
`/etc/default/grub.d/hp-rebar-sleeper.cfg` and leaves `/etc/default/grub` alone.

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

**If it did not work,** see [TECHNICAL.md](TECHNICAL.md#troubleshooting).

## Uninstall

    sudo bash ./install.sh --uninstall

Then reboot. The service, the script and the kernel arguments go; a
`/etc/hp-rebar-sleeper.conf` you wrote stays. Your BAR goes back to what the
firmware gives it.

**If the machine will not start**, hold Shift during boot for the GRUB menu,
press `e`, and add this to the end of the line beginning `linux`:

    systemd.mask=hp-rebar-sleeper.service

Ctrl-X boots with this turned off, and you can uninstall from there.

On rpm-ostree systems, choose the previous deployment in the boot menu instead.
It has the old kernel arguments and is the more reliable way back.

---

## Settings that need your attention

The installer works everything else out by itself. These are the things it
cannot do for you.

### Turn Intel integrated graphics off

**A Z240 with integrated graphics enabled will not start with an Arc card
fitted.** It stops before the OS with diagnostic code 3.3.

Whether your machine has an integrated GPU depends on the **processor fitted,
not the model**. On a Z230, an E3-1245v3 or a Core i7-4790 has one; an E3-1271v3
has none. Check with `lspci | grep VGA`.

### A Pro B60 needs a second graphics card

**The B60 will not bring a machine up on its own.** Fit a second graphics card
to handle startup — another Arc or an NVIDIA card, **as long as its video BIOS
supports UEFI**. Integrated graphics is not enough; it has to be a second PCIe
graphics card.

### Give the card a slot of its own

The script refuses to touch a card whose root port carries anything that is not
a display or an audio device, because resizing removes and rescans everything
under that port. Move the card to another slot, or set `ALLOW_SHARED_PORT=1` if
you know what is down there.

### Configuration file

Optional, `/etc/hp-rebar-sleeper.conf`:

    SKIP="0000:0a:00.0"    # leave this card alone
    MAX_SIZE_IDX=13        # never ask for more than 2^13 MiB = 8 GiB
    ALLOW_SHARED_PORT=1    # resize even if the root port carries other devices

---

## Tested setups

| Machine | Generation | Cards | Driver | Result | Needed |
|---|---|---|---|---|---|
| HP Z230 | Haswell, 2013 | B580 | `xe` | 16 GiB | `pci=nocrs` |
| HP Z230 | | Pro B60 + A310 | `xe` + `i915` | 32 GiB + 4 GiB | `pci=nocrs` |
| HP Z240 | Skylake, 2015 | B580 | `xe` | 16 GiB | `pci=nocrs` |
| HP Pavilion h8 | Sandy Bridge, 2011 | A770 | `i915` | 16 GiB | `pci=nocrs`, kernel 6.8 |
| Lenovo ThinkStation P520 | Skylake-W, 2017 | A310 | `i915` | 4 GiB | **nothing but the service** |

Ubuntu 26.04 throughout, and the Z230 again on **Bazzite** — Fedora 45 base,
kernel 7.3.5, same result.

- **Z230 with a Pro B60 and an A310 together:** both held large BARs, on
  different root ports under different drivers. Blender rendered on each card
  alone and on both at once.
- **Pavilion h8:** a 36-bit machine with only just enough address space. 16 GiB
  works on kernel 6.8; on 7.0 the service rolls back and the machine boots
  normally with the original BAR.
- **Z240 with a Pro B60:** does not start, in any arrangement.
- **Also worked alongside:** NVMe SSDs on adapter cards, a second graphics card
  on `nouveau`, a PCIe USB expansion card, and every onboard controller.
- **Not tested:** add-in network cards, HBA and RAID controllers.

**One game benchmark.** Black Myth Wukong through Proton on Bazzite, Z230 with a
Pro B60, 1080p medium with FSR and frame generation: 59 fps average, 32 fps
minimum. High settings with ray tracing: 17 fps. **Nothing was run with a small
BAR for comparison**, so this says nothing about what the large BAR is worth,
and a built-in benchmark is not the same as playing the game. Details and the
comparison that was not taken: [TECHNICAL.md](TECHNICAL.md#a-game-benchmark).

Addresses, kernel differences and the arithmetic behind all of this:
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
