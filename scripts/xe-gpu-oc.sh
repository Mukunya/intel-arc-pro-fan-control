#!/usr/bin/env bash
# xe-gpu-oc.sh - Intel Arc Battlemage tuning controls for Linux.
#
# Controls (via the xe_gt_oc patch sysfs under <device>/tile0/gt0/oc/):
#   * voltage-frequency curve  -> oc/vf_curve   (undervolt / overvolt)
#   * VRAM (GDDR6) memory speed -> oc/mem_speed  (Mbps)
#   * captured PCODE limits     -> freq/power attributes (not persisted)
#
# PERSISTENCE: the card resets to stock on every cold boot, so choices are saved
# to /etc/xe-gpu-oc.conf and re-applied at boot by xe-gpu-oc.service (`... boot`).
set -euo pipefail

# locate the Arc (xe) GPU's PCI address: explicit override, else auto-detect, else legacy default
_detect_bdf(){
  local d drv
  for d in /sys/class/drm/card*/device; do
    drv=$(basename "$(readlink -f "$d/driver" 2>/dev/null)" 2>/dev/null)
    [ "$drv" = xe ] && { basename "$(readlink -f "$d")"; return 0; }
  done
  return 1
}
GPU="${ARC_GPU_BDF:-$(_detect_bdf || echo 0000:03:00.0)}"
DEV="/sys/bus/pci/devices/$GPU"
FREQ="$DEV/tile0/gt0/freq0"
OC="$DEV/tile0/gt0/oc/vf_curve"
MS="$DEV/tile0/gt0/oc/mem_speed"
TL="$DEV/tile0/gt0/oc/temp_limit"
FO="$DEV/tile0/gt0/oc/freq_offset"
VL="$DEV/tile0/gt0/oc/voltage_limit"
PL="$DEV/tile0/gt0/oc/power_limit"
NPTS=86
VMIN=400
VMAX=1200
MEM_MIN=14000
MEM_MAX=24000
MEM_STOCK=19000
TEMP_MIN=60
TEMP_MAX=100
TEMP_STOCK=100
STOCKDIR=/var/lib/xe-gpu-oc
STOCK="$STOCKDIR/stock-curve"
APPLIED="$STOCKDIR/applied-curve"
CONF="${XE_GPU_OC_CONFIG:-/etc/xe-gpu-oc.conf}"
PROFDIR="$STOCKDIR/profiles"     # saved named OC profiles

die(){ echo "xe-gpu-oc: $*" >&2; exit 1; }
need_root(){ [ "$(id -u)" -eq 0 ] || die "must run as root (sudo)"; }
have_oc(){ [ -e "$OC" ] || die "OC interface not found ($OC) - xe_gt_oc patch not loaded?"; }
have_mem(){ [ -e "$MS" ] || die "mem_speed interface not found ($MS) - update the xe_gt_oc patch"; }
have_temp(){ [ -e "$TL" ] || die "temp_limit interface not found ($TL) - update the xe_gt_oc patch"; }
have_node(){ [ -e "$1" ] || die "PCODE sysfs interface not found ($1) - update the xe_gt_oc patch"; }
wake(){ echo on > "$DEV/power/control" 2>/dev/null || true; }

read_curve(){ cat "$OC"; }

save_stock(){
  [ -f "$STOCK" ] && return 0
  mkdir -p "$STOCKDIR"; read_curve > "$STOCK"
  local nlines
  nlines=$(wc -l < "$STOCK")
  [ "$nlines" -ge 85 ] && [ "$nlines" -le "$NPTS" ] || { rm -f "$STOCK"; die "stock read incomplete"; }
  echo "saved stock curve -> $STOCK"
}

# update one key in the conf, preserving the others
persist_kv(){
  mkdir -p "$(dirname "$CONF")"; touch "$CONF"
  grep -vE "^$1=" "$CONF" 2>/dev/null > "$CONF.tmp" || true
  echo "$1=$2" >> "$CONF.tmp"; mv "$CONF.tmp" "$CONF"
}
conf_get(){ local k="$1"; [ -r "$CONF" ] && . "$CONF" 2>/dev/null || true; eval "echo \"\${$k:-}\""; }

apply_offset(){ # $1 = offset mV, $2 = optional max mV ceiling (defaults to VMAX)
  local hi="${2:-$VMAX}"
  awk -v o="$1" -v lo="$VMIN" -v hi="$hi" \
    '{ v=$2+o; if(v<lo)v=lo; if(v>hi)v=hi; printf "%d %d\n",$1,v }' "$STOCK" > "$OC"; }

