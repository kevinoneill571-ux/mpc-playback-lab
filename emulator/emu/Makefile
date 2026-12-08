# MPC2500 emulator build. `make` builds the windowed emulator when SDL2 is installed (otherwise the headless one);
# `make hl` always builds the headless binary used by the test suite; `make asan` builds it with sanitizers.
CC      ?= gcc
CFLAGS  ?= -O3 -g
WARN    := -Wall -Wextra -Wno-unused-parameter -Wno-misleading-indentation
SRC     := sh3.c dsp.c board.c flash.c ata.c lcd.c soc.c audio.c panel.c fault.c dbg.c fwload.c script.c cli.c app.c
SDL_CF  := $(shell sdl2-config --cflags 2>/dev/null)
SDL_LD  := $(shell sdl2-config --libs 2>/dev/null)

ifeq ($(strip $(SDL_CF)),)
all: hl
	cp mpc2500emu_hl mpc2500emu
else
all: mpc2500emu
endif

mpc2500emu: $(SRC) ui_sdl.c launcher.c board.h sh3.h cgrom.inc
	$(CC) $(CFLAGS) $(WARN) -DUSE_SDL $(SDL_CF) -o $@ $(SRC) ui_sdl.c launcher.c $(SDL_LD) -lm

hl: mpc2500emu_hl
mpc2500emu_hl: $(SRC) board.h sh3.h cgrom.inc
	$(CC) $(CFLAGS) $(WARN) -o $@ $(SRC) -lm

asan: $(SRC) board.h sh3.h cgrom.inc
	$(CC) -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer $(WARN) -o mpc2500emu_asan $(SRC) -lm

clean:
	rm -rf mpc2500emu mpc2500emu_hl mpc2500emu_asan build
# Profile-guided build (~10 % faster, recording speed 66M -> 72M instr/s): builds an instrumented headless binary, trains it by booting FIRMWARE and
# recording pad hits (pgo_train.sh; boot only when ../card/test_card.img is missing), then rebuilds both binaries with the profile. FIRMWARE=path/to/firmware (default: the first file in ../firmware).
FIRMWARE ?= $(firstword $(wildcard ../firmware/*.bin ../firmware/*.BIN ../firmware/*.osx ../firmware/*.os3))
PGO_DIR  := build/pgo
pgo:
	@test -f "$(FIRMWARE)" || { echo "pgo: firmware file not found: '$(FIRMWARE)' (the path is relative to the emu/ folder, e.g. FIRMWARE=../firmware/file.bin)"; exit 1; }
	rm -rf $(PGO_DIR) && mkdir -p $(PGO_DIR)
	for f in $(basename $(SRC)); do $(CC) -O3 -fprofile-generate -c $$f.c -o $(PGO_DIR)/$$f.o || exit 1; done
	$(CC) -fprofile-generate -o $(PGO_DIR)/train $(addprefix $(PGO_DIR)/,$(SRC:.c=.o)) -lm
	sh ./pgo_train.sh $(abspath $(PGO_DIR)) $(abspath $(FIRMWARE))
	for f in $(basename $(SRC)); do cp $(PGO_DIR)/$$f.gcda $(PGO_DIR)/u_$$f.gcda 2>/dev/null; $(CC) -O3 -fprofile-use -fprofile-correction -Wno-missing-profile -c $$f.c -o $(PGO_DIR)/u_$$f.o || exit 1; done
	$(CC) -o mpc2500emu_hl $(addprefix $(PGO_DIR)/u_,$(SRC:.c=.o)) -lm
	$(CC) -O3 -fprofile-use -fprofile-correction -Wno-missing-profile -DUSE_SDL $(SDL_CF) -c ui_sdl.c -o $(PGO_DIR)/u_ui.o
	$(CC) -O3 -DUSE_SDL $(SDL_CF) -c launcher.c -o $(PGO_DIR)/u_launcher.o
	cp $(PGO_DIR)/cli.gcda $(PGO_DIR)/u_cli_sdl.gcda; $(CC) -O3 -fprofile-use -fprofile-correction -Wno-missing-profile -Wno-coverage-mismatch -DUSE_SDL $(SDL_CF) -c cli.c -o $(PGO_DIR)/u_cli_sdl.o
	$(CC) -o mpc2500emu $(addprefix $(PGO_DIR)/u_,$(filter-out cli.o,$(SRC:.c=.o))) $(PGO_DIR)/u_cli_sdl.o $(PGO_DIR)/u_ui.o $(PGO_DIR)/u_launcher.o $(SDL_LD) -lm

.PHONY: all hl asan clean pgo
