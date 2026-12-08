# Show and set the XPS 13 9350's battery charge mode (Dell firmware
# charge_types, through the dell-laptop driver's sysfs files).
#
# Packaged with writeShellApplication (see xps.nix), which supplies the
# shebang and `set -euo pipefail`. A udev rule there lets the wheel group
# write the files, so no sudo is needed.
#
# Dell's start/stop thresholds only apply in Custom mode. The driver clamps
# start to 50-95 and stop to 55-100, and silently moves whichever value it is
# writing to keep them 5 apart, so writes are ordered to never trip that.

bat=/sys/class/power_supply/BAT0
min_lo=50 min_hi=95 max_lo=55 max_hi=100 gap=5

usage() {
  cat <<EOF
Usage:
  xps-battery                              show charge mode and battery health
  xps-battery max                          Standard: charge to 100% at the normal rate
  xps-battery turbo                        Fast (ExpressCharge): quicker, more heat and wear
  xps-battery adaptive                     Adaptive: firmware picks limits from your usage
  xps-battery trickle                      Trickle: slow charge, for always-plugged-in use
  xps-battery custom [--min N] [--max N]   Custom: charge when below --min, stop at --max
                                           (min $min_lo-$min_hi, max $max_lo-$max_hi, at least $gap apart;
                                           an omitted value keeps its current setting)

GNOME's "Preserve Battery Health" sets Custom through UPower, and while it is
on UPower re-applies Custom at every boot. "Maximize Charge" sets Standard.
EOF
}

die() { echo "xps-battery: $*" >&2; exit 1; }

current_mode() { sed -E 's/.*\[([^]]+)\].*/\1/' "$bat/charge_types"; }

# UPower's public flag for GNOME's Preserve Battery Health setting.
preserve_enabled() {
  busctl get-property org.freedesktop.UPower \
    /org/freedesktop/UPower/devices/battery_BAT0 \
    org.freedesktop.UPower.Device ChargeThresholdEnabled 2>/dev/null |
    grep -q true
}

show() {
  local mode status cap start stop full design cycles health temp volts amps
  mode=$(current_mode)
  status=$(<"$bat/status") cap=$(<"$bat/capacity")
  start=$(<"$bat/charge_control_start_threshold")
  stop=$(<"$bat/charge_control_end_threshold")
  full=$(<"$bat/charge_full") design=$(<"$bat/charge_full_design")
  cycles=$(<"$bat/cycle_count") health=$(<"$bat/health") temp=$(<"$bat/temp")
  volts=$(<"$bat/voltage_now") amps=$(<"$bat/current_now")

  echo "Mode:     $mode  (available: $(tr -d '[]' <"$bat/charge_types"))"
  if [[ $mode == Custom ]]; then
    echo "          charges when below $start%, stops at $stop%"
  fi
  awk -v s="$status" -v c="$cap" -v v="$volts" -v a="$amps" 'BEGIN {
    w = v * a / 1e12
    if (s == "Charging" || s == "Discharging") printf "Status:   %s, %d%% at %.1f W\n", s, c, w
    else printf "Status:   %s, %d%%\n", s, c
  }'
  awk -v f="$full" -v d="$design" -v n="$cycles" -v h="$health" -v t="$temp" 'BEGIN {
    printf "Health:   %.1f%% of design capacity, %d cycles, firmware says %s, %.1f °C\n",
      100 * f / d, n, h, t / 10
  }'

  local psy online=0
  for psy in /sys/class/power_supply/ucsi-source-psy-*; do
    [[ -e $psy/online && $(<"$psy/online") == 1 ]] || continue
    online=1
    awk -v v="$(<"$psy/voltage_now")" -v a="$(<"$psy/current_now")" 'BEGIN {
      printf "Charger:  USB-C PD, %.0f V at %.1f A (%.0f W)\n", v / 1e6, a / 1e6, v * a / 1e12
    }'
  done
  ((online)) || echo "Charger:  not connected"

  if preserve_enabled; then
    echo "GNOME:    Preserve Battery Health is on; UPower will put the battery back"
    echo "          in Custom with its own limits at boot or when the setting changes"
  else
    echo "GNOME:    Maximize Charge (UPower leaves the mode alone)"
  fi
  echo
  usage
}

set_mode() {
  local want=$1
  { echo "$want" >"$bat/charge_types"; } 2>/dev/null ||
    die "can't write $bat/charge_types (is the udev rule in xps.nix active?)"
  [[ $(current_mode) == "$want" ]] ||
    die "firmware refused $want mode; still in $(current_mode)"
}

write_threshold() {
  { echo "$2" >"$bat/charge_control_$1_threshold"; } 2>/dev/null ||
    die "can't write $bat/charge_control_$1_threshold (is the udev rule in xps.nix active?)"
}

set_custom() {
  local min max cur_min cur_max
  cur_min=$(<"$bat/charge_control_start_threshold")
  cur_max=$(<"$bat/charge_control_end_threshold")
  min=$cur_min max=$cur_max

  while (($#)); do
    case $1 in
      --min) [[ $# -ge 2 ]] || die "--min needs a value"; min=$2; shift 2 ;;
      --min=*) min=${1#*=}; shift ;;
      --max) [[ $# -ge 2 ]] || die "--max needs a value"; max=$2; shift 2 ;;
      --max=*) max=${1#*=}; shift ;;
      *) die "unknown option '$1' (see xps-battery with no arguments)" ;;
    esac
  done

  [[ $min =~ ^[0-9]+$ ]] || die "--min must be a whole number, got '$min'"
  [[ $max =~ ^[0-9]+$ ]] || die "--max must be a whole number, got '$max'"
  ((min >= min_lo && min <= min_hi)) || die "--min must be $min_lo-$min_hi, got $min"
  ((max >= max_lo && max <= max_hi)) || die "--max must be $max_lo-$max_hi, got $max"
  ((max - min >= gap)) || die "--max must be at least $gap above --min ($min/$max)"

  # Each write is checked against the other value as it stands, so raise the
  # stop first when the new start wouldn't fit under the old stop.
  if ((min + gap > cur_max)); then
    write_threshold end "$max"
    write_threshold start "$min"
  else
    write_threshold start "$min"
    write_threshold end "$max"
  fi
  set_mode Custom

  cur_min=$(<"$bat/charge_control_start_threshold")
  cur_max=$(<"$bat/charge_control_end_threshold")
  [[ $cur_min == "$min" && $cur_max == "$max" ]] ||
    die "asked for $min/$max but the firmware reports $cur_min/$cur_max"
  echo "Custom: charges when below $min%, stops at $max%"
}

warn_upower() {
  if preserve_enabled; then
    echo "note: GNOME's Preserve Battery Health is on, so UPower will switch back" \
      "to Custom at the next boot" >&2
  fi
}

case ${1:-} in
  "") show ;;
  -h | --help | help) usage ;;
  max) set_mode Standard; echo "Standard: charges to 100%"; warn_upower ;;
  turbo) set_mode Fast; echo "Fast (ExpressCharge): charges to 100% quickly"; warn_upower ;;
  adaptive) set_mode Adaptive; echo "Adaptive: firmware manages the limits"; warn_upower ;;
  trickle) set_mode Trickle; echo "Trickle: slow charging"; warn_upower ;;
  custom) shift; set_custom "$@" ;;
  *) usage >&2; exit 2 ;;
esac
