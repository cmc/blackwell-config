#!/usr/bin/env bash
# Stability settings for a multi-GPU NVIDIA Blackwell workstation on Ubuntu.
# Written for an ASUS Pro WS WRX90E-SAGE SE with RTX PRO 6000 Blackwell cards
# that were dropping off the PCIe bus (Xid 79). README.md explains each setting.
#
# Usage: sudo ./blackwell-config.sh <install|runtime|all|status>
#
#   install  Settings that survive a reboot: kernel parameters, the NVIDIA
#            driver option, and persistence mode. Kernel parameters need a
#            reboot to take effect.
#   runtime  Settings that last until the next reboot: GPU power limit, GPU
#            clock lock, deep CPU idle states, and a PCIe link speed cap.
#   all      install, then runtime.
#   status   Print the current state of every setting. Changes nothing.

set -euo pipefail

# Kernel parameters added to GRUB_CMDLINE_LINUX_DEFAULT.
KERNEL_PARAMS=${KERNEL_PARAMS:-"pcie_aspm=off pcie_port_pm=off"}

# GPU power limit in watts, applied to every GPU. Empty skips it.
POWER_LIMIT_W=${POWER_LIMIT_W-250}

# GPU clock lock in MHz, applied to every GPU. An empty maximum skips it.
CLOCK_MIN_MHZ=${CLOCK_MIN_MHZ-300}
CLOCK_MAX_MHZ=${CLOCK_MAX_MHZ-2000}

# CPU idle states with an exit latency above this many microseconds are
# disabled. 1 keeps C1 and disables C2 on this board. Empty skips it.
CSTATE_MAX_LATENCY_US=${CSTATE_MAX_LATENCY_US-1}

# PCIe generation to cap GPU links at, and the root ports to cap. "auto" caps
# every root port with an NVIDIA GPU below it, "none" skips the cap. The
# default is the two ports that dropped GPUs on the WRX90E-SAGE SE.
LINK_CAP_GEN=${LINK_CAP_GEN-4}
LINK_CAP_PORTS=${LINK_CAP_PORTS-"0000:20:01.1 0000:10:01.1"}

GRUB_FILE=/etc/default/grub
MODPROBE_FILE=/etc/modprobe.d/blackwell-config.conf
PERSISTENCED_DROPIN=/etc/systemd/system/nvidia-persistenced.service.d/10-persistence-mode.conf

log() { printf '[blackwell-config] %s\n' "$*"; }
die() { printf '[blackwell-config] ERROR: %s\n' "$*" >&2; exit 1; }

need_root() { [[ $EUID -eq 0 ]] || die "run this with sudo"; }

