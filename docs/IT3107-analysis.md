# Infrant IT3107 (Padre / NEON) hardware analysis

Primary sources, from the NETGEAR GPL archive `RNR4_RND4_RND2_4.1.6_WW_src.zip`:
`linux-2.6.17.8/arch/padre`, `include/asm-padre`, `kernel_modules/` and
`glibc-2.3.2.ds1/debian/patches/infrant.dpatch`.
The official URL returns 404, so the archive comes from the Wayback Machine. The parts
used here are in `refs/gpl/extracted/`.

Confidence labels:
**[confirmed]** stated in source / **[inferred]** reasoned from source, not checked on
hardware / **[unknown]** not yet determined.
Unless listed under "Observed on the target unit", nothing has been checked on hardware.

## Observed on the target unit

From the serial console of one ReadyNAS Duo v1 during a normal boot. This shows what the
stock firmware reports; the instruction-level probe has not run yet.

| Item | Observed |
|---|---|
| Firmware | RAIDiator 4.1.16 |
| Boot loader | iboot 1.00a043, built 2008-10-01 (**not** the a030 that `rn_nops` needs) |
| Board | `bid = 01`, `BOARDID=1`, `ECC ON` |
| RAM | **1 GiB** (`Memory: 1010048k/1048576k`), not the stock 256 MiB |
| Console | 9600 8N1, ttyS0 at IRQ 7, login prompt on serial |
| NAND | Samsung 64 MiB, `0x00000000-0x00100000` and `0x00100000-0x04000000`, 0 bad blocks |
| Ethernet PHY | ID `0x0141, 0x0c` (Marvell OUI), linked at 1000 Mbps |
| Disks | 2 SATA on `ide1`/`ide2` at IRQ 32/33, DMA on channels 0/1, X-RAID |
| LP | Disk status reports `LP_S`; `Padre NSP IO` scans SATA at load |
| PCI/USB | No USB controller probe lines in the kernel log before hotplug |

Sending `i` at 9600 baud right after `Loading ...` stops at the `iboot>` prompt on the Duo,
with this help text. The commands have not been tried and their effects are unknown:

```
tftp MAC IP IPsvr file mem
nand
usb
ics v12
ICS reg val
pci v17
reason x
go mem
auto
```

### Measured instruction behaviour

`hw/probe` built with `-DUSERLAND`, run as a static Linux process on RAIDiator 4.1.16.
200,000 random operand pairs per test, identical over 3 runs with the same seed:

| Test | Errors |
|---|---|
| `udiv` | 0 |
| `sdiv` | **4,791**, none with a non-negative dividend |
| `umul` with 2 `nop`s | 0 |
| `umul` directly after a load | 0 |

First failure: `0x8b317081 / 0x40` gives `0xfe2cc5c4`; the correct result is `0xfe2cc5c3`.

This confirms bug 940 on real hardware. The multiply hazard did not reproduce in this
sequence, so it stays unknown; the V7-only policy does not depend on it.

### Measured registers

Read in supervisor mode by `hw/kmod/padre_regs.ko` on RAIDiator 4.1.16. The module is built
with GCC 16.2.0 and loads into the stock 2.6.17.14 kernel without trouble.

| Register | Value | Reading |
|---|---|---|
| PSR | `004000e2` | **impl 0, ver 0**, not a LEON ID (impl 0xf, ver 3); EF and EC clear |
| WIM | `00000008` | |
| TBR | `80004060` | TBA `0x80004000`; last trap 0x06 |
| `SYS_ID` | `31071000` | IT3107; `setup.c` tests bit 12 to tell it from the IT3102 |
| `SYS_CTRL` | `00000000` | |
| `SYS_STRAP` | `00070076` | Meaning unknown |
| `LP_VERSION` | `00000001` | HW 0, FW 1, as in `/proc/cpuinfo` |
| `PCI_FEATURE` | `0000302c` | `PCION` set |
| `MMU_CONTROL` | `10000083` | IE and DE on, NF off; bits 7 and 28 unknown |
| `MMU_CACHEABLE` | `bf000000` | Top 16 MiB of the 1 GiB of RAM non-cached |
| `MMU_PGT` | `7f0fb001` | EN set; table at AHB `0x7f0fb000`, kernel VA `0xbf0fb000` |
| `DCMU_CTRL` | `40332805` | EN, DC3; write-back (WT clear) |
| `ICMU_CTRL` | `40334005` | EN, IC3 |

