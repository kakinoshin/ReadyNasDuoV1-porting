# NetBSD port plan

Based on [IT3107-analysis.md](IT3107-analysis.md).

## Approach

**Create a new kernel port, `sys/arch/padre`,** with `MACHINE=padre` and `MACHINE_ARCH=sparc`.

Reasons for not extending `sys/arch/sparc`:

- `pmap.c` (8,087 lines) covers sun4/sun4c/SRMMU only and does not fit the IT3107 MMU.
- `autoconf.c` and `promlib.c` assume OpenPROM. iboot has no OpenPROM.
- `CPU_ISSUN4M`-style branches are spread across 17 files.

The userland is the existing NetBSD/sparc. `.mul`/`.div` in `lib/libc/arch/sparc` are
software implementations (`umul.S`, `divrem.m4`), and `sparc--netbsdelf-gcc` was confirmed
to emit calls to them. An `objdump` scan of the full distribution comes after a userland build.

**`machdep.cpu_arch` must always return 7.** With 8 or 9, `etc/etc.sparc/ld.so.conf` loads
`libsparc_v8.so.0`, which swaps in hardware multiply/divide.
OpenSSL's `bn-sparcv8.S` is limited to sparc64 according to the comment in `bn.inc`;
confirm against the sparc `libcrypto` after a userland build.

Window handling, traps and signals in `locore.s` start from `sys/arch/sparc`. `msiiep.c`
and `MRCOFFEE` are the precedent for a PCI-integrated SoC.

## Traps in existing code

- `locore.s:4506-4509` patches `.mul`/`.umul`/`.div`/`.udiv` to hardware instructions at
  run time on V8 CPUs. **padre must remove this.**
- `-Wa,-Av8` in the kernel `CFLAGS` only permits the assembler, which is fine, but V8
  instructions must be scanned for in CI the way `check-v7.sh` does.
- `KERNBASE` is `0xf0000000`; on padre it is `0x80000000`. User space is only 1 GiB, so
  `VM_MAXUSER_ADDRESS`, `USRSTACK` and `MAXDSIZ` need review.
- `flush` is emulated from the illegal instruction trap. The `ld.elf_so` PLT code, signal
  trampolines and GCC trampolines depend on it.
- **`spl` cannot use PSR.PIL.** The field is a single global-disable bit, so IPL levels must
  be built in software. They cannot be built from the INTC masks either: an edge-triggered
  line that is masked loses its edge. `spl` only moves `ci_cpl`, and an interrupt the IPL
  holds off is marked pending and run from `splx`, as on x86 and in `arm/pic`.
  Every mask write needs the bug 505 dummy write.
  Trap levels are fixed per line and cannot be programmed, so the IPL of a line comes from
  the table, not from the trap level. The `sparc` port's `ipl.h` and softint scheme, which
  rely on real PIL levels and the sun4m soft interrupt register, do not carry over.
- **Kernel stacks must stay in the direct map.** The window handlers run with traps off, and
  a TLB miss there resets the CPU. Addresses at `0xf8000000` and above can miss.
- NAND access turns PCI off (`PCI_FEATURE_PCION`), and doing so under a running EHCI
  controller killed it on RAIDiator. A NetBSD NAND driver must quiesce PCI/USB first, or
  the port must leave NAND alone at run time.
- KVA is just under 128 MiB at `0xf8000000-0xffff0000`. `kernel_map` goes there, with the
  same entries shared in every process PGD, as Linux does.

## Development environment

| Purpose | Tool | Location |
|---|---|---|
| Bare-metal checks | GCC 16.2.0 / binutils 2.47 (`sparc-elf`) | `toolchain/sparc-elf` |
| NetBSD kernel and userland | NetBSD trunk `build.sh` (GCC 14 / binutils 2.46) | `src/netbsd-tools` |

## Milestones

| # | Work | Done when | Hardware |
|---|---|---|---|
| M0 | Toolchain | Cross compilers work | No |
| M1 | A way to run the probe | **Done:** `padre_go.ko` starts `probe-boot.bin` on bare metal | Yes |
| M2 | Minimal kernel | **Done:** threads switch, 100 Hz timer interrupts drive `kpause`, kernel reaches the root device prompt | Yes |
| M3 | pmap | **Done:** user `pmap`, traps, system calls, `fork` and `flush` emulation run from a test `init` on a RAM disk | Yes |
| M4 | Userland | **Done:** `/rescue/sh` runs from a RAM disk, with pipes, subshells and signals, driven over serial | Yes |
| M5 | PCI and USB | **Done:** `pcic`, `uhci`, `ehci`; root on USB storage, multi-user boot to `login:` with the full sparc userland | Yes |
| M6 | Ethernet | **Done:** `gm0` at 1000baseT, DHCP from userland, multi-user boot with an NFS root | Yes |
| M7 | SATA | Analyse LP and DJ, attach `wd`. **In progress:** `wd0`/`wd1` attach at Ultra-DMA mode 6 without LP, interrupt driven; reads, writes and an FFS file system verified on a scratch SSD | Yes |