cmd_read(){
  wake; have_oc
  printf "%-5s %s\n" "idx" "voltage(mV)"
  read_curve | while read -r idx mv; do printf "%-5s %s\n" "$idx" "$mv"; done
  echo
  [ -e "$MS" ] && echo "memory speed: $(cat "$MS") Mbps"
  [ -e "$TL" ] && echo "temp limit:   $(cat "$TL") degC"
  true
}

cmd_offset(){ # $1 ABSOLUTE mV offset from stock (idempotent); $2 = optional max mV ceiling
  need_root
  local off="$1"; [[ "$off" =~ ^-?[0-9]+$ ]] || die "offset must be integer mV"
  local hi="${2:-$VMAX}"; [[ "$hi" =~ ^[0-9]+$ ]] || die "max must be integer mV"
  (( hi > VMIN && hi <= VMAX )) || die "max must be $((VMIN+1))..$VMAX mV"
  wake; have_oc; save_stock
  apply_offset "$off" "$hi"; rm -f "$APPLIED"
  persist_kv VOLTAGE_OFFSET "$off"; persist_kv VOLTAGE_MAX "$hi"
  echo "curve = stock ${off}mV (<= ${hi}mV, persisted). 'reset' to restore."
}

cmd_set(){ # $1 index $2 mV (per-point, custom mode)
  need_root
  local i="$1" mv="$2"
  [[ "$i" =~ ^[0-9]+$ ]] && (( i < NPTS )) || die "index 0..$((NPTS-1))"
  (( mv >= VMIN && mv <= VMAX )) || die "voltage must be ${VMIN}..${VMAX} mV"
  wake; have_oc; save_stock
  echo "$i $mv" > "$OC"; read_curve > "$APPLIED"; persist_kv VOLTAGE_OFFSET custom
  echo "set point #$i = ${mv}mV (persisted)."
}

cmd_curve(){ # args: idx:mV idx:mV ...  -> full/partial custom VF curve in one transaction
  need_root
  [ "$#" -ge 1 ] || die "curve needs one or more idx:mV pairs"
  wake; have_oc; save_stock
  local out="" pair i mv
  for pair in "$@"; do
    i="${pair%%:*}"; mv="${pair##*:}"
    [[ "$i" =~ ^[0-9]+$ ]] && (( i < NPTS )) || die "index 0..$((NPTS-1)) ('$pair')"
    [[ "$mv" =~ ^[0-9]+$ ]] && (( mv >= VMIN && mv <= VMAX )) || die "mV ${VMIN}..${VMAX} ('$pair')"
    out+="$i $mv"$'\n'
  done
  printf '%s' "$out" > "$OC"                 # single begin -> write -> end transaction
  read_curve > "$APPLIED"; persist_kv VOLTAGE_OFFSET custom
  echo "applied custom VF curve ($# point(s), persisted)."
}

cmd_mem(){ # $1 = memory speed in Mbps (e.g. 20000 = 20 Gbps), persisted
  need_root
  local mbps="$1"; [[ "$mbps" =~ ^[0-9]+$ ]] || die "memory speed must be Mbps (e.g. 20000)"
  (( mbps >= MEM_MIN && mbps <= MEM_MAX )) || die "memory speed must be ${MEM_MIN}..${MEM_MAX} Mbps"
  wake; have_mem
  echo "$mbps" > "$MS"; persist_kv MEM_SPEED "$mbps"
  echo "memory speed = ${mbps} Mbps ($(awk "BEGIN{printf \"%.2f\", $mbps/1000}") Gbps), persisted."
}

cmd_temp(){ # $1 = temperature throttle limit in degrees C, persisted
  need_root
  local c="$1"; [[ "$c" =~ ^[0-9]+$ ]] || die "temperature limit must be an integer degC"
  (( c >= TEMP_MIN && c <= TEMP_MAX )) || die "temperature limit must be ${TEMP_MIN}..${TEMP_MAX} degC"
  wake; have_temp
  echo "$c" > "$TL"; persist_kv TEMP_LIMIT "$c"
  echo "temperature limit = ${c} degC, persisted."
}

cmd_freq(){ # $1 = frequency offset in MHz; deliberately not persisted
  need_root
  local mhz="$1"; [[ "$mhz" =~ ^[0-9]+$ ]] || die "frequency offset must be integer MHz"
  (( mhz <= 1500 )) || die "frequency offset must be 0..1500 MHz"
  wake; have_node "$FO"
  echo "$mhz" > "$FO"
  echo "frequency offset = ${mhz} MHz (not persisted)."
}