`MMU_PGT` confirms that kernel VA = AHB address + `0x40000000` for DDR, and that the tables
sit in the non-cached area. The DCMU and ICMU values are AHB addresses of the DC3 and IC3
regions, as `head.S` programs them.

NetBSD cannot identify this CPU from a table of Sun or LEON IDs; `impl 0, ver 0` is what
the port has to expect.

### Measured PCI

Config cycles through `0x50000cf8/cfc` work as native big-endian reads, with `PCI_SWAP`
at `0x00004444`. RAIDiator leaves this on the bus when it hands over:

| Device | ID | Class | BAR | Command | Interrupt pin |
|---|---|---|---|---|---|
| 23.0 | `1106:3038` | UHCI | I/O `0x1000` (BAR4) | I/O | A |
| 23.1 | `1106:3038` | UHCI | I/O `0x1020` (BAR4) | I/O | B |
| 23.2 | `1106:3104` | EHCI | memory `0x10010000` (BAR0) | memory | C |

Bus mastering is off on all three, so no USB controller is doing DMA at hand-over.

The GMAC is not on PCI, and **its RX DMA keeps running after `padre_go.ko` takes over.**
LAN broadcast and multicast frames (ARP, IGMP) were found written at offsets `0x000` and
`0x800` of pages NetBSD had reused, each frame after a 2-byte prefix, matching Linux's
2 KiB RX buffers. Running `ifconfig eth0 down` and `rmmod padre_gmac` before the hand-over
stops it. [confirmed: page dumps from the illegal instruction trap, then clean multi-user
runs with the interface stopped] The kernel now stops it itself at boot, see "GMAC"
under "Drivers". [confirmed: a clean multi-user run with eth0 left up]

All three functions interrupt on line 27, and line 26 is held asserted with nothing to
clear it: routing pin B to 26, as `pcibios_fixup_irqs()` does on some boards, gave a
storm of about 130,000 interrupts a second. The timer counts down in `TM_CNTDIAG`
(`0x6000004c`) at 50 kHz, from the tick period to zero. [confirmed]

### Bare-metal run

`hw/kmod/padre_go.ko` copied `hw/probe/probe-boot.bin` to `0x90000000` and entered it with
traps off, ending Linux. The image ran from its own trap table, with C code built by
GCC 16.2.0, window overflow and underflow traps served, and output on polled UART0. It
stopped the network as expected, so the machine needs a power cycle afterwards.

- The `sdiv` result matched the Linux run exactly, so it is not a Linux artefact.
- **`flush` is unimplemented:** `flush %g0` took trap 0x02 (illegal instruction) at its own
  PC, reported as `TRAP 90000020 900022a4 900022a8`.
- `boot_param` was still readable: `mem_size 0x40000000`, `cpu_type 0`, `iboot 1.00a043`.
- PSR read back as `004001e7` after writing PIL 15 (`0xfe0`): the PIL field returned **1**.
  See "Measured interrupts".
- `MMU_CONTROL` read `10000103` here and `10000083` under Linux, so bits 7 and 8 change at
  run time. `MMU_DFSR` was `00000200`, `MMU_IFSR` `00000803`, `MMU_DFADDR` `000b2908`.
- TBR kept the old trap type in its `tt` field while the new base was in place. The value
  `0x90000020` came from the kernel's last trap, the `flush` loop in the loader.

### Measured interrupts

`hw/probe/irqtest.c`, run on bare metal.

**PSR.PIL is a single bit.** Only bit 8 of the PSR exists: writes of 0-15 read back as
bit 0 of the value. With timer interrupts running, PIL 1 and 15 blocked them and PIL 0, 2,
4 and 8 did not. It is a global disable and gives no priority levels.

**The timer runs at the rate Linux assumes.** Timer 1 with prescale 24 and count 499
delivered 100 ticks in 960 UART characters (1 s at 9600 8N1), which is a 50 kHz count rate
after the prescaler. It takes trap 0x1e.

**Each INTC line has a fixed trap level.** All 48 lines were forced through `IFORCE`. Each
fired once, with `ICAUSE` showing the expected bit:

| Line | IRQ | Level | Trap |
|---|---|---|---|
| L0-15 | 0-15 | 1 | 0x11 |
| L16-27 | 16-27 | 2 | 0x12 |
| L28, L30 | 28, 30 | 3 | 0x13 |
| L29, L31 | 29, 31 | 4 | 0x14 |
| H0, H4 | 32, 36 | 5 | 0x15 |
| H1, H5 | 33, 37 | 6 | 0x16 |
| H2, H6 | 34, 38 | 7 | 0x17 |
| H3, H7 | 35, 39 | 8 | 0x18 |
| H8-12 | 40-44 | 9-13 | 0x19-0x1d |
| H13, H14 | 45, 46 | 14 | 0x1e |
| H15 | 47 | 15 | 0x1f |

