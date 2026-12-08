#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
// Host profiler for the interpreter itself (Linux x86-64 only): SIGPROF samples the host instruction pointer; the "hprof" verb prints the busiest
// addresses (resolve them with addr2line on a -no-pie build). Elsewhere the verb only prints a note.
#if defined(__linux__) && defined(__x86_64__)
#include <signal.h>
#include <sys/time.h>
#include <ucontext.h>
static uintptr_t hp_buf[400000]; static volatile int hp_n, hp_on;
static void hp_handler(int sig, siginfo_t *si, void *ctx) { (void)sig; (void)si; if (hp_n < 400000) hp_buf[hp_n++] = (uintptr_t)((ucontext_t *)ctx)->uc_mcontext.gregs[REG_RIP]; }
static int hp_cmp(const void *a, const void *b) { uintptr_t x = *(const uintptr_t *)a, y = *(const uintptr_t *)b; return x < y ? -1 : x > y; }
static void hp_start(void) { struct sigaction sa; memset(&sa, 0, sizeof sa); sa.sa_sigaction = hp_handler; sa.sa_flags = SA_SIGINFO | SA_RESTART; sigaction(SIGPROF, &sa, 0); struct itimerval it = { { 0, 1000 }, { 0, 1000 } }; setitimer(ITIMER_PROF, &it, 0); hp_on = 1; }
static void hp_report(void) {
    int n = hp_n; qsort(hp_buf, (size_t)n, sizeof hp_buf[0], hp_cmp);
    for (int i = 0; i < n;) { int j = i; while (j < n && hp_buf[j] == hp_buf[i]) j++; if (j - i >= 2) printf("HPROF %lx %d\n", (unsigned long)hp_buf[i], j - i); i = j; }
    printf("HPROF total %d\n", n); hp_n = 0;
}
#else
static int hp_on;
static void hp_start(void) { printf("HPROF not supported on this platform\n"); hp_on = 1; }
static void hp_report(void) { printf("HPROF not supported on this platform\n"); }
#endif
// Scripted control of the emulator for tests and experiments.
//
// A script is a list of verbs separated by ';'. Examples:  "tap 0 3; wait 20000000; padhit 2 100; dump a"
//   press c r | release c r | tap c r           matrix key (column, row); tap = press, 6M steps, release, 10M steps
//   wait N                                       run N instructions
//   wheel d n                                    turn the DATA wheel n detents (d >= 0 clockwise), wait until the firmware has seen them
//   pad n [vel] | padup n | padhit n [vel]       pad press / release / press-wait-release
//   adc mux ch value | adcclear                  raw ADC injection
//   dump tag                                     LCD frame -> <dir>/<name>_<tag>.bin (1920 bytes) and LED table -> <dir>/<name>.txt
//   audio 0|1 | audiosave tag                    capture decoded audio, write <dir>/<name>_<tag>.wav
//   ramfull path | poke off val | flashsave path | flashstat | faults | tmu | leds
//   watchw lo len | watchr lo len | wreset | watchoff | watchpc any|min   memory watchpoints (physical addresses, hex)
//   bp slot pc | ctron | ctroff                  breakpoint / first-call trace
//   reset                                        power cycle (flash and card contents survive)
#include <time.h>
#include "board.h"
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#endif

static char g_dir[300] = ".", g_name[80] = "x";

static void path_for(char *out, size_t n, const char *tag, const char *ext) { snprintf(out, n, "%s/%s_%s.%s", g_dir, g_name, tag, ext); }
static void dump_lcd(const char *tag) {
    uint8_t fb[LCD_BYTES]; lcd_render(fb);
    char p[400]; path_for(p, sizeof p, tag, "bin");
    FILE *f = fopen(p, "wb"); if (f) { fwrite(fb, 1, LCD_BYTES, f); fclose(f); }
    snprintf(p, sizeof p, "%s/%s.txt", g_dir, g_name);
    f = fopen(p, "a");
    if (f) {
        fprintf(f, "%s led", tag); for (int c = 0; c < 5; c++) fprintf(f, " %02x", ram[0x1c005c + c]);
        fprintf(f, " | ringidx %u ring", bus_peek32(0x881c003c)); for (int k = 0; k < 64; k += 4) { uint32_t w = bus_peek32(0x8820f4f4 + k); for (int j = 0; j < 4; j++) fprintf(f, " %02x", (w >> (8 * j)) & 0xFF); }
        fprintf(f, "\n"); fclose(f);
    }
}
static void wait_wheel(void) { uint64_t limit = cpu.cycles + 400000000ull; while (wheel_pending() && cpu.cycles < limit) if (board_run(100000)) return; board_run(4000000); }

