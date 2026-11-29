#!/bin/bash
# hp-rebar-sleeper - give every Intel Arc GPU in this machine the largest resizable
# BAR it advertises, on systems whose firmware publishes no MMIO window above
# 4 GiB.
#
# Why this is needed: pci_resize_resource() only reprograms the bridge directly
# above the device.  Arc cards put a PCIe switch between the GPU and its root
# port, so growing BAR2 at runtime fails with -ENOSPC.  Setting the ReBAR size
# first and then forcing a full re-enumeration makes Linux size every bridge
# window in the chain, drawing from the >4 GiB root-bus window that pci=nocrs
# opens up.
#
# Required on the kernel command line:
#   pci=nocrs                   so the root bus has address space above 4 GiB
#   modprobe.blacklist=<mods>   so no driver binds before this runs.
#                               Run "hp-rebar-sleeper.sh check" to see which modules.
#
# Usage:
#   hp-rebar-sleeper.sh check     read-only.  Print what would be done and stop.
#   hp-rebar-sleeper.sh           do it.  This is what the systemd unit runs.
#
# Optional /etc/hp-rebar-sleeper.conf:
#   SKIP="0000:0a:00.0"    leave these devices alone
#   MAX_SIZE_IDX=13        never ask for more than 2^13 MiB (8 GiB)

set -u

REBAR_CTL=428                 # ReBAR capability @0x420, entry-0 Control at +0x08
CONF=/etc/hp-rebar-sleeper.conf

SKIP=""
MAX_SIZE_IDX=63
ALLOW_SHARED_PORT=0

# shellcheck source=/dev/null
[ -r "$CONF" ] && . "$CONF"

MODE=${1:-apply}
case "$MODE" in
    check|apply) ;;
    modules) ;;          # print the minimal blacklist, one module per line
    needs-nocrs) ;;      # exit 0 if this machine needs pci=nocrs, 1 if it does not
    *) echo "usage: ${0##*/} [check|modules]" >&2; exit 2 ;;
esac

log() {
    if [ "$MODE" = modules ]; then
        :
    elif [ "$MODE" = check ]; then
        printf '%s\n' "$*"
    else
        logger -t hp-rebar-sleeper -- "$*"
        printf 'hp-rebar-sleeper: %s\n' "$*"
    fi
}

# ---------------------------------------------------------------- helpers ---

# Which driver claims this PCI device ID.  Alchemist (DG2) is i915, Battlemage
# (BMG) is xe.  Anything else we do not recognise is reported, not guessed.
module_for() {
    case "$1" in
        56[0-9a-f][0-9a-f]|4f8[0-9a-f]) echo i915 ;;
        e2[0-9a-f][0-9a-f])             echo xe   ;;
        *)                              echo ""   ;;
    esac
}