cmd_voltage(){ # $1 = captured Intel-tool voltage units; raw PCODE value is 1.8x
  need_root
  local value="$1"; [[ "$value" =~ ^[0-9]+$ ]] || die "voltage limit must be an integer"
  (( value >= 0 && value <= 100 )) || die "voltage limit must be 0..100 tool units"
  wake; have_node "$VL"
  echo "$value" > "$VL"
  echo "voltage limit = ${value} tool units (not persisted)."
}

cmd_power_limit(){ # $1 = percent; 0x38/0x78/0x80 are independently configurable
  need_root
  local percent="$1"; [[ "$percent" =~ ^[0-9]+$ ]] || die "power limit must be an integer percent"
  (( percent >= 0 && percent <= 108 )) || die "power limit must be 0..108 percent"
  wake; have_node "$PL"
  echo "$percent" > "$PL"
  echo "PCODE power limit = ${percent}% (not persisted)."
}

cmd_power_param(){ # $1 = 38|78|80, $2 = raw DATA0; not persisted
  need_root
  local setting="$1" value="$2" node
  [[ "$value" =~ ^[0-9]+$ ]] || die "power parameter must be an unsigned integer"
  (( value <= 10000 )) || die "power parameter must be 0..10000"
  case "$setting" in
    38|0x38) node="$DEV/tile0/gt0/oc/power_param_38" ;;
    78|0x78) node="$DEV/tile0/gt0/oc/power_param_78" ;;
    80|0x80) node="$DEV/tile0/gt0/oc/power_param_80" ;;
    *) die "power parameter setting must be 0x38, 0x78, or 0x80" ;;
  esac
  wake; have_node "$node"
  echo "$value" > "$node"
  echo "PCODE power parameter ${setting} = ${value} (not persisted)."
}

cmd_reset(){
  need_root; wake; have_oc
  [ -e "$PL" ] && cmd_power_limit 100
  [ -e "$VL" ] && cmd_voltage 0
  [ -e "$FO" ] && cmd_freq 0
  [ -f "$STOCK" ] && cat "$STOCK" > "$OC"
  [ -e "$MS" ] && echo "$MEM_STOCK" > "$MS" || true
  [ -e "$TL" ] && echo "$TEMP_STOCK" > "$TL" || true
  rm -f "$APPLIED"; persist_kv VOLTAGE_OFFSET 0; persist_kv VOLTAGE_MAX "$VMAX"
  persist_kv MEM_SPEED "$MEM_STOCK"; persist_kv TEMP_LIMIT "$TEMP_STOCK"
  echo "restored stock VF curve + memory/temp defaults + PCODE power/voltage/frequency defaults."
}

cmd_apply(){ # batch multiple OC and tune changes under a single root invocation
  need_root
  local tune_args=() do_tune_reset=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --offset)
        local off="${2:?offset mV required}" vmax=""
        shift 2
        if [ "${1:-}" = "--vmax" ]; then
          vmax="${2:?max mV required}"
          shift 2
        fi
        cmd_offset "$off" "$vmax"
        ;;
      --curve)
        shift
        local pairs=()
        while [ "$#" -gt 0 ] && [[ "$1" != --* ]]; do
          pairs+=("$1"); shift
        done
        cmd_curve "${pairs[@]}"
        ;;
      --mem)         cmd_mem "${2:?Mbps required}"; shift 2 ;;
      --temp)        cmd_temp "${2:?degC required}"; shift 2 ;;
      --freq)        cmd_freq "${2:?MHz required}"; shift 2 ;;
      --voltage)     cmd_voltage "${2:?tool units required}"; shift 2 ;;
      --power-param) cmd_power_param "${2:?setting required}" "${3:?raw value required}"; shift 3 ;;
      --power-limit) cmd_power_limit "${2:?percent required}"; shift 2 ;;
      --reset)       cmd_reset; shift ;;
      --tune-reset)  do_tune_reset=1; shift ;;
      --tune)        shift; tune_args=("$@"); break ;;
      *) die "apply: unknown option '$1'" ;;
    esac
  done
  local tune_bin
  tune_bin="$(command -v xe-gpu-tune 2>/dev/null || echo "$(dirname "$0")/xe-gpu-tune")"
  if [ "$do_tune_reset" = 1 ]; then
    "$tune_bin" reset
  elif [ "${#tune_args[@]}" -gt 0 ]; then
    "$tune_bin" set "${tune_args[@]}"
  fi
}