void script_run(const char *text, const char *outdir, const char *name) {
    if (outdir) snprintf(g_dir, sizeof g_dir, "%s", outdir);
    if (name) snprintf(g_name, sizeof g_name, "%s", name);
    char buf[8192]; snprintf(buf, sizeof buf, "%s", text); char *save = 0;
    for (char *tok = strtok_r(buf, ";", &save); tok; tok = strtok_r(0, ";", &save)) {
        char cmd[16]; int a = 0, b = 0; unsigned long long n = 0;
        if (sscanf(tok, " %15s %d %d", cmd, &a, &b) < 1) continue;
        if (!strcmp(cmd, "press")) panel_press(a, b, 1);
        else if (!strcmp(cmd, "release")) panel_press(a, b, 0);
        else if (!strcmp(cmd, "tap")) { panel_press(a, b, 1); board_run(6000000); panel_press(a, b, 0); board_run(10000000); }
        else if (!strcmp(cmd, "stamp")) {       // speed marker: host seconds and emulated instructions since the previous stamp -> M instr/s (the live window needs 66)
            static struct timespec t0; static uint64_t c0; struct timespec t1; clock_gettime(CLOCK_MONOTONIC, &t1);
            if (c0) { double dt = (double)(t1.tv_sec - t0.tv_sec) + (double)(t1.tv_nsec - t0.tv_nsec) * 1e-9; printf("STAMP %s: %.1f M instr in %.2f s = %.1f M instr/s\n", tok + 6, (double)(cpu.cycles - c0) / 1e6, dt, (double)(cpu.cycles - c0) / 1e6 / dt); }
            t0 = t1; c0 = cpu.cycles ? cpu.cycles : 1;
        }
        else if (!strcmp(cmd, "mix")) {          // instruction mix over the next a million instructions: opcode classes and the busiest 256-byte code blocks
            enum { NB = 65536 }; static uint32_t blk_pc[NB]; static uint32_t blk_n[NB]; int nb = 0; uint64_t cls[16] = {0}, tot = 0, dsp = 0, mem = 0; memset(blk_n, 0, sizeof blk_n);
            for (long k = 0; k < (long)a * 1000000; k++) {
                uint32_t pc = cpu.pc; sh3_step(&cpu); if (cpu.illegal) break; if (k % 64 == 0) soc_service();
                uint16_t op = (uint16_t)cpu.last_op; cls[op >> 12]++; tot++; if ((op >> 12) == 0xF) dsp++;
                uint32_t b = pc >> 1; int i; for (i = 0; i < nb; i++) if (blk_pc[i] == b) break; if (i == nb && nb < NB) { blk_pc[nb] = b; i = nb++; } if (i < nb) blk_n[i]++;
            }
            (void)mem; printf("MIX %s: %llu instr, DSP(0xF...) %.1f%%, classes:", tok + 4, (unsigned long long)tot, 100.0 * (double)dsp / (double)tot);
            for (int i = 0; i < 16; i++) printf(" %x:%.1f%%", i, 100.0 * (double)cls[i] / (double)tot); printf("\n");
            for (int r = 0; r < 40; r++) { int bi = -1; uint32_t bn = 0; for (int i = 0; i < nb; i++) if (blk_n[i] > bn) { bn = blk_n[i]; bi = i; } if (bi < 0) break; { uint32_t w = bus_peek32(blk_pc[bi] << 1); uint32_t op = (blk_pc[bi] & 1) ? (w >> 16) : (w & 0xFFFF); printf("MIX   %08x %04x %.2f%%\n", blk_pc[bi] << 1, (blk_pc[bi] << 1) & 2 ? w >> 16 : w & 0xFFFF, 100.0 * bn / (double)tot); (void)op; } blk_n[bi] = 0; }
        }
        else if (!strcmp(cmd, "hprof")) { if (!hp_on) hp_start(); else hp_report(); }
        else if (!strcmp(cmd, "wait")) { sscanf(tok, " %*s %llu", &n); board_run(n); }
        else if (!strcmp(cmd, "wheel")) { wheel_turn(a >= 0 ? (b ? b : 1) : -(b ? b : 1)); wait_wheel(); }
        else if (!strcmp(cmd, "pad")) pad_down(a, b ? b : 100);
        else if (!strcmp(cmd, "dsptrace")) { extern int dsp_trace_n; extern uint32_t dsp_trace_lo, dsp_trace_hi; dsp_trace_n = (int)(a ? a : 200); dsp_trace_lo = 0xA5000000u; dsp_trace_hi = 0xA5020000u; if (b == 1 || b == 2) { extern int setrc_log; setrc_log = b; dsp_trace_n = 0; } }
        else if (!strcmp(cmd, "memdump")) { unsigned long long ad = 0, ln = 0; sscanf(tok, " %*s %llx %llu", &ad, &ln); char p[400]; path_for(p, sizeof p, "mem", "bin"); FILE *mf = fopen(p, "wb"); if (mf) { for (unsigned long long k = 0; k < ln; k += 4) { uint32_t w = bus_peek32((uint32_t)(ad + k)); fwrite(&w, 4, 1, mf); } fclose(mf); } }
        else if (!strcmp(cmd, "audiocount")) { static uint32_t last; audio_live_enable(1); uint32_t tot = audio_live_total(); printf("AUDIOCOUNT +%u\n", tot - last); last = tot; }
        else if (!strcmp(cmd, "qlink")) { if (a >= 0 && a < 4) qlink_adc[a] = (uint16_t)(b & 1023); }
        else if (!strcmp(cmd, "cardsave")) { char p[400] = ""; sscanf(tok, " %*s %399s", p); if (card_save(p) == 0) printf("card saved to %s\n", p); else printf("card save failed\n"); }
        else if (!strcmp(cmd, "dsphist")) { extern uint64_t dsp_hist[256]; printf("DSPHIST"); for (int i = 0; i < 256; i++) if (dsp_hist[i]) printf(" %02x:%llu", i, (unsigned long long)dsp_hist[i]); printf("\n"); memset(dsp_hist, 0, sizeof(uint64_t) * 256); }
        else if (!strcmp(cmd, "padup")) pad_up(a);
        else if (!strcmp(cmd, "padhit")) { pad_down(a, b ? b : 100); board_run(4000000); pad_up(a); board_run(6000000); }
        else if (!strcmp(cmd, "adc")) { int ch = 0, val = 0; sscanf(tok, " %*s %d %d %d", &a, &ch, &val); adc10[a & 3][ch & 3] = (uint16_t)(val << 2); }
        else if (!strcmp(cmd, "adcclear")) memset(adc10, 0, sizeof adc10);
        else if (!strcmp(cmd, "dump")) { char tag[32] = "x"; sscanf(tok, " %*s %31s", tag); dump_lcd(tag); }
        else if (!strcmp(cmd, "audio")) audio_capture(a);
        else if (!strcmp(cmd, "audiosave")) { char tag[80] = "x", p[400]; sscanf(tok, " %*s %79s", tag); path_for(p, sizeof p, tag, "wav"); audio_save_wav(p); }
        else if (!strcmp(cmd, "ramfull")) { char nm[300]; if (sscanf(tok, " %*s %299s", nm) == 1) { FILE *f = fopen(nm, "wb"); if (f) { fwrite(ram, 1, 0x4000000, f); fclose(f); } } }
        else if (!strcmp(cmd, "poke")) { unsigned long off = 0, val = 0; sscanf(tok, " %*s %lx %lx", &off, &val); if (off + 4 <= RAM_WINDOW) memcpy(ram + off, &val, 4); }
        else if (!strcmp(cmd, "flashsave")) { char nm[300]; if (sscanf(tok, " %*s %299s", nm) == 1 && flash_save(nm) == 0) { printf("FLASH saved %s\n", nm); fflush(stdout); } }
        else if (!strcmp(cmd, "flashstat")) { printf("FLASH programs=%llu sector erases=%llu\n", (unsigned long long)flash_programs, (unsigned long long)flash_erases); fflush(stdout); }
        else if (!strcmp(cmd, "faults")) fault_summary();
        else if (!strcmp(cmd, "leds")) { printf("LED table:"); for (int c = 0; c < 5; c++) printf(" %02x", ram[0x1c005c + c]); printf("\n"); fflush(stdout); }
        else if (!strcmp(cmd, "reset")) { board_reset(); }
        else if (!strcmp(cmd, "watchw") || !strcmp(cmd, "watchr")) { unsigned long lo = 0, len = 1; sscanf(tok, " %*s %lx %lx", &lo, &len); if (cmd[5] == 'w') dbg_watch_write((uint32_t)lo, (uint32_t)len); else dbg_watch_read((uint32_t)lo, (uint32_t)len); }
        else if (!strcmp(cmd, "watchoff")) dbg_watch_clear();
        else if (!strcmp(cmd, "wreset")) dbg_watch_reset_budget();
        else if (!strcmp(cmd, "itrace")) { unsigned long lo = 0, hi = 0; int n = 0; sscanf(tok, " %*s %lx %lx %d", &lo, &hi, &n); dbg_itrace((uint32_t)lo, (uint32_t)hi, n); }
        else if (!strcmp(cmd, "pc")) { printf("PC %08x SR %08x PR %08x\n", cpu.pc, cpu.sr, cpu.pr); fflush(stdout); }
        else if (!strcmp(cmd, "watchpc")) { char w[8] = ""; sscanf(tok, " %*s %7s", w); dbg_watch_any_pc(!strcmp(w, "any")); }
        else if (!strcmp(cmd, "bp")) { unsigned long pc = 0; sscanf(tok, " %*s %d %lx", &a, &pc); dbg_set_breakpoint((uint32_t)pc, a); }
        else if (!strcmp(cmd, "ctron")) dbg_call_trace(1);
        else if (!strcmp(cmd, "ctroff")) dbg_call_trace(0);
        else fprintf(stderr, "script: unknown verb '%s'\n", cmd);
        fflush(stdout);
    }
}