The disk channels (32, 33) are levels 5 and 6, Ethernet (41) level 10, LP (44) level 13.
`ICAUSE` was read and cleared by writing the same bits back. Whether level 15 can be
blocked by PIL was not tested.

**Some lines are edge triggered, and a masked edge is lost.** Linux's `irq.c` sets lines
10, 11, 16-27, 40, 41, 43 and 44 up as level triggered: it clears their `ICAUSE` bit after
the handler and then unmasks the line. The others, among them the timer (46), UART0 (8)
and both disk channels (32, 33), are edge triggered, and Linux never clears their cause.
A disk completion that arrived while its line was masked never set `ICAUSE`: the channel
still showed its interrupt pending in `+0x84` bit 3, but the INTC had nothing. An SSD
completes within microseconds of the command, while `wdc` still holds the channel at
`IPL_BIO`, so with `spl` writing the masks about 1 % of commands waited for the 10 s
`wdc` timeout. The NetBSD kernel now keeps the masks open and defers in software, as x86
and `arm/pic` do: an interrupt above the current IPL runs at once, the others are marked
pending and run from `splx`. Only a pending level-triggered line is masked until its
handler has run. [confirmed on hardware: 1 GB of SSD reads, about 16,000 commands, with
no lost interrupts]

### Console and flash access

- `/etc/inittab` runs `getty -L ttyS1 9600`, and `padre_serial.c` registers the console with
  index 1. The rear console is UART0 (`0x60000060`), confirmed by polled output from bare metal.
- A burst of 6 command lines at 9600 baud stopped the console responding, while the system
  stayed up on the network. Reopening the port on the PC did not help. The cause is
  unconfirmed; `tools/serial-iboot.py` now paces its bytes. NetBSD saw the same once:
  input sent during a PIO disk read, with interrupts held off, and the UART0 receive
  interrupt never came again (its count stayed fixed) while the clock and network kept
  running. The likely trigger is an overrun of the one-character receiver. A repeat with
  three lines during a 50 MB read was clean, so it is not reproducible on demand.
- **NAND and PCI exclude each other.** `padre_hwcontrol` clears `PCI_FEATURE_PCION` while
  NAND is selected. Reading `mtdblock0` killed the EHCI controller (`HC died`) and returned
  I/O errors. `/dev/mtd0` returned 0 bytes. No NAND read has succeeded from Linux, and
  iboot has not been dumped.

`/proc` on the running system:

- `/proc/cpuinfo`: `ASIC: IT3107`, `neon version: 0`, `Softfpu`, `LP HW.FW version: 0.1`.
- `/proc/version`: `2.6.17.14ReadyNAS`, built with `gcc version 3.3.5 (Infrant 3.3.5-1)`.
- `/proc/interrupts`: `serial` on IRQ 8 only, `PADRE_LIST_PROCESSOR` on 44, `eth0` on 41,
  `ide1`/`ide2` on 32/33, timer on 46, `ehci_hcd`/`uhci_hcd` sharing 27, `powsw` on 11.
- `VmallocTotal: 131008 kB`, matching the area below.

LP stands for **List Processor**.

`init_mm.pgd bf0ff000` sits in the top 16 MiB of RAM, matching the non-cached page table
scheme below. The `64 MiB` NAND size is confirmed.

## Conclusion

**The IT3107 is not LEON compatible.** The integer instruction set is SPARC V8 style, and
the headers call the core the "NEON PROCESSOR", but the privileged architecture is
custom. LEON assets (GRLIB drivers, code assuming an SRMMU) cannot be reused.

| Item | Typical LEON / sun4m | IT3107 |
|---|---|---|
| MMU | SRMMU (3 levels, contexts) | Custom (2 levels 10/10/12, no contexts) |
| PTE | SRMMU format | Custom bit layout |
| `flush` instruction | Present | **Absent; the kernel emulates it from the illegal instruction trap** |
| `sdiv` | Correct | **Wrong results for negative dividends** |
| FPU | Depends on configuration | None (`-mno-fpu` plus `math-emu`) |
| Peripherals | APB/AMBA PnP | Custom IP at fixed addresses |
| Second processor | None | **LP (a SPARC core handling disk work)** |

