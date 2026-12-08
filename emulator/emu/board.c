// Board: memory map, bus dispatch, reset and the main run loop.
#include "board.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

SH3 cpu;
int is_mpc1000;
uint8_t *ram;
uint8_t xy_mem[XY_SIZE] __attribute__((aligned(8)));
uint32_t ram_installed = 0x01000000;       // 16 MB stock; a SODIMM replaces this value

static uint8_t fpga_regs[0x1000];          // FPGA register window (plain read/write storage)
static uint64_t fpga_cfg_bytes;            // bytes written to the FPGA configuration port
static uint8_t fpga_status_toggle;
static int halted;

uint64_t board_fpga_cfg_bytes(void) { return fpga_cfg_bytes; }

// ---- direct memory windows for the CPU core: RAM, flash (read mode only) and X/Y memory ----
void board_update_windows(void) {
    int observe = dbg_active();
    sh3_set_window(&cpu, 0, RAM_BASE, RAM_WINDOW, observe ? 0 : ram, 1);
    sh3_set_window(&cpu, 1, 0, FLASH_SIZE, (observe || !flash_in_read_mode() || !flash_data) ? 0 : flash_data, 0);
    sh3_set_window(&cpu, 2, XY_BASE, XY_SIZE, observe ? 0 : xy_mem, 1);
}

void board_init(void) {
    if (!ram) ram = calloc(1, RAM_WINDOW);
    cpu.bus = (Bus){ bus_read, bus_write, 0 };
    board_reset();
}

void board_reset(void) {
    memset(ram, 0, RAM_WINDOW); memset(xy_mem, 0, sizeof xy_mem); memset(fpga_regs, 0, sizeof fpga_regs);
    fpga_cfg_bytes = 0; fpga_status_toggle = 0; halted = 0;
    Bus bus = cpu.bus; sh3_reset(&cpu); cpu.bus = bus;
    soc_reset(); lcd_reset(); ata_reset(); audio_reset(); panel_reset(); fault_reset(); flash_reset_state();
    if (spd_present) spd_line_update();
    board_update_windows();
}

// ---- bus ----
// The MPC1000 firmware accesses its NOR at CS0 and through the +16 MiB alias.
static uint32_t flash_address(uint32_t physical) {
    if (is_mpc1000 && physical - 0x01000000u < FLASH_SIZE)
        return physical - 0x01000000u;
    return physical;
}

static uint32_t load(const uint8_t *p, int size) { uint32_t v = 0; memcpy(&v, p, (size_t)size); return v; }

uint32_t bus_read(void *ctx, uint32_t addr, int size) {
    (void)ctx;
    if (size > 1 && (addr & (uint32_t)(size - 1))) fault_bus(2, addr, size, 0);
    uint32_t a = sh3_phys(addr), v = 0;
    if (flash_address(a) < FLASH_SIZE) v = flash_read(flash_address(a), size);
    else if (a - RAM_BASE < RAM_WINDOW) v = load(ram + (a - RAM_BASE), size);
    else if (a - SOC_BASE < SOC_SIZE) v = soc_read(a, size);
    else if (a - XY_BASE < XY_SIZE) v = load(xy_mem + (a - XY_BASE), size);
    else if (addr >= P4_REGS) v = p4_read(addr, size);
    else if (is_mpc1000 && (a - 0x1B000000u < 0x40 || a - 0x1B800000u < 0x40)) v = 0; // no optional HDD
    else if (a - ATA_BASE < 0x40) v = ata_read(a - ATA_BASE, size);
    else if (a - ATA_CTRL < 0x40) v = (a & 0x3C) == 0x18 ? ata_alt_status() : 0;
    else if (a == LCD_BASE + 4) v = lcd_status_read();
    else if (a == LCD_BASE) v = lcd_data_read();
    else if (a == FPGA_STATUS) { fpga_status_toggle ^= 0x10; v = fpga_status_toggle; }       // handshake/sync bit 4 toggles on every read
    else if (a - FPGA_REGS < sizeof fpga_regs) v = load(fpga_regs + (a - FPGA_REGS), size);
    else { fault_bus(0, addr, size, 0); return 0; }
    if (dbg_active()) dbg_on_read(a, v, size);
    return v;
}

void bus_write(void *ctx, uint32_t addr, uint32_t val, int size) {
    (void)ctx;
    if (size > 1 && (addr & (uint32_t)(size - 1))) fault_bus(3, addr, size, val);
    uint32_t a = sh3_phys(addr);
    if (dbg_active()) dbg_on_write(a, val, size);
    if (flash_address(a) < FLASH_SIZE) { flash_write(flash_address(a), val, size); return; }
    if (a - RAM_BASE < RAM_WINDOW) { memcpy(ram + (a - RAM_BASE), &val, (size_t)size); return; }
    if (a - SOC_BASE < SOC_SIZE) { soc_write(a, val, size); return; }
    if (a - XY_BASE < XY_SIZE) { memcpy(xy_mem + (a - XY_BASE), &val, (size_t)size); return; }
    // These standby writes select the SDRAM mode registers on the two chip selects.
    if (is_mpc1000 && size == 1 && (addr == 0xFFFFD880u || addr == 0xFFFFE880u)) return;
    if (addr >= P4_REGS) { p4_write(addr, val, size); return; }
    if (a == FPGA_CFG) { fpga_cfg_bytes++; return; }
    if (a - FPGA_REGS < sizeof fpga_regs) { memcpy(fpga_regs + (a - FPGA_REGS), &val, (size_t)size); return; }
    if (is_mpc1000 && (a - 0x1B000000u < 0x40 || a - 0x1B800000u < 0x40)) return; // no optional HDD
    if (a - ATA_BASE < 0x40) { ata_write(a - ATA_BASE, val, size); return; }
    if (a - ATA_CTRL < 0x40) { if ((a & 0x3C) == 0x18) ata_control_write(val); return; }
    if (a == LCD_BASE) { lcd_data_write((uint8_t)val); return; }
    if (a == LCD_BASE + 4) { lcd_cmd_write((uint8_t)val); return; }
    fault_bus(1, addr, size, val);
}