# PCI addresses of every NVIDIA GPU (display class, vendor 10de).
gpu_addresses() {
  local dev
  for dev in /sys/bus/pci/devices/*; do
    [[ $(cat "$dev/vendor") == 0x10de && $(cat "$dev/class") == 0x03* ]] && basename "$dev"
  done
  return 0
}

# PCI address of the port directly above a device.
parent_port() { basename "$(dirname "$(readlink -f "/sys/bus/pci/devices/$1")")"; }

# "32.0 GT/s PCIe" -> 5
speed_to_gen() {
  case "$1" in
    2.5*) echo 1 ;; 5.0*) echo 2 ;; 8.0*) echo 3 ;;
    16.0*) echo 4 ;; 32.0*) echo 5 ;; 64.0*) echo 6 ;; *) echo 0 ;;
  esac
}

install_kernel_params() {
  [[ -f $GRUB_FILE ]] || die "$GRUB_FILE not found"
  grep -q '^GRUB_CMDLINE_LINUX_DEFAULT="' "$GRUB_FILE" \
    || die "no GRUB_CMDLINE_LINUX_DEFAULT=\"...\" line in $GRUB_FILE"
  local current updated param
  current=$(sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"$/\1/p' "$GRUB_FILE" | head -n 1)
  updated=$current
  for param in $KERNEL_PARAMS; do
    [[ " $updated " == *" $param "* ]] || updated="${updated:+$updated }$param"
  done
  if [[ $updated == "$current" ]]; then
    log "kernel parameters already in $GRUB_FILE: $current"
  else
    [[ -f $GRUB_FILE.blackwell-config.bak ]] || cp -p "$GRUB_FILE" "$GRUB_FILE.blackwell-config.bak"
    sed -i "0,/^GRUB_CMDLINE_LINUX_DEFAULT=\".*\"$/s||GRUB_CMDLINE_LINUX_DEFAULT=\"$updated\"|" "$GRUB_FILE"
    log "set GRUB_CMDLINE_LINUX_DEFAULT=\"$updated\" (backup: $GRUB_FILE.blackwell-config.bak)"
    log "running update-grub"
    update-grub
  fi
  for param in $KERNEL_PARAMS; do
    if ! grep -qw -- "$param" /proc/cmdline; then
      log "REBOOT NEEDED: $param is not on the running kernel command line yet"
    fi
  done
}

# NVreg_DynamicPowerManagement=0x00 stops the driver from powering GPUs down
# at runtime.
install_driver_options() {
  if grep -rqsE '^\s*options\s+nvidia\s+.*NVreg_DynamicPowerManagement=0x00' /etc/modprobe.d/; then
    log "NVreg_DynamicPowerManagement=0x00 already set in /etc/modprobe.d"
    return
  fi
  printf '%s\n' \
    '# Written by blackwell-config.sh. Keeps the NVIDIA driver from powering GPUs down at runtime.' \
    'options nvidia NVreg_DynamicPowerManagement=0x00' > "$MODPROBE_FILE"
  log "wrote $MODPROBE_FILE"
  log "running update-initramfs -u so the option applies at early boot (can take a few minutes)"
  update-initramfs -u
  log "REBOOT NEEDED: the driver reads this option when it loads"
}

# Ubuntu starts nvidia-persistenced with --no-persistence-mode. The drop-in
# reuses the packaged command line with that flag replaced.
install_persistence_mode() {
  local packaged wanted
  packaged=$(systemctl cat nvidia-persistenced.service 2>/dev/null \
    | sed -n 's/^ExecStart=\(.*nvidia-persistenced.*\)$/\1/p' | head -n 1)
  if [[ -z $packaged ]]; then
    log "nvidia-persistenced.service not found; setting persistence mode for this boot only"
    nvidia-smi -pm 1
    return
  fi
  wanted=${packaged//--no-persistence-mode/}
  [[ " $wanted " == *" --persistence-mode "* ]] || wanted="$wanted --persistence-mode"
  wanted=$(tr -s ' ' <<<"$wanted")
  if grep -qsxF "ExecStart=$wanted" "$PERSISTENCED_DROPIN"; then
    log "persistence mode drop-in already in place: $PERSISTENCED_DROPIN"
  else
    mkdir -p "$(dirname "$PERSISTENCED_DROPIN")"
    printf '%s\n' \
      '# Written by blackwell-config.sh. Turns GPU persistence mode on at every boot.' \
      '[Service]' 'ExecStart=' "ExecStart=$wanted" > "$PERSISTENCED_DROPIN"
    log "wrote $PERSISTENCED_DROPIN"
    systemctl daemon-reload
    systemctl restart nvidia-persistenced.service
  fi
  nvidia-smi -pm 1 >/dev/null
  log "persistence mode: $(nvidia-smi --query-gpu=persistence_mode --format=csv,noheader | sort | uniq -c | xargs)"
}

runtime_power_and_clock() {
  if [[ -n $POWER_LIMIT_W ]]; then
    log "setting GPU power limit to $POWER_LIMIT_W W"
    nvidia-smi -pl "$POWER_LIMIT_W" | sed 's/^/    /'
  fi
  if [[ -n $CLOCK_MAX_MHZ ]]; then
    log "locking GPU clocks to $CLOCK_MIN_MHZ-$CLOCK_MAX_MHZ MHz"
    nvidia-smi -lgc "$CLOCK_MIN_MHZ,$CLOCK_MAX_MHZ" | sed 's/^/    /'
  fi
}

runtime_cstates() {
  [[ -n $CSTATE_MAX_LATENCY_US ]] || return 0
  local state changed=0
  for state in /sys/devices/system/cpu/cpu[0-9]*/cpuidle/state*; do
    [[ -e $state/latency ]] || continue
    if (( $(cat "$state/latency") > CSTATE_MAX_LATENCY_US )) && [[ $(cat "$state/disable") == 0 ]]; then
      echo 1 > "$state/disable"
      changed=$((changed + 1))
    fi
  done
  log "disabled $changed CPU idle state entries with exit latency above $CSTATE_MAX_LATENCY_US us"
}