## CPU

- PSR/WIM/TBR and the trap table are standard SPARC. 8 register windows (`sll %wim, 7` in `etrap.S`). [confirmed]
- The upper 16 bits of `SYS_ID` hold the chip number (`0x3107`, `0x1008`). [confirmed]
- Interrupts use PIL 1-15 plus a custom INTC (48 lines, H/L pairs of MASK/ICAUSE/ICLR). [confirmed]
- Atomics in use are `ldstub` and `swap`. There is no `cas`. [confirmed]
- Sources disagree on the clock: 280 MHz in one, ~400 MHz in another. [unknown]

### Multiply/divide errata

| Bug | Description | Workaround |
|---|---|---|
| 940 | `sdiv`/`sdivcc` are wrong when the dividend is negative (`CONFIG_PADRE_DIV_BUG`) | Divide absolute values with `udiv`, then restore the sign |
| Unnamed | Multiply seems to need 2 instructions before it (`dont delete these two nops`) | 2 `nop`s before `umul`/`smul` |

- The glibc patch changes `sparcv8` from `-mcpu=v8` to `-mcpu=v7`. [confirmed]
- A `umul` right after a load is also padded with `nop`s. The exact hazard is not known. [unknown]
- `hw/probe` confirmed the `sdiv` bug; see "Measured instruction behaviour".

**Policy: never use V8 multiply/divide instructions; all code is V7.** Not generating
`smul`/`umul`/`sdiv`/`udiv` avoids both errata. Reliability comes before performance.

Conflict between sources: `Zalaano666/readynas-sparc` reports success with `-mcpu=v8`,
while the DIET and Infrant sources both show the bug. Hardware `sdiv` only shows symptoms
with a negative dividend, so those binaries probably just appear to work. [inferred]

### Other errata

- Bug 505: dummy write to `0x66660000` after INTC mask writes. Active when
  `CONFIG_PADRE_TRAP10_BUG` is undefined, which is the default configuration. [confirmed]
  Linux always does the mask write and the dummy write with interrupts off. NetBSD did
  them with interrupts on at first, and under NFS load the timer line stopped being
  taken until another interrupt rewrote the masks; with interrupts off it did not
  recur. [inferred: one failing and one clean NFS boot]
- Bug 893: enabled by default in Kconfig; no code use checked yet.
- Bug 179: disabled by default.
- `CONFIG_PADRE_UNEXPECT_TLBTRAP`: described as "chip can generate unexpected TLB trap".

## Memory map

With the MMU on, kernel virtual address = physical (AHB) address + `0x40000000`.

| Virtual | Physical | Contents |
|---|---|---|
| `0x00000000-0x3fffffff` | Page tables | User space (**1 GiB only**) |
| `0x40000000` | `0x00000000` | ROM space |
| `0x50000000` | `0x10000000` | PCI (`0xcf8/0xcfc` style config) |
| `0x60000000` | `0x20000000` | APB peripherals |
| `0x70000000` | `0x30000000` | S3 on-chip SRAM |
| `0x80000000` | `0x40000000` | DDR (kernel direct map) |
| `0xf8000000-0xffff0000` | Page tables | vmalloc area (just under 128 MiB) |

Whether the direct map above `0x40000000` is fixed in hardware is inferred from `head.S`
using it before page tables exist. The exact MMU behaviour is unconfirmed. [inferred]

### Main registers

| Address | Block |
|---|---|
| `0x60000000` | INTC0 |
| `0x60000040` | Timers |
| `0x60000060` / `0x60000070` | UART0 / UART1 (ttyS1 / ttyS0; **the rear console is ttyS1**) |
| `0x60000080` | SYS (`+0x10` ID, `+0x14` CTRL, `+0x18` STRAP) |
| `0x600000c0` | GPIO |
| `0x60000100` | PCI (also NAND CE) |
| `0x60000200-` | IDE0-7 |
| `0x60001000` | LP (`+0x00c` CH_TRIG, `+0x028` VERSION) |
| `0x60002000` | MC (DMA channels at `+0x800`) |
| `0x60003000` / `0x60004000` | CP0 / CP1 (crypto) |
| `0x60005000` / `0x60006000` | DJ / RXA (XOR) |
| `0x60007000-` | SATA0-7 |
| `0x60010000` / `0x60020000` | GMAC0 / GMAC1 |

UART IRQs are 7 (UART1) and 8 (UART0); timers are 47-45. [confirmed]