uint32_t bus_peek32(uint32_t addr) {       // side-effect free: RAM and flash only
    uint32_t a = sh3_phys(addr & ~3u);
    if (a < FLASH_SIZE && flash_data) return load(flash_data + a, 4);
    if (a - RAM_BASE < RAM_WINDOW) return load(ram + (a - RAM_BASE), 4);
    if (a - XY_BASE < XY_SIZE) return load(xy_mem + (a - XY_BASE), 4);
    return 0;
}


// ---- execution trace (engine verification) ----
// TRACE_HASH=file writes a chained hash of the complete CPU state after every batch, with a line every TRACE_EVERY batches (default 2048): "cycles hash". The emulator is deterministic, so two
// execution engines must produce identical files; the first differing line brackets where they diverge (rerun with TRACE_EVERY=1 and a smaller TRACE_FROM to pin it down).
// TRACE_RAM=1 also folds 4 MB of low RAM and the X/Y memory into every logged line.
static FILE *trace_f; static uint64_t trace_h = 0xcbf29ce484222325ull, trace_every = 2048, trace_n, trace_from; static int trace_ram, trace_init;
static inline void trace_mix(uint64_t v) { trace_h = (trace_h ^ v) * 0x100000001b3ull; trace_h ^= trace_h >> 29; }
static void trace_batch(void) {
    if (!trace_init) { trace_init = 1; const char *p = getenv("TRACE_HASH"); if (p) { trace_f = fopen(p, "w"); if (trace_f) setvbuf(trace_f, 0, _IOLBF, 0); } if (getenv("TRACE_EVERY")) trace_every = strtoull(getenv("TRACE_EVERY"), 0, 0); if (getenv("TRACE_FROM")) trace_from = strtoull(getenv("TRACE_FROM"), 0, 0); trace_ram = getenv("TRACE_RAM") != 0; }
    if (!trace_f) return;
    for (int i = 0; i < 16; i++) trace_mix(cpu.r[i]); for (int i = 0; i < 8; i++) trace_mix(cpu.bank[i]);
    trace_mix(cpu.pc); trace_mix(cpu.pr); trace_mix(cpu.gbr); trace_mix(cpu.vbr); trace_mix(cpu.mach); trace_mix(cpu.macl); trace_mix(cpu.sr); trace_mix(cpu.ssr); trace_mix(cpu.spc);
    trace_mix(cpu.a0); trace_mix(cpu.a1); trace_mix(cpu.x0); trace_mix(cpu.x1); trace_mix(cpu.y0); trace_mix(cpu.y1); trace_mix(cpu.m0); trace_mix(cpu.m1);
    trace_mix(cpu.dsr); trace_mix(cpu.mod); trace_mix(cpu.rs); trace_mix(cpu.re); trace_mix(((uint64_t)cpu.a0g << 8) | cpu.a1g); trace_mix((uint64_t)cpu.loop_pending << 32 | cpu.loop_target);
    trace_mix(cpu.cycles); trace_mix((uint64_t)cpu.sleeping << 1 | (uint64_t)cpu.illegal);
    if (++trace_n % trace_every == 0 && cpu.cycles >= trace_from) {
        if (trace_ram) { uint64_t x = 0; const uint64_t *w = (const uint64_t *)ram; for (size_t i = 0; i < (4u << 20) / 8; i++) x = (x ^ w[i]) * 0x9E3779B97F4A7C15ull + (x >> 31); const uint64_t *q = (const uint64_t *)xy_mem; for (size_t i = 0; i < XY_SIZE / 8; i++) x = (x ^ q[i]) * 0x9E3779B97F4A7C15ull + (x >> 31); trace_mix(x); }
        fprintf(trace_f, "%llu %016llx\n", (unsigned long long)cpu.cycles, (unsigned long long)trace_h);
    }
}

// ---- run loop ----
// Peripherals and interrupts are serviced every BATCH instructions. Returns 1 if emulation stopped on a fatal fault; once
// halted the machine stays halted until board_reset().
int board_run(uint64_t n) {
    if (halted) return 1;
    uint64_t end = cpu.cycles + n;
    int hooks = dbg_stepping();
    while (cpu.cycles < end) {
        if (hooks) {
            for (int k = 0; k < BATCH; k++) {
                uint32_t pc = cpu.pc;
                pc_ring[pc_ring_i++ & 63] = pc;
                dbg_on_step(pc);
                sh3_step(&cpu);
                if (cpu.illegal) break;
            }
        } else sh3_run(&cpu, soc_irq_blocked ? 4 : BATCH, pc_ring, &pc_ring_i);
        if (trace_f || !trace_init) trace_batch();
        if (cpu.illegal) { report_illegal(cpu.fault_pc ? cpu.fault_pc : cpu.pc); halted = 1; return 1; }
        fault_check();
        if (fault_fatal) { fault_report(fault_fatal - 1, cpu.pc); halted = 1; return 1; }
        soc_service();
    }
    return 0;
}
int board_halted(void) { return halted; }