BOOT_PENDING="/var/lib/xe-gpu-oc/boot-pending"

cmd_confirm(){ # clear the failed-boot watchdog once the desktop is proven stable
  need_root
  rm -f "$BOOT_PENDING"
  echo "boot: overclock confirmed stable this session"
}

cmd_boot(){ # re-apply persisted choices (xe-gpu-oc.service)
  need_root
  # Failed-boot watchdog: if last boot's marker is STILL here, that boot applied an
  # overclock but never confirmed a stable desktop (it crashed / reset) — so DISABLE
  # the overclock now instead of crash-looping. `confirm` (xe-gpu-oc-confirm.service)
  # clears the marker ~45s into a healthy desktop.
  if [ -f "$BOOT_PENDING" ]; then
    rm -f "$BOOT_PENDING"
    [ -r "$CONF" ] && mv -f "$CONF" "$CONF.crashed" 2>/dev/null
    echo "boot: previous overclock did NOT survive boot — DISABLED it (saved to $CONF.crashed). Re-apply from the GUI when ready." >&2
    exit 0
  fi
  [ -r "$CONF" ] || { echo "no $CONF; nothing to apply"; exit 0; }
  # arm the watchdog before applying: a crash before `confirm` leaves this marker set
  mkdir -p "$(dirname "$BOOT_PENDING")"; : > "$BOOT_PENDING"; sync 2>/dev/null || true
  . "$CONF" 2>/dev/null || true
  wake
  local v="${VOLTAGE_OFFSET:-0}" m="${MEM_SPEED:-}" t="${TEMP_LIMIT:-}" vmax="${VOLTAGE_MAX:-$VMAX}"
  if [ -e "$OC" ]; then
    if [ "$v" = "custom" ] && [ -f "$APPLIED" ]; then
      cat "$APPLIED" > "$OC"; echo "boot: custom curve"
    elif [[ "$v" =~ ^-?[0-9]+$ ]] && { [ "$v" != "0" ] || [ "$vmax" != "$VMAX" ]; } && [ -f "$STOCK" ]; then
      apply_offset "$v" "$vmax"; echo "boot: ${v}mV offset (<= ${vmax}mV)"
    fi
  fi
  if [ -e "$MS" ] && [[ "$m" =~ ^[0-9]+$ ]] && [ "$m" != "$MEM_STOCK" ]; then
    echo "$m" > "$MS"; echo "boot: memory speed ${m} Mbps"
  fi
  if [ -e "$TL" ] && [[ "$t" =~ ^[0-9]+$ ]] && [ "$t" != "$TEMP_STOCK" ]; then
    echo "$t" > "$TL"; echo "boot: temp limit ${t} degC"
  fi
  echo "boot: done"
}

prof_name_ok(){ [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]] || die "profile name: letters, digits, . _ - only"; }