# The kernel exposes one cooling device per PCIe port. Raising its state by
# one lowers the port's link speed by one generation.
runtime_link_cap() {
  [[ -n $LINK_CAP_GEN && $LINK_CAP_PORTS != none ]] || return 0
  local ports=$LINK_CAP_PORTS gpu port type_file dir max_gen state child
  if [[ $ports == auto ]]; then
    ports=$(for gpu in $(gpu_addresses); do parent_port "$gpu"; done | sort -u | xargs)
  fi
  for port in $ports; do
    if [[ ! -e /sys/bus/pci/devices/$port ]]; then
      log "port $port does not exist on this machine, skipped"
      continue
    fi
    type_file=$(grep -l "^PCIe_Port_Link_Speed_$port\$" /sys/class/thermal/cooling_device*/type 2>/dev/null | head -n 1 || true)
    if [[ -z $type_file ]]; then
      log "port $port has no kernel link speed control, skipped (set the slot to Gen$LINK_CAP_GEN in the BIOS instead)"
      continue
    fi
    dir=$(dirname "$type_file")
    max_gen=$(speed_to_gen "$(cat "/sys/bus/pci/devices/$port/max_link_speed")")
    state=$((max_gen - LINK_CAP_GEN))
    if (( state <= 0 )); then
      log "port $port supports at most Gen$max_gen, no cap needed"
      continue
    fi
    (( state <= $(cat "$dir/max_state") )) || die "port $port cannot go as low as Gen$LINK_CAP_GEN"
    if [[ $(cat "$dir/cur_state") != "$state" ]]; then
      echo "$state" > "$dir/cur_state"
      sleep 1
    fi
    for child in "/sys/bus/pci/devices/$port"/0000:*.0; do
      [[ -e $child/current_link_speed ]] || continue
      log "port $port capped at Gen$LINK_CAP_GEN: $(basename "$child") now at $(cat "$child/current_link_speed") x$(cat "$child/current_link_width")"
    done
  done
}

status() {
  local gpu port want have line
  echo "Kernel command line:"
  for want in $KERNEL_PARAMS; do
    if grep -qw -- "$want" /proc/cmdline; then have=active; else have="NOT ACTIVE"; fi
    if grep -qsE "^GRUB_CMDLINE_LINUX_DEFAULT=\".*\b$want\b" "$GRUB_FILE"; then
      line="in $GRUB_FILE"
    else
      line="not in $GRUB_FILE"
    fi
    echo "  $want: $have on the running kernel, $line"
  done
  echo "NVIDIA driver:"
  echo "  $(grep -E '^DynamicPowerManagement:' /proc/driver/nvidia/params 2>/dev/null || echo 'driver not loaded') (0 means runtime power-down is off)"
  echo "  persistence daemon: $(systemctl show nvidia-persistenced.service -p ExecStart --value 2>/dev/null | sed -n 's/.*argv\[\]=\([^;]*\);.*/\1/p')"
  echo "GPUs (index, address, persistence, power limit, clock, load):"
  nvidia-smi --query-gpu=index,pci.bus_id,persistence_mode,power.limit,clocks.sm,utilization.gpu \
    --format=csv,noheader | sed 's/^/  /'
  echo "PCIe links:"
  for gpu in $(gpu_addresses); do
    port=$(parent_port "$gpu")
    line="$gpu at $(cat "/sys/bus/pci/devices/$gpu/current_link_speed") x$(cat "/sys/bus/pci/devices/$gpu/current_link_width")"
    line+=", card supports x$(cat "/sys/bus/pci/devices/$gpu/max_link_width"), port $port supports x$(cat "/sys/bus/pci/devices/$port/max_link_width")"
    if command -v lspci >/dev/null; then
      line+=", $(lspci -vv -s "$gpu" 2>/dev/null | grep -oE 'ASPM (Disabled|L[01s ]+Enabled)' | head -n 1)"
    fi
    if (( $(cat "/sys/bus/pci/devices/$gpu/current_link_width") < $(cat "/sys/bus/pci/devices/$port/max_link_width") )) \
      && (( $(cat "/sys/bus/pci/devices/$gpu/current_link_width") < $(cat "/sys/bus/pci/devices/$gpu/max_link_width") )); then
      line+="  <-- WIDTH DOWNGRADED: reseat this card and check the slot"
    fi
    echo "  $line"
  done
  echo "CPU idle states on cpu0:"
  for want in /sys/devices/system/cpu/cpu0/cpuidle/state*; do
    echo "  $(cat "$want/name"): latency $(cat "$want/latency") us, disabled=$(cat "$want/disable")"
  done
  echo "GPU and PCIe errors since boot:"
  if line=$(journalctl -k -b 0 --no-pager -o short-iso 2>/dev/null \
      | grep -E 'NVRM: Xid|fallen off the bus|PCIe Bus Error|DPC: containment'); then
    echo "  $(wc -l <<<"$line") lines, most recent:"
    tail -n 5 <<<"$line" | cut -c1-200 | sed 's/^/  /'
  else
    echo "  none"
  fi
}

case "${1:-}" in
  install)
    need_root
    install_kernel_params
    install_driver_options
    install_persistence_mode
    ;;
  runtime)
    need_root
    runtime_power_and_clock
    runtime_cstates
    runtime_link_cap
    ;;
  all)
    need_root
    install_kernel_params
    install_driver_options
    install_persistence_mode
    runtime_power_and_clock
    runtime_cstates
    runtime_link_cap
    ;;
  status)
    need_root
    status
    ;;
  *)
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
