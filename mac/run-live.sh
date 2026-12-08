#!/bin/bash
set -euo pipefail

live="$(cd "$(dirname "$0")" && pwd)"
qemu="$live/qemu/bin/qemu-system-aarch64"
transfer="$1"
serial_log="$2"
uuid="$(cat "$live/root.uuid")"
display="${MPC_DISPLAY:-cocoa}"

exec "$qemu" \
    -machine virt,highmem=on -accel hvf -cpu host -m 4096 -smp 4 \
    -device virtio-gpu-pci,edid=off,xres=1280,yres=800 \
    -device qemu-xhci,id=xhci -device usb-kbd -device usb-tablet \
    -device ich9-intel-hda -device hda-output,audiodev=desktop \
    -audiodev coreaudio,id=desktop \
    -kernel "$live/vmlinuz" -initrd "$live/initrd" \
    -drive "if=none,file=$live/rootfs.qcow2,format=qcow2,id=hd,snapshot=on" \
    -device virtio-blk-device,drive=hd \
    -drive "if=none,file=$live/data.qcow2,format=qcow2,id=data,snapshot=on" \
    -device virtio-blk-device,drive=data \
    -drive "if=none,file=$transfer,format=raw,id=transfer" \
    -device usb-storage,bus=xhci.0,drive=transfer \
    -nic none -display "$display" \
    -chardev "stdio,id=console,signal=off,logfile=$serial_log" \
    -monitor none -serial chardev:console \
    -append "root=UUID=$uuid rw rootwait console=ttyAMA0"