## MMU

- Controlled through `ASI 0x10` (`CONTROL`, `DFSR`, `IFSR`, `DFADDR`, `CACHEABLE`, `PGT`). [confirmed]
- Switching spaces writes a physical address to `PGT` with `EN` and `FL` (TLB flush) set. [confirmed]
- 2-level tables with 4 KiB pages. The PGD has 1024 entries of 4 MiB each. [confirmed]
- Linux selects 16 KiB pages, but that is a software scheme of 4 consecutive 4 KiB PTEs;
  the hardware page is 4 KiB. [confirmed]
- Page tables live in non-cached memory (`CONFIG_PADRE_RESERVE_DMA`). [confirmed]
- TLB misses are refilled by a hardware walker, for user addresses and the `0xf8000000`
  window alike. [confirmed: `hw/probe/mmutest.c`]
- Hardware sets A and D in the table. A store to a page already in the TLB as clean still
  sets D. Clearing A or D in the table is not seen until the TLB entry goes. [confirmed]
- `sta` to `ASI 0x11` writes the stored value **to the PTE in memory** through the current
  tables and drops the page from both TLBs. A store of zero therefore unmaps the page,
  which is why Linux's `flush_tlb_page` writes the PTE back afterwards. [confirmed]
- Changing a PTE in memory alone leaves the old TLB entry in use, including for a removed
  page or revoked write access. `PGT` with `FL` empties both TLBs. [confirmed]
- A miss on an invalid PTE is not remembered: making the PTE valid is enough. [confirmed]
- R, W and X apply to supervisor accesses too. A page without U is still reachable from
  supervisor mode. [confirmed]
- User mode is refused the direct map, the register space and the kernel window, for
  reads, writes and jumps, although the direct map bypasses the page tables.
  [confirmed: `hw/init/init.c`] The direct map and registers fault as `0x09` with `DFSR`
  `0x1001` read or `0x1201` write, and an unmapped user or window page as `0x2c`.

| Fault | Trap | Status |
|---|---|---|
| Data, invalid | `0x2c` | `DFSR 0x0901` read, `0x0b01` write |
| Data, no permission | `0x09` | `DFSR 0x1101` read, `0x1301` write |
| Fetch, invalid | `0x3c` | `IFSR 0x0903` |
| Fetch, no X | `0x01` | `IFSR 0x1103` |

`DFADDR` gives the data address. So `0x200` means write, `0x800` invalid and `0x1000`
permission.

PTE bits: `U=9 R=8 W=7 X=6 C=5 T=4 A=3 D=2 Z=1 V=0`, PPN in `0xfffff000`. [confirmed]

## Caches

- Split I/D, `ASI 0x14`/`0x15`. The ICMU reads as 4 ways of 4 KiB, 16 KiB in total. [inferred]
- 16-byte lines. [confirmed]
- **DMA is not snooped.** Drivers maintain the caches explicitly, e.g. `flush_cache_dma`. [confirmed]
- Physical memory above `MMU_CACHEABLE` is non-cached (top 16 MiB of RAM by default). [confirmed]
- The PTE C bit is honoured. A read through a mapping without C returns memory, not a newer
  value held in a dirty D-cache line of a cached alias. A write through it does not update
  that line, and cleaning the line later overwrites the write.
  [confirmed: `pmap_nocache_test` in the padre kernel]
- IC3/DC3 let part of the cache act as tightly coupled memory. Linux places fast paths
  there, but the port does not need them early on.

### `flush` emulation

The instruction is not implemented, so the illegal instruction trap decodes `flush`,
computes the effective address, cleans the D-cache and invalidates the matching 4 I-cache
ways (`bad_instruction` in `arch/padre/kernel/entry.S`). [confirmed]
glibc is changed to always run `flush` when rewriting the PLT instead of relying on
`HWCAP_SPARC_FLUSH`.

## LP processor

- A second SPARC core. At boot the main CPU releases it through `SYS_CTRL` and loads the
  arrays from `lpram.c` into its I/D RAM. [confirmed]
- The firmware is `lp_s_code` (10,912 bytes) and `lp_p_code` (4,400 bytes). The kernel's
  `head.S` loads `lp_s_*`. It disassembles with 0 unknown instructions. [confirmed]
- It drives SATA, DJ, MC DMA and S3 SRAM directly at physical addresses. [confirmed]
- Drivers write a command bus address to `0x60001100 + 4*(ch+4)` and then hit `CH_TRIG`
  (`intr_to_lp` in `padre_io.ko`). [confirmed]