USB comes before Ethernet because the VIA controllers are standard: existing drivers give
us storage without any custom IP analysis.

## Running from USB

1. `tools/mkusbroot.sh FILE` builds the root image from the sparc distribution; write it to
   a USB stick as the whole disk, with no label. The kernel mounts `sd0c`.
2. `tools/build-kernel.sh PADRE_USB` builds the kernel and `hw/kmod/padre_go.ko`.
   `PADRE_USB_SINGLE` boots single-user, because `padre_go.ko` passes no boot flags.
3. On RAIDiator, after it has finished booting, copy the module over and run it detached
   from the ssh session, since `insmod` never returns:

   ```sh
   nohup sh -c "sleep 2; insmod /tmp/padre_go.ko" &
   ```

   The kernel stops the GMAC that RAIDiator leaves receiving before it reuses any memory
   (see risk 14). Kernels from before that need `ifconfig eth0 down; rmmod padre_gmac`
   first.
4. The console is UART0 at 9600 bps. A power cycle returns to RAIDiator.

## Running from NFS

1. `tools/mkusbroot.sh -n SERVER:PATH FILE.tgz` builds the same root as a tarball with
   owners and device nodes, an NFS `fstab` and `dhcpcd` off.
2. On the server, as root: extract it with `tar -xpzf FILE.tgz --numeric-owner -C PATH`,
   so that files keep NetBSD's IDs, and export `PATH` to the NAS with `rw,no_root_squash`.
   Mounts use TCP, since current servers no longer offer NFS over UDP.
3. `tools/build-kernel.sh PADRE_NFS` builds a kernel with the client address, gateway and
   `SERVER:PATH` fixed in `conf/PADRE_NFS`; change them there for another network. Load it
   as in step 3 above.
4. The disks attach as `wd0` and `wd1`. With the X-RAID disks in, their data is live, so
   only read them (`/dev/rwd0c`, the whole disk); roots built before the `wd` nodes were
   added need `mknod /dev/rwd0c c 11 2` (minor is unit * 8 + partition). Write tests use
   a scratch SSD alone in bay 1, with RAIDiator installed on it by a factory reset, and
   a region past the last partition and clear of the X-RAID superblock near the end.
   A disklabel would go in sector 0 over RAIDiator's MBR, so a file system goes on a
   wedge instead, which lives only in memory: `tools/fstest.sh`, copied into the NFS root, adds
   one with `dkctl addwedge` (the `dk` nodes are char/block 168), runs `newfs`, copies
   files, checks them with `fsck_ffs -n` and checksums, and with `check` repeats the
   checks after a reboot. `sort` there needs a file argument, since the root has no
   `/dev/stdin`.
5. The client address must be outside the router's DHCP range: `192.168.0.104` was
   taken by another device (`gm0: DAD duplicate address`) and the root mount failed.
   `PADRE_NFS` now uses `192.168.0.250`, and the export must name the same address.

## Risks and open items

`tools/build-kernel.sh` builds the kernel and `padre_go.ko` around it. `build.sh` does not
know `MACHINE=padre` yet.

1. **Boot path.** For development this is solved: `hw/kmod/padre_go.ko` enters an image from
   RAIDiator without touching flash, and GCC 16 builds the module, so the gcc 3.3 series is
   not needed. Each run needs a power cycle. This needs RAIDiator to stay on the disks, so
   a standalone boot still depends on iboot, whose image encryption is unsolved
   (`rn_nops` only fits iboot 1.00a030, and the Duo has 1.00a043).
2. **Serial.** M1 onward needs a 3.3 V TTL UART connection.
3. **No emulator.** QEMU has no padre model, which limits what can be checked without
   hardware. A minimal emulator may be worth building for M2 onward.
4. **Unexpected TLB traps.** Linux has a workaround option for them. The walker and A/D bits
   are measured, see `IT3107-analysis.md`; these traps have not been seen yet.
5. **LP is left running.** SATA PIO, SATA DMA and Ethernet run without LP, but it keeps
   running the state RAIDiator left (often in the middle of an X-RAID resync), and how to
   stop it is not known. Its firmware only acts on events, and with NetBSD driving the
   channels no LP register or LP state in S3 SRAM changed in two boots of reads, nor in
   a boot with SSD reads and writes. `paide` clears the LP channel enables so that a
   trigger is refused. LP itself is not stopped.
6. **Loading late after boot.** `padre_go.ko` overwrites `0x90000000` without asking Linux. The
   one run 4 hours after boot left Linux wedged, and runs right after boot all worked. The
   cause is not proven, so load it soon after boot.