# The root port above a device: the first component of its sysfs path below
# the host bridge.  A device sitting directly on the root bus returns itself.
# Does the firmware already publish an MMIO window above 4 GiB?  If it does,
# Linux has somewhere to put a large BAR and pci=nocrs is not needed: the
# re-enumeration alone is enough.  pci=nocrs is for the machines that publish
# nothing up there, and on a box with several host bridges, each with its own
# slice of the address space, throwing that description away would be worse
# than useless.
has_window_above_4g() {
    local line start
    while read -r line; do
        case "$line" in *": PCI Bus "*) ;; *) continue ;; esac
        start=${line%%-*}
        start=${start// /}
        case "$start" in *[!0-9a-fA-F]*|"") continue ;; esac
        [ $(( 16#$start )) -ge 4294967296 ] && return 0
    done < /proc/iomem
    return 1
}

# How many PCI host bridges this machine has.  One is the ordinary desktop and
# workstation case; server-class boards often have one per processor socket or
# per IIO stack, each with its own slice of the address space described in the
# firmware's _CRS.  pci=nocrs throws that description away, which is survivable
# with a single bridge and, measured on a Lenovo P520 with four, is not.
host_bridge_count() {
    local d n=0
    for d in /sys/devices/pci[0-9a-f]*:[0-9a-f]*; do
        [ -d "$d" ] && n=$((n + 1))
    done
    printf '%s\n' "$n"
}

# Everything under a root port is removed and rescanned together, so anything
# else living there goes away for a moment too.  A graphics card and its own
# HDMI audio function coming back is fine; an NVMe holding the root filesystem,
# a network card or a USB controller disappearing mid-boot is not.  List any
# endpoint under this port that is neither display nor audio.
foreign_under_port() {
    local rp=$1 d bdf cls path
    for d in /sys/bus/pci/devices/*; do
        bdf=${d##*/}
        [ "$bdf" = "$rp" ] && continue
        path=$(readlink -f "$d") || continue
        case "$path" in */"$rp"/*) ;; *) continue ;; esac
        cls=$(cat "$d/class" 2>/dev/null) || continue
        case "$cls" in
            0x03*)    continue ;;   # display controller
            0x0403*)  continue ;;   # audio device, i.e. the card's own HDMI out
            0x0604*|0x0600*|0x0601*) continue ;;  # bridges, not endpoints
        esac
        printf '%s(%s) ' "$bdf" "$cls"
    done
}

rootport_of() {
    local p
    p=$(readlink -f "/sys/bus/pci/devices/$1") || return 1
    p=${p#/sys/devices/}
    p=${p#pci*/}
    printf '%s\n' "${p%%/*}"
}

# Highest set bit of a number, or -1 if none.
highest_bit() {
    local v=$1 b i=-1
    for b in $(seq 0 31); do
        [ $(( (v >> b) & 1 )) -eq 1 ] && i=$b
    done
    printf '%s\n' "$i"
}

# How a device's line reads in the plan.  Usually a resize; for a card that
# already advertises the right size but holds no address, there is nothing to
# resize and the re-enumeration is the whole of the work.
change_desc() {
    if [ "$1" -eq "$2" ]; then
        printf '%s, unassigned -> re-enumerate\n' "$(human_size "$2")"
    else
        printf '%s -> %s\n' "$(human_size "$1")" "$(human_size "$2")"
    fi
}

# 2^idx MiB rendered for humans.
human_size() {
    local idx=$1
    if [ "$idx" -ge 10 ]; then
        printf '%s GiB\n' $(( 1 << (idx - 10) ))
    else
        printf '%s MiB\n' $(( 1 << idx ))
    fi
}

bar2_of() { sed -n 3p "/sys/bus/pci/devices/$1/resource" 2>/dev/null; }

# Was this BAR given an address at all?  A resource line of all zeroes means the
# kernel could not place it.  This matters because the ReBAR control register
# says what the card *asks for*, not what it *got*: a card can advertise its full
# size and still hold no address, in which case its driver cannot even map its
# registers and the probe fails.  Measured on an Arc Pro B60, which asks for a
# 32 GiB BAR plus 56 GiB of SR-IOV virtual-function BARs and was left with
# nothing at all on one kernel while another placed it at 0x1000000000.
bar_unassigned() {
    local line
    line=$(sed -n "$(( $2 + 1 ))p" "/sys/bus/pci/devices/$1/resource" 2>/dev/null) || return 1
    case "$line" in
        "0x0000000000000000 0x0000000000000000"*) return 0 ;;
        *)                                        return 1 ;;
    esac
}

wait_for_dev() {
    local i
    for i in $(seq 1 50); do
        [ -r "/sys/bus/pci/devices/$1/resource" ] && return 0
        sleep 0.1
    done
    return 1
}

# The graphics modules named in modprobe.blacklist= on the kernel command line.
# Only xe and i915 are ours to load; anything else there was blacklisted by the
# user for their own reasons and must be left alone.
blacklisted_modules() {
    local list m
    list=$(sed -n 's/.*\bmodprobe\.blacklist=\([^ ]*\).*/\1/p' /proc/cmdline)
    for m in $(printf '%s' "$list" | tr ',' ' '); do
        case "$m" in xe|i915) printf '%s\n' "$m" ;; esac
    done
}