- For SATA it takes 32-byte descriptors: a link and the command type in the first word
  (type 2 runs LBA28, type 3 LBA48), a buffer bus address, a length with flags (issue the
  command, X-RAID), and the task file bytes. It sets the channel's DJ register, arms the
  MC DMA channel and writes the task file. Its busy bits are at `0x60001008` (bit
  ch + 4). [confirmed from the disassembly; the descriptor layout is also in
  `padre_io`'s DWARF]
- SATA PIO and DMA and Ethernet all run without LP: `paide` does what the firmware does
  from the main CPU (see the SATA notes). LP is left running, since how to stop it is not
  known (Linux starts it with `SYS_CTRL = 0x2 << 12`). [confirmed / unknown]
- **At rest the firmware only waits for events.** Its trap handler fetches pending sources
  through `0x60001030`-`0x6000103c`, queues them, and acknowledges them at `0x6000121c`.
  It takes the sources enabled at `0x60001200`: at rest only `0x80000`, the channel
  trigger; it adds a channel's own sources while it runs a command there. It keeps state
  and counters at the start of S3 SRAM (`0x70000030`-`0x700000ec`), below the GMAC
  descriptors at `0x70001000`. [from the disassembly]
- With NetBSD driving both channels, interrupts on, nothing in `0x60001000`-`0x6000102c`,
  `0x60001100`-`0x6000111c`, `0x60001200`-`0x60001204` or that S3 area changed, through
  attach, an NFS boot, 400 MB of reads on both drives at once, and checksums, in two
  boots, one of them with RAIDiator in the middle of a resync when NetBSD was loaded. LP
  busy (`0x60001008`) read 0 each time. [measured]
- `0x60001200` ignores writes from the main CPU. `0x60001004` (channel enable, `0x30`
  under RAIDiator: SATA 0 and 1) takes them; `paide` clears it so that a trigger is
  refused. [confirmed on hardware; that a cleared enable refuses a trigger is
  assumed from how Linux starts a channel]

## Boot and iboot

- The NAND driver describes a 512 Mibit (64 MiB) part; the "64 GiB" in the reference
  README looks like a typo. The first 1 MiB holds the plaintext iboot. [confirmed]
- The kernel and initrd in the rest are encrypted; iboot decrypts them with the HW engine. [confirmed]
- The kernel runs from `0x80004000`, and its start doubles as the trap table. [confirmed]
- iboot leaves `boot_param` (`mem_size`, MAC, VPD, 512 bytes) at `0x80000000`. [confirmed]
- The initrd is fixed at physical `0x01000000-0x02000000`. [confirmed]
- Serial is 3.3 V, 9600 8N1. Pressing `i` during boot opens the iboot console (`tftp`,
  `go`). This was reported on the NV, not confirmed on the Duo.
- **Binaries loaded over tftp must also be encrypted.** The `rn_nops` workaround only
  works on iboot 1.00a030. Also reported on the NV.

## Drivers

Binary only: `padre_io` (SATA/X-RAID), `padre_gmac`, `padre_i2c`, `padre_p0_led_button`,
`padre_des`. **All modules keep their DWARF and symbols.**

| Module | Functions | Notes |
|---|---|---|
| `padre_io.ko` | 196 | `.text` 141 KiB |
| `padre_gmac.ko` | 77 | `.text` 68 KiB, `depends=padre_i2c` |

Source available: `padre_serial.c`, `padre_nand_flash.c`, `padre_nor_flash.c`,
`padre_i2c_rtc.c`, `pcic.c` (arch/padre).

`tools/dwarf2c.py` turns the DWARF in `readelf --debug-dump=info` output back into C
declarations. The layouts below come from it, the offsets from the code.

### GMAC

From `padre_gmac.ko`; definitions are in `sys/arch/padre/padre/gmacreg.h`, and `if_gm`
runs on them. [confirmed: NetBSD pings, gets a DHCP lease and moves files over TCP both
ways with matching MD5]

- **The MAC is a PE-MCXMAC core**, the one in the Agere ET1310, reached indirectly:
  `0x418` takes `register << 16 | read << 1 | go`, bit 2 reports done, and `0x41c`
  holds the data. The ET1310 register names fit (`CFG1`, `CFG2`, `MAX_FRAME`,
  `MII_MGMT_*`, `STATION1/2`). MDIO goes through the core's MII management registers.
- The wrapper registers around it are at `0x400` (control: reset, RX/TX enable,
  promiscuous, multicast filter), `0x404`/`0x408` (64-bit multicast hash), `0x414`
  (VLAN tag), `0x420` (RX FIFO drain) and `0x428`.
- **M4 at `0x60000700`** is the descriptor DMA engine for both GMACs: RX/TX control
  and head, a flow-control credit count, and pending/mask/clear at `0xe0`. GMAC1's
  registers are at `+0x40`, its interrupt registers at `+0x10`. Its interrupt is line
  41 for GMAC0.
- Descriptors are 16 bytes, linked by physical address: link, buffer, control (owner,
  error, SOP, two interrupt selects, meta, EOP, direction, 24-bit size), status.
  **GMAC0 descriptors must set `INTR0`**; with `INTR1` frames arrive but no interrupt.
- **The engine only reads descriptors from S3 SRAM.** With rings in DDR it never
  advanced; at `0x30001000`, where `padre_gmac` keeps them, it did. Buffers can be DDR.
- RX frames start **2 bytes into the buffer**, and the length in the status word
  includes the FCS.
- The board PHY is a Marvell 88E1111 at address 0. Reads work, but **writes need the
  I2C device at `0x69` changed first**: `padre_gmac` rewrites its register `0x0c` and
  waits 20-80 ms around each write to a Marvell PHY. A plain write stored 0 in BMCR.
  `if_gm` drops PHY writes for now and keeps the autonegotiation RAIDiator set up.
- The MAC address is in iboot's `boot_param` at offset 8.

### SATA

From `padre_io.ko` and the LP firmware; `sys/arch/padre/padre/padreide.c` runs the
channels through `wdc`, in PIO and in DMA, with completions taken from the disk
interrupts. Most of a channel is standard, an ATA task file plus the SATA SStatus, SError
and SControl registers, and `paide` drives those as `wdc_sataprobe` and
`sata_reset_interface` do for other SATA controllers. Only the PHY setup, the interrupt
bits, the MC DMA engine and DJ are Infrant's own. [confirmed: both bays IDENTIFY as 2 TB
drives with LBA48, attach at Ultra-DMA mode 6, and the same 8 MB read in PIO and in DMA
gives the same checksum. A 256 GB SATA SSD alone in bay 1 attaches at Ultra-DMA mode 6
in about 1 s; a 64 MB write and a single-sector write read back as written, and RAIDiator
booted normally from that disk afterwards]