7. **Unexplained Linux panic.** One NULL dereference in an interrupt handler at boot, before
   any module was loaded, after a run that ended in a power pull. It has not recurred.
8. **No NAND writes.** They risk bricking the unit, and recovery options for iboot are limited.
9. **No timecounter.** The kernel still uses the MI dummy counter. `delay()` counts timer 1
   down in `TM_CNTDIAG`, which could also back a timecounter.
10. **Software `spl` is lightly tested.** It now defers interrupts in software. A
    multi-user NFS boot with USB, Ethernet and SATA DMA reads and writes ran clean, but
    nested deferral (several lines pending at different IPLs) has not been looked at
    closely.
11. **Slow traps.** Every trap from user mode moves all user windows through `pcb_rw`, and
    each executable mapping invalidates the whole I-cache.
12. **FPU emulation is partial.** `libc` and `/rescue` contain FPU instructions; the kernel
    emulates them with `sys/arch/sparc/fpu`, but signal contexts do not save FP state. The
    full userland was scanned: it has no V8 multiply or divide.
13. **Dynamic binaries.** `machdep.cpu_arch` returns 7. `ld.elf_so` needed an `iflush` after
    writing the PLT header, because the I-cache does not see stores and the sparc code had
    no flush there.
14. **DMA left running by RAIDiator.** The GMAC RX DMA keeps writing frames after the
    hand-over. Before it was stopped from Linux, ARP and IGMP frames turned up at offsets
    `0x000` and `0x800` of NetBSD pages, the layout of Linux's 2 KiB RX buffers. Symptoms
    varied from run to run: illegal instructions in `libcrypto`, a misaligned mutex, a
    corrupted inode block, and `sh` reading NULs from `/sbin/sysctl`. With the interface
    stopped first, a full multi-user boot and two MD5 passes over the userland were clean.
    `gmac_quiesce()` now does this at boot, as `padre_gmac`'s close does, and a multi-user
    run with eth0 left up was clean. SATA DMA during an X-RAID resync has not been ruled
    out the same way.
15. **Kernel gaps seen at multi-user boot.** No `msgbuf` (`dmesg` fails) and no `rnd`
    device nodes (`/dev/random`, `/dev/urandom`). The debug output added while chasing
    risk 14 (deepest stack, the 30 s no-syscall watchdog, Ctrl-] dump, page dumps on
    illegal instructions, the boot-time non-cached write test) is still in.
16. **GMAC gaps.** PHY writes are dropped until there is an I2C driver for the device at
    `0x69` (see the GMAC notes in `IT3107-analysis.md`), so media cannot be changed and
    a PHY reset is not possible. The multicast hash is not worked out, so the filter
    takes all multicast. Every frame is copied in both directions, and there is no
    checksum or segmentation offload. One `dhcpcd` run crashed in `send_message` with
    a NULL interface state; the next run worked. The kernel's own DHCP client
    (`NFS_BOOT_DHCP`) got no answer, which is why `PADRE_NFS` is fully static.
17. **INTC mask writes.** Under NFS load the timer line stopped being taken: the clock
    froze for minutes and moved on only when a console interrupt rewrote the masks.
    Writing the masks and the bug 505 word with interrupts off, as Linux does, made the
    NFS boot run through. The earlier hangs under heavy USB reads may have the same cause;
    they have not been retested.
18. **SATA gaps.** `paide` runs DMA at about 19.7 MB/s on one drive and 10.6 MB/s each
    on two, limited by the CPU copying through a bounce buffer. Completions come from the
    disk interrupts; a DMA timeout ends the transfer with the data if the engine did
    finish and with an error otherwise. Writes have only been tried on the scratch SSD.
    The reset is now libata's hardreset and debounce, retried up to three times, with
    Infrant's PHY writes around it; the
    2 TB drives, whose transfer-mode setting failed after the older reset, have not been
    retried with it. RAIDiator may be resyncing X-RAID when NetBSD is loaded; the
    COMRESET stops the command in flight, but see risk 5 for LP. A link event is printed
    at most once a second; hot plug is not handled.
19. **Console input can stop.** Once, input sent during a PIO read stopped the UART0
    receive interrupt for good, as a burst did under Linux. The clock now checks for a
    character that waited two ticks with no receive interrupt and collects it from a soft
    interrupt, printing `pcons: receive interrupt lost` with the status the first time.
    That path has not been seen to run yet. Later the receive interrupt stopped after
    the USB serial adapter on the host was unplugged and replugged while NetBSD ran; the
    count stayed put for good and the rescue did not run either.
20. **NFS root failures were an address conflict.** One boot failed every `nfs_boot`
    send with `EADDRNOTAVAIL` (49); a later one reported `DAD duplicate address` for
    192.168.0.104, which another device had from DHCP. `PADRE_NFS` now uses
    192.168.0.250, outside the range seen in use (see Running from NFS).
