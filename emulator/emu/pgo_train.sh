#!/bin/sh
# Training run for `make pgo`: boots the firmware, opens the sequencer grid and records pad hits, so the profile covers the
# DSP-heavy mixing code that the live window struggles with, not just boot. Usage: pgo_train.sh <pgo dir> <firmware>
# Needs ../card/test_card.img for the kit-loading prelude (the card images are not in the repository); without it only boot is trained.
DIR=$1; FW=$2; HERE=$(cd "$(dirname "$0")" && pwd); CARD_IMG=$HERE/../card/test_card.img
cd "$DIR" || exit 1
HIT=""; i=0
while [ $i -lt 40 ]; do HIT="${HIT}padhit $((1 + i % 8)) 100;wait 6000000;"; i=$((i + 1)); done
MAIN="tap 0 2;wait 40000000;wheel 1 1;wait 30000000;tap 3 2;wait 20000000;tap 3 2;wait 20000000;tap 3 2;wait 20000000;tap 4 3;wait 20000000;wheel 1 1;wait 30000000;wheel -1 3;wait 30000000;wheel 1 2;wait 30000000;tap 3 3;wait 20000000;tap 3 3;wait 20000000;tap 3 3;wait 20000000;tap 2 3;wait 20000000;"
GRID="tap 0 3;wait 30000000;padhit 15 100;wait 80000000;wait 100000000;"
REC="tap 1 0;wait 10000000;tap 4 0;wait 10000000;${HIT}wait 200000000;"
if [ -f "$CARD_IMG" ]; then
  PRELUDE="tap 0 3;wait 20000000;padhit 2 100;wait 30000000;tap 2 8;wait 30000000;tap 3 8;wait 1600000000;tap 0 2;wait 30000000;tap 0 3;wait 20000000;padhit 7 100;wait 30000000;tap 4 4;wait 20000000"
  SIOF_MODEL=1 SODIMM_MB=64 SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy CARD="$CARD_IMG" ./train "$FW" --exp train_out 300000000 "PRELUDE=$PRELUDE" "a=${MAIN}${GRID}${REC}" > /dev/null 2>&1
else
  ./train "$FW" --exp train_out 300000000 "w=wheel 1 4;tap 3 3;wait 20000000;tap 0 3;wait 20000000;padhit 1 100;wait 60000000" > /dev/null 2>&1
fi
true