- **Each channel has a direct task file** at `0x60007000 + n * 0x100`: ATA register `r`
  is the low byte of the 32-bit word at `+4 * r`, and the alternate status is at
  `+0x38`. Only 32-bit accesses are used.
- **Device control writes are ignored**, so there is no software reset and no `nIEN`.
  Interrupts are turned on and off in `+0x80` instead (below).
- **PIO data goes through `+0`, one 16-bit word per 32-bit access**, after polling
  `+0x84`: bit 4 means a word can be read, bit 5 that one can be written. The low half
  holds the bytes in disk order with byte 0 in bits 15:8, so a big-endian store puts
  them in memory as they are on disk. As a number the word is byte-swapped from the ATA
  value. `wdc` marks IDENTIFY, which wants the numbers, `ATA_DRIVE_NOSTREAM`, and the
  driver swaps only then. Without the swap the model string came out pairwise swapped
  and the capacity read as 66 GB.
- `padre_io` also uses windows at `0x60000200 + n * 0x80` (command `(reg << 2) | 0x43`
  to read or `| 0x41` to write at `+8`, done in bit 0 of `+4`, data at `+0xc`). On
  this unit no command through them ever completed. [unknown why]
- PIO reads run at about 6.7 MB/s.
- **Link registers** are the standard SATA ones: SStatus at `+0x40` (`0x113` with a
  drive up), SError at `+0x44`, SControl at `+0x48`. `+0x80` and `+0x88` hold PHY setup;
  `sata_init_chan` writes `+0x88 = 0x80` and `+0x80 = 0x40000` before the COMRESET and
  `+0x80 = 0x48000` after it. `paide` wraps those writes around a COMRESET done as
  Linux's `sata_link_hardreset` does it: DET 1 for 50 ms with power management off and
  the speed held to Gen1, 200 ms without touching SStatus, then `sata_link_debounce`
  with the normal timing (the same DET for 100 ms, polled every 10 ms, within 2 s), then
  clear SError. A link that does not come up gets up to three COMRESETs, as
  `sata_init_chan` allows, and a link lost while the probe waits for BSY is reset again.
  COMRESET is the only reset there is, and it also stops a command RAIDiator left
  running. [confirmed: once, before the debounce, the SSD's link came up and dropped
  within the first second with 10b/8b and disparity errors in SError, and stayed down
  until the next COMRESET; with it, one boot attached at once and another needed all
  three COMRESETs, then ran clean]