#ifndef _WIN32
// --exp <dir> <boot_steps> name=script ... : fork per experiment from the booted state. PRELUDE=... runs in the parent first.
int script_experiments(const char *outdir, uint64_t boot_steps, int n, char **specs) {
    mkdir(outdir, 0755); snprintf(g_dir, sizeof g_dir, "%s", outdir);
    board_run(boot_steps);
    for (int i = 0; i < n; i++) {
        if (!strncmp(specs[i], "PRELUDE=", 8)) { script_run(specs[i] + 8, outdir, "prelude"); fflush(stdout); continue; }
        fflush(stdout); pid_t pid = fork();
        if (pid == 0) {
            char *eq = strchr(specs[i], '='); if (!eq) _exit(1);
            *eq = 0; script_run(eq + 1, outdir, specs[i]); fflush(stdout); _exit(0);
        }
        int st; waitpid(pid, &st, 0);
    }
    return 0;
}

// press every matrix cell on a snapshot (fork) of the booted firmware and record the LCD
int script_sweep(const char *outdir, uint64_t boot_steps) {
    mkdir(outdir, 0755);
    board_run(boot_steps);
    if (getenv("PRELUDE")) { script_run(getenv("PRELUDE"), outdir, "prelude"); board_run(6000000); }
    snprintf(g_dir, sizeof g_dir, "%s", outdir);
    for (int c = 0; c < 5; c++) for (int r = 0; r < 11; r++) {
        fflush(stdout); pid_t pid = fork();
        if (pid == 0) {
            char nm[40], tag[16]; snprintf(nm, sizeof nm, "cell_%d_%d", c, r);
            panel_press(c, r, 1); board_run(8000000); snprintf(tag, sizeof tag, "press"); script_run("dump press", outdir, nm);
            panel_press(c, r, 0); board_run(16000000); script_run("dump release", outdir, nm);
            fflush(stdout); _exit(0);
        }
        int st; waitpid(pid, &st, 0);
    }
    return 0;
}
#else
int script_experiments(const char *outdir, uint64_t boot_steps, int n, char **specs) { (void)outdir; (void)boot_steps; (void)n; (void)specs; fprintf(stderr, "--exp needs fork(): not available on Windows\n"); return 1; }
int script_sweep(const char *outdir, uint64_t boot_steps) { (void)outdir; (void)boot_steps; fprintf(stderr, "--sweep needs fork(): not available on Windows\n"); return 1; }
#endif