in_list() {
    local needle=$1 item
    shift
    for item in $@; do [ "$item" = "$needle" ] && return 0; done
    return 1
}

if [ "$MODE" = needs-nocrs ]; then
    has_window_above_4g && exit 1 || exit 0
fi

# ------------------------------------------------------------- discovery ---

BDFS=""       # devices we will resize
PORTS=""      # their root ports, de-duplicated
MODULES=""    # every module seen, de-duplicated; these get loaded afterwards
NEEDBLACK=""  # modules that actually have to be kept out of the way at boot
BLOCKED=""    # check mode only: devices whose driver is bound right now
REFUSED=""    # devices left alone because their root port carries something else
UNASSIGNED="" # devices the kernel gave no address at all
declare -A CUR TGT PORT MOD

for path in /sys/bus/pci/devices/*; do
    bdf=${path##*/}

    [ -r "$path/vendor" ] || continue
    [ "$(cat "$path/vendor")" = "0x8086" ] || continue
    [ "$(cat "$path/class" 2>/dev/null)" = "0x030000" ] || continue
    [ -r "$path/resource2_resize" ] || continue        # no ReBAR, not for us

    did=$(cat "$path/device"); did=${did#0x}
    mod=$(module_for "$did")

    if [ -z "$mod" ]; then
        log "$bdf: Intel GPU $did is not a device this script knows. Skipping."
        continue
    fi

    # Remember every module we saw, even for devices we skip, so that "check"
    # can print a complete modprobe.blacklist= line.
    in_list "$mod" "$MODULES" || MODULES="$MODULES $mod"

    if in_list "$bdf" "$SKIP"; then
        log "$bdf: listed in SKIP. Leaving alone."
        continue
    fi

    sup=$(cat "$path/resource2_resize")
    tgt=$(highest_bit "$((0x$sup))")
    if [ "$tgt" -lt 0 ]; then
        log "$bdf: advertises no resizable BAR sizes. Skipping."
        continue
    fi
    [ "$tgt" -gt "$MAX_SIZE_IDX" ] && tgt=$MAX_SIZE_IDX

    ctl=$(setpci -s "$bdf" "$REBAR_CTL.l" 2>/dev/null) || {
        log "$bdf: cannot read the ReBAR control register. Are you root? Skipping."
        continue
    }
    cur=$(( (0x$ctl >> 8) & 0x3F ))

    rp=$(rootport_of "$bdf") || { log "$bdf: cannot find its root port. Skipping."; continue; }
    if [ "$rp" = "$bdf" ]; then
        log "$bdf: sits directly on the root bus, no bridge to reprogram. Skipping."
        continue
    fi

    # Work this out before the "already the right size" exit below, so that
    # "check" on a machine where the service has already run still tells you
    # whether the topology is safe.
    foreign=$(foreign_under_port "$rp")

    if bar_unassigned "$bdf" 0 || bar_unassigned "$bdf" 2; then
        unassigned=1
    else
        unassigned=0
    fi

    if [ "$cur" -eq "$tgt" ] && [ "$unassigned" = 0 ]; then
        log "$bdf: BAR is already $(human_size "$tgt"). Nothing to do."
        if [ -n "$foreign" ] && [ "$MODE" != apply ]; then
            log "$bdf: note: root port $rp also carries: $foreign"
            log "$bdf: if this ever did need resizing, it would be refused for that."
        fi
        continue
    fi

    if [ "$unassigned" = 1 ]; then
        log "$bdf: this card holds no address at all, so its driver cannot attach."
        log "$bdf: re-enumerating its root port is the one thing that might place it."
        UNASSIGNED="$UNASSIGNED $bdf"
    fi

    if [ -n "$foreign" ]; then
        if [ "$ALLOW_SHARED_PORT" = 1 ]; then
            log "$bdf: root port $rp also carries: $foreign"
            log "$bdf: ALLOW_SHARED_PORT=1 is set, carrying on anyway."
        else
            log "$bdf: NOT TOUCHING THIS. Root port $rp also carries: $foreign"
            log "$bdf: resizing removes and rescans everything under $rp, and those"
            log "$bdf: devices would disappear while the machine is starting. If one"
            log "$bdf: of them holds your root filesystem, that is not survivable."
            log "$bdf: move the card to a slot of its own, or set ALLOW_SHARED_PORT=1"
            log "$bdf: in $CONF if you know what is down there."
            REFUSED="$REFUSED $bdf"
            continue
        fi
    fi

    # Clearing COMMAND and removing a root port under a live driver deadlocks
    # in the driver's remove path while device_lock is held, which wedges the
    # machine.  In "check" that is the normal state of a running desktop and
    # only worth noting; in "apply" it means modprobe.blacklist= is missing and
    # we must not touch the device.
    if [ -e "$path/driver" ]; then
        drv=$(basename "$(readlink -f "$path/driver")")
        if [ "$MODE" != apply ]; then
            log "$bdf: $(change_desc "$cur" "$tgt")  (driver $mod, root port $rp)"
            log "$bdf: '$drv' is bound right now, so this needs a reboot with the blacklist set."
            BLOCKED="$BLOCKED $bdf"
            in_list "$mod" "$NEEDBLACK" || NEEDBLACK="$NEEDBLACK $mod"
            in_list "$rp" "$PORTS" || PORTS="$PORTS $rp"
        else
            log "$bdf: driver '$drv' is already bound and the BAR is not yet $(human_size "$tgt")."
            log "$bdf: resizing now would hang the machine. Check modprobe.blacklist=$mod"
        fi
        continue
    fi

    BDFS="$BDFS $bdf"
    CUR[$bdf]=$cur
    TGT[$bdf]=$tgt
    PORT[$bdf]=$rp
    MOD[$bdf]=$mod
    in_list "$rp" "$PORTS" || PORTS="$PORTS $rp"
    in_list "$mod" "$NEEDBLACK" || NEEDBLACK="$NEEDBLACK $mod"

    log "$bdf: $(change_desc "$cur" "$tgt")  (driver $mod, root port $rp)"
done

MODULES=${MODULES# }
NEEDBLACK=${NEEDBLACK# }
BDFS=${BDFS# }
PORTS=${PORTS# }
UNASSIGNED=${UNASSIGNED# }

# ----------------------------------------------------------------- check ---

if [ "$MODE" = modules ]; then
    for m in $NEEDBLACK; do printf '%s\n' "$m"; done
    exit 0
fi

if [ "$MODE" = check ]; then
    echo
    if [ -z "$MODULES" ]; then
        echo "No Intel Arc GPU with a resizable BAR was found."
        exit 0
    fi
    if [ -n "$REFUSED" ]; then
        echo "Left alone because the root port is shared:$REFUSED"
        echo "Nothing above will be resized unless you move the card or set"
        echo "ALLOW_SHARED_PORT=1 in $CONF."
        echo
    fi
    if [ -n "$UNASSIGNED" ]; then
        echo "Holding no address at all:$UNASSIGNED"
        echo "The kernel could not place these cards' BARs anywhere, so their drivers"
        echo "cannot attach and the cards are unusable as they stand. There is nothing"
        echo "to resize on them; re-enumerating their root port is the whole of the work,"
        echo "and it may still not fit. Check with: lspci -k -s <device>"
        echo
    fi
    if grep -q 'pci=nocrs' /proc/cmdline; then
        # pci=nocrs is what opens those windows, so with it in place /proc/iomem
        # shows them whether or not the firmware publishes any of its own.  The
        # question cannot be answered from inside a boot that already has it.
        NOCRS="pci=nocrs "
        WINDOW_NOTE="pci=nocrs is already on this machine's kernel command line, which is why
there are MMIO windows above 4 GiB to see.  That makes it impossible to tell
from here whether the firmware would publish any on its own, so take no
answer from this about whether you still need it.  To find out, boot once
without it: at the GRUB menu press e and delete it from the kernel line.
Nothing is written to firmware, so that experiment costs one reboot."
    elif has_window_above_4g; then
        NOCRS=""
        WINDOW_NOTE="This machine already publishes an MMIO window above 4 GiB, so pci=nocrs is not needed."
    else
        NOCRS="pci=nocrs "
        WINDOW_NOTE="This machine publishes no MMIO window above 4 GiB, so pci=nocrs is needed to open one."
        bridges=$(host_bridge_count)
        if [ "$bridges" -gt 1 ]; then
            WINDOW_NOTE="$WINDOW_NOTE

!!  But this machine has $bridges PCI host bridges, and pci=nocrs discards the
!!  per-bridge address map that the firmware uses to keep them apart.  On a
!!  Lenovo P520 with four host bridges that hung the machine before the desktop
!!  appeared, with no picture on either graphics card.  This combination has
!!  never been seen to work.  Try it only if you can get back in afterwards."
        fi
    fi

    if [ -z "$BDFS" ] && [ -z "$BLOCKED" ] && [ -n "$REFUSED" ]; then
        exit 0
    fi
    if [ -z "$BDFS" ] && [ -z "$BLOCKED" ]; then
        # A BAR that is already at full size may be the firmware's doing, or it
        # may be this service's doing earlier in this same boot.  The setting is
        # volatile, so do not tell someone they can drop a service that is the
        # only reason their BAR is large.
        if systemctl is-enabled --quiet hp-rebar-sleeper.service 2>/dev/null; then
            echo "Nothing to resize right now."
            echo "The BAR size resets at every power-off, and this service is what puts"
            echo "it back, so leave it enabled."
        else
            echo "Nothing needs resizing on this machine."
            echo "You do not need modprobe.blacklist= and you do not need the service."
        fi
    else
        echo "$WINDOW_NOTE"
        echo
        echo "Put this on your kernel command line:"
        echo
        echo "    ${NOCRS}modprobe.blacklist=$(echo "$NEEDBLACK" | tr ' ' ',')"
        echo
        echo "Or, if you expect to swap cards around, this works for any Arc card"
        echo "and never has to be edited again:"
        echo
        echo "    ${NOCRS}modprobe.blacklist=xe,i915"
        echo
        echo "Would resize:$BDFS$BLOCKED"
        echo "Would remove and rescan:$PORTS"
        [ -n "$BLOCKED" ] && echo "Install the service, then reboot."
    fi
    exit 0
fi

# ----------------------------------------------------------------- apply ---

# Load the drivers.  As well as the ones our own devices need, load anything
# the kernel command line told the kernel to hold back on our behalf: that way
# "modprobe.blacklist=xe,i915" is safe to leave in place permanently, and
# swapping cards needs no change to the boot loader.
finish() {
    local m
    for m in $(blacklisted_modules); do
        in_list "$m" "$MODULES" || MODULES="$MODULES $m"
    done
    for m in $MODULES; do
        log "loading $m"
        modprobe "$m" || log "modprobe $m failed"
    done
    exit 0
}

[ -n "$BDFS" ] || { log "nothing to do"; finish; }

if ! grep -q 'pci=nocrs' /proc/cmdline && ! has_window_above_4g; then
    log "WARNING: this machine publishes no MMIO window above 4 GiB and pci=nocrs"
    log "         is not set, so the resize will probably not fit"
fi

for bdf in $BDFS; do
    setpci -s "$bdf" COMMAND=0000 || { log "$bdf: failed to clear COMMAND"; finish; }
    ctl=$(setpci -s "$bdf" "$REBAR_CTL.l")
    new=$(printf '%08x' $(( (0x$ctl & ~0x3F00) | (TGT[$bdf] << 8) )))
    setpci -s "$bdf" "$REBAR_CTL.l=$new" || { log "$bdf: failed to write ReBAR control"; finish; }
    log "$bdf: ReBAR control 0x$ctl -> 0x$new"
done

# At boot the Plymouth splash may be drawing on simpledrm, which scans out the
# UEFI GOP framebuffer inside the old BAR2.  Let it go before that memory moves.
# Cosmetic only: the splash ends a few seconds early.
if command -v plymouth >/dev/null 2>&1 && plymouth --ping >/dev/null 2>&1; then
    log "asking plymouth to quit before the framebuffer moves"
    plymouth quit >/dev/null 2>&1 || log "plymouth quit failed (continuing)"
fi

SFB=/sys/bus/platform/drivers/simple-framebuffer
if [ -e "$SFB/simple-framebuffer.0" ]; then
    log "unbinding simpledrm from simple-framebuffer.0"
    echo simple-framebuffer.0 > "$SFB/unbind" 2>/dev/null \
        || log "simpledrm unbind failed (continuing)"
fi

# Do NOT re-enable memory decode here: with the larger size the old base address
# is truncated to 0, so the BAR would overlap DRAM.  The rescan reprograms it and
# the driver enables decode via pci_enable_device().
for rp in $PORTS; do
    log "removing $rp subtree"
    echo 1 > "/sys/bus/pci/devices/$rp/remove" || log "$rp: remove failed"
done

log "rescanning"
echo 1 > /sys/bus/pci/rescan || { log "rescan failed"; finish; }

# ------------------------------------------------------- verify, roll back ---

FAILED=""
FAILPORTS=""

for bdf in $BDFS; do
    if ! wait_for_dev "$bdf"; then
        log "$bdf: did not reappear after the rescan"
        continue
    fi
    read -r s e _ < <(bar2_of "$bdf")
    if [ "$s" = "0x0000000000000000" ] && [ "$e" = "0x0000000000000000" ]; then
        log "$bdf: BAR2 unassigned. $(human_size "${TGT[$bdf]}") does not fit here."
        FAILED="$FAILED $bdf"
        in_list "${PORT[$bdf]}" "$FAILPORTS" || FAILPORTS="$FAILPORTS ${PORT[$bdf]}"
    else
        log "$bdf: BAR2 $s-$e ($(( (e - s + 1) / 1048576 )) MiB)"
    fi
done

if [ -n "$FAILED" ]; then
    for bdf in $FAILED; do
        log "$bdf: rolling back to $(human_size "${CUR[$bdf]}")"
        setpci -s "$bdf" COMMAND=0000 2>/dev/null
        ctl=$(setpci -s "$bdf" "$REBAR_CTL.l" 2>/dev/null) || continue
        old=$(printf '%08x' $(( (0x$ctl & ~0x3F00) | (CUR[$bdf] << 8) )))
        setpci -s "$bdf" "$REBAR_CTL.l=$old" || log "$bdf: could not restore ReBAR control"
    done

    for rp in $FAILPORTS; do
        echo 1 > "/sys/bus/pci/devices/$rp/remove" 2>/dev/null
    done
    echo 1 > /sys/bus/pci/rescan 2>/dev/null

    for bdf in $FAILED; do
        if wait_for_dev "$bdf"; then
            read -r s e _ < <(bar2_of "$bdf")
            log "$bdf: BAR2 after rollback: $s-$e ($(( (e - s + 1) / 1048576 )) MiB)"
        else
            log "$bdf: did not reappear after the rollback"
        fi
    done

    log "a smaller BAR may fit: set MAX_SIZE_IDX in $CONF and reboot."
    log "note that a card's own BAR is not always all it asks for - SR-IOV"
    log "virtual-function BARs count too, and MAX_SIZE_IDX cannot shrink those."
fi

finish