- **The SSD exposed an earlier, home-grown reset.** With the drives' resets timed by
  trial (three COMRESETs, then SET FEATURES every 50 ms for 3 s to "settle" the drive),
  the SSD's link dropped and came back after each command, and attach could hang for
  minutes. The standard sequence above, with SError cleared, attached it at once with no
  link events. The 2 TB drives' slow transfer-mode setting after a reset, which the
  settle loop was added for, was most likely the same mistake. [confirmed on the SSD; the
  2 TB drives have not been retried]
- **`+0x80` also carries the channel's interrupt bits.** `padre_set_sata_intr` turns
  them on by setting `0x1dc00000` and off by setting `0x1c000000` and clearing
  `0x01c00000`. Linux turns them off around commands it polls from the CPU. RAIDiator
  leaves `0x05c48000` there. After the reset `paide` writes that value back with the
  interrupts on. With `0x48000` left as the reset writes it, Ultra-DMA mode setting
  failed. [confirmed on hardware]
- **Channel n interrupts on INTC line 32 + n.** `+0x84`, besides the PIO bits, holds the
  causes: bit 3 is the drive's interrupt (`0x63108` with one pending, `0x63100` idle) and
  bits 0-2 are power management and hot plug events, as `padre_sata_intr` decodes them.
  Setting `0x1c000000` in `+0x80` (keeping `0x01c00000`) acknowledges it, as
  `padre_sata_intr` does. Under RAIDiator LP reports command completion and these lines
  only carry link events, but with commands issued from the CPU the line is raised for
  each of them. [confirmed on hardware]
- **Acknowledge before handing the completion to `wdc`.** `wdc` may start the next command
  from its handler, and an acknowledge after that lost the next completion. A completion
  on one channel while the other channel's handler ran was also lost, so `paide` puts one
  handler on both lines that goes on while either channel shows bit 3. Each DMA
  completion also waits up to 1 ms for the engine's active bit to clear after the drive
  goes idle. [confirmed on hardware: two 500 MB reads at once, no lost interrupts]
- **The disk lines are edge triggered** (see Measured interrupts). Masking them in the
  INTC loses completions, so `spl` must not do that.
- **DMA goes through MC DMA channel n + 4** at `0x60002800 + (n + 4) * 0x10`: FIFO control
  at `+0` (enable `0x8000`, active `0x4000`, low 15 bits a configuration Linux sets up),
  bus address at `+8`, and the length at `+0xc` with `0x02000000` (end of packet) and
  `0x01000000` (device to memory). The engine takes one contiguous buffer. Arm it, then
  write the task file with READ/WRITE DMA (EXT); the transfer is done when the active
  bit is clear and the drive is not busy. [confirmed on hardware]
- **The DJ register for channel n is at `0x60005008 + n * 4`.** LP writes `0x90` (direct)
  before any command outside X-RAID; RAIDiator leaves other values (`0x181`, `0x4`) when
  a resync is running. `paide` writes `0x90` before each DMA command.
- DMA reads run at about 19.7 MB/s on one drive, and about 10.6 MB/s each with both
  drives reading at once; the SSD reads at about 24 MB/s. The CPU copies every transfer
  out of a bounce buffer, and that is the limit. [measured]
- **FFS works on the SSD.** On a wedge over free space past the last partition, `newfs`,
  a copy of 64 MB plus `/usr/bin` (508 files), `fsck_ffs` and checksums of every file
  were clean, and again after a power cycle and a RAIDiator boot. Reading a file runs at
  about 11 MB/s, half the raw rate. [confirmed; the cause of the slower file reads is
  not known]
- At boot RAIDiator may start an X-RAID resync onto the second disk (it did when that
  disk's first sector was blank). Loading NetBSD stops it partway.

## Licensing notes

Linux `arch/padre` is GPL. Code in the NetBSD tree is written from hardware facts, not
copied. The firmware in `lpram.c` ships in a GPL distribution, but stays a separate file
until its redistribution terms are checked. Infrant's modules are proprietary, so
analysis results are recorded as specifications and no code is derived from them.