cmd_profile(){ # save|load|list|names|delete a named OC profile
  local sub="${1:-}"; shift || true
  case "$sub" in
    list)
      [ -d "$PROFDIR" ] || { echo "(no saved profiles)"; return 0; }
      local f found=0 n
      for f in "$PROFDIR"/*.conf; do
        [ -e "$f" ] || continue; found=1; n=$(basename "$f" .conf)
        ( . "$f" 2>/dev/null
          printf "%-16s offset=%-7s vmax=%-5s clk-min=%-5s clk-max=%-5s mem=%-6s temp=%-4s freq=%-4s voltage=%-3s power=%s\n" "$n" \
            "${VOLTAGE_OFFSET:-0}" "${VOLTAGE_MAX:-$VMAX}" "${CLK_MIN:--}" \
            "${CLK_MAX:--}" "${MEM_SPEED:-$MEM_STOCK}" \
            "${TEMP_LIMIT:-$TEMP_STOCK}" "${PCODE_FREQ_OFFSET:--}" \
            "${PCODE_VOLTAGE_LIMIT:--}" "${PCODE_POWER_LIMIT:--}" )
      done
      [ "$found" = 1 ] || echo "(no saved profiles)"
      ;;
    names)   # bare names, one per line (for the GUI)
      [ -d "$PROFDIR" ] || return 0
      local f; for f in "$PROFDIR"/*.conf; do [ -e "$f" ] && basename "$f" .conf; done
      ;;
    save)
      need_root; local name="${1:?profile name required}"; prof_name_ok "$name"
      mkdir -p "$PROFDIR"
      local VOLTAGE_OFFSET VOLTAGE_MAX MEM_SPEED TEMP_LIMIT
      local PCODE_FREQ_OFFSET PCODE_VOLTAGE_LIMIT PCODE_POWER_LIMIT
      local CLK_MIN CLK_MAX
      [ -r "$CONF" ] && . "$CONF" 2>/dev/null || true
      PCODE_FREQ_OFFSET=$([ -r "$FO" ] && cat "$FO" 2>/dev/null || true)
      PCODE_VOLTAGE_LIMIT=$([ -r "$VL" ] && cat "$VL" 2>/dev/null || true)
      PCODE_POWER_LIMIT=$([ -r "$PL" ] && cat "$PL" 2>/dev/null || true)
      CLK_MIN=$([ -r "$FREQ/min_freq" ] && cat "$FREQ/min_freq" 2>/dev/null || true)
      CLK_MAX=$([ -r "$FREQ/max_freq" ] && cat "$FREQ/max_freq" 2>/dev/null || true)
      { echo "VOLTAGE_OFFSET=${VOLTAGE_OFFSET:-0}"
        echo "VOLTAGE_MAX=${VOLTAGE_MAX:-$VMAX}"
        echo "MEM_SPEED=${MEM_SPEED:-$MEM_STOCK}"
        echo "TEMP_LIMIT=${TEMP_LIMIT:-$TEMP_STOCK}"
        [[ "$CLK_MIN" =~ ^[0-9]+$ ]] && echo "CLK_MIN=$CLK_MIN"
        [[ "$CLK_MAX" =~ ^[0-9]+$ ]] && echo "CLK_MAX=$CLK_MAX"
        [[ "$PCODE_FREQ_OFFSET" =~ ^[0-9]+$ ]] && echo "PCODE_FREQ_OFFSET=$PCODE_FREQ_OFFSET"
        [[ "$PCODE_VOLTAGE_LIMIT" =~ ^[0-9]+$ ]] && echo "PCODE_VOLTAGE_LIMIT=$PCODE_VOLTAGE_LIMIT"
        [[ "$PCODE_POWER_LIMIT" =~ ^[0-9]+$ ]] && echo "PCODE_POWER_LIMIT=$PCODE_POWER_LIMIT"
        true
      } > "$PROFDIR/$name.conf"
      if [ "${VOLTAGE_OFFSET:-0}" = custom ] && [ -f "$APPLIED" ]; then
        cp "$APPLIED" "$PROFDIR/$name.curve"        # preserve a per-point custom curve
      else
        rm -f "$PROFDIR/$name.curve"
      fi
      echo "saved profile '$name'."
      ;;
    load)
      need_root; local name="${1:?profile name required}"; prof_name_ok "$name"
      local pf="$PROFDIR/$name.conf"; [ -r "$pf" ] || die "no such profile '$name'"
      local VOLTAGE_OFFSET VOLTAGE_MAX MEM_SPEED TEMP_LIMIT
      local PCODE_FREQ_OFFSET PCODE_VOLTAGE_LIMIT PCODE_POWER_LIMIT
      local CLK_MIN CLK_MAX
      . "$pf"
      wake; have_oc; save_stock
      if [ -e "$PL" ] && [[ "${PCODE_POWER_LIMIT:-}" =~ ^[0-9]+$ ]]; then
        cmd_power_limit "$PCODE_POWER_LIMIT"
      fi
      if [ -e "$VL" ] && [[ "${PCODE_VOLTAGE_LIMIT:-}" =~ ^[0-9]+$ ]]; then
        cmd_voltage "$PCODE_VOLTAGE_LIMIT"
      fi
      if [ -e "$FO" ] && [[ "${PCODE_FREQ_OFFSET:-}" =~ ^[0-9]+$ ]]; then
        cmd_freq "$PCODE_FREQ_OFFSET"
      fi
      if [ "${VOLTAGE_OFFSET:-0}" = custom ] && [ -f "$PROFDIR/$name.curve" ]; then
        cat "$PROFDIR/$name.curve" > "$OC"; read_curve > "$APPLIED"; persist_kv VOLTAGE_OFFSET custom
      else
        apply_offset "${VOLTAGE_OFFSET:-0}" "${VOLTAGE_MAX:-$VMAX}"; rm -f "$APPLIED"
        persist_kv VOLTAGE_OFFSET "${VOLTAGE_OFFSET:-0}"; persist_kv VOLTAGE_MAX "${VOLTAGE_MAX:-$VMAX}"
      fi
      if [ -e "$MS" ]; then echo "${MEM_SPEED:-$MEM_STOCK}" > "$MS"; persist_kv MEM_SPEED "${MEM_SPEED:-$MEM_STOCK}"; fi
      if [ -e "$TL" ]; then echo "${TEMP_LIMIT:-$TEMP_STOCK}" > "$TL"; persist_kv TEMP_LIMIT "${TEMP_LIMIT:-$TEMP_STOCK}"; fi
      # Restore clock limits last: PCODE frequency offset must refresh RP0 first.
      if [ -e "$FREQ/max_freq" ] && [[ "${CLK_MAX:-}" =~ ^[0-9]+$ ]]; then
        echo "$CLK_MAX" > "$FREQ/max_freq"
      fi
      if [ -e "$FREQ/min_freq" ] && [[ "${CLK_MIN:-}" =~ ^[0-9]+$ ]]; then
        echo "$CLK_MIN" > "$FREQ/min_freq"
      fi
      echo "loaded profile '$name'."
      ;;
    delete|rm)
      need_root; local name="${1:?profile name required}"; prof_name_ok "$name"
      rm -f "$PROFDIR/$name.conf" "$PROFDIR/$name.curve"; echo "deleted profile '$name'."
      ;;
    *) die "profile: save|load|list|names|delete <name>" ;;
  esac
}

cmd_status(){
  echo "offset=$(conf_get VOLTAGE_OFFSET)"
  echo "mem_speed=$(conf_get MEM_SPEED)"
  echo "temp_limit=$(conf_get TEMP_LIMIT)"
  [ -e "$MS" ] && echo "mem_speed_live=$(cat "$MS" 2>/dev/null)"
  [ -e "$TL" ] && echo "temp_limit_live=$(cat "$TL" 2>/dev/null)"
  true
}

usage(){ cat <<EOF
xe-gpu-oc.sh - Intel Arc Battlemage tuning (Linux)

  read              show the VF curve (index -> mV) and memory speed
  offset <±mV> [max] set the curve to stock + offset (undervolt −, overvolt +);
                    optional max clamps the peak voltage (mV)
  set <idx> <mV>    set a single VF-curve point
  curve <idx:mV>... write a full/partial custom VF curve (one transaction)
  mem <Mbps>        set VRAM (GDDR6) memory speed, e.g. 'mem 20000' = 20 Gbps
  temp <degC>       set the GPU temperature (throttle) limit, e.g. 'temp 95'
  freq <MHz>        set the PCODE frequency offset (0..1500; not persisted)
  voltage <units>   set PCODE voltage limit (0..100 tool units; not persisted)
  power-limit <pct> set PCODE power limit (0..108%; 0 may disable; not persisted)
  power-param <s> <raw>  set PCODE power parameter 0x38/0x78/0x80 (0..10000)
  apply <opts...>   batch OC/tune changes in one invocation
  reset             restore stock curve + memory/temp + PCODE defaults
  profile save <n>  save the current OC (voltage/memory/temp) as a named profile
  profile load <n>  apply a saved profile
  profile list      list saved profiles; 'profile delete <n>' removes one
  boot              re-apply persisted choices (used by xe-gpu-oc.service)
  status            print persisted offset + memory speed + temp limit

Choices are saved to $CONF and re-applied at boot. Voltage clamped
${VMIN}..${VMAX} mV; memory ${MEM_MIN}..${MEM_MAX} Mbps. Needs the xe_gt_oc patch. Writes need root.
EOF
}

case "${1:-}" in
  read)   cmd_read ;;
  offset) cmd_offset "${2:?offset mV required}" "${3:-}" ;;
  set)    cmd_set "${2:?index}" "${3:?mV}" ;;
  curve)  shift; cmd_curve "$@" ;;
  mem)    cmd_mem "${2:?Mbps required}" ;;
  temp)   cmd_temp "${2:?degC required}" ;;
  freq)   cmd_freq "${2:?MHz required}" ;;
  voltage) cmd_voltage "${2:?tool units required}" ;;
  power-limit) cmd_power_limit "${2:?percent required}" ;;
  power-param) cmd_power_param "${2:?setting required}" "${3:?raw value required}" ;;
  apply)  shift; cmd_apply "$@" ;;
  reset)  cmd_reset ;;
  profile) shift; cmd_profile "$@" ;;
  boot)   cmd_boot ;;
  confirm) cmd_confirm ;;
  status) cmd_status ;;
  ""|-h|--help|help) usage ;;
  *) die "unknown command '$1' (try --help)" ;;
esac
