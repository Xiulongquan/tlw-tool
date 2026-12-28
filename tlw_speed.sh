#!/system/bin/sh
# ============================================================
# tlw_speed.sh - Time.timeScale (game speed) control
#
# Time.timeScale is a FLOAT member of the TimeManager object, NOT a plain
# static. The address therefore needs two dereferences:
#
#   slot  = libunity_base + <slot offset>   (pointer array entry #7)
#   ptr   = *(slot)                         (TimeManager*)
#   value = *(ptr + 0x1ac)                  (Time.timeScale, float)
#
# The slot offset (0x19d2880 on Unity 1.57.0/1.59.0) is detected on the PC
# side and cached in /data/local/tmp/tlw_speed_offset.txt as "<ver> <0xoff>".
# The field offset 0x1ac is fixed for this Unity build.
#
# Usage:
#   sh tlw_speed.sh 1.0        # normal speed
#   sh tlw_speed.sh 2.0        # double speed
#   sh tlw_speed.sh 0.5        # half speed
#   sh tlw_speed.sh status     # show current value
#   sh tlw_speed.sh detect     # show cached slot offset
# ============================================================

DIR=$(dirname "$0")
[ -f "$DIR/tlw_common.sh" ] && . "$DIR/tlw_common.sh"
[ -f /data/local/tmp/tlw_common.sh ] && . /data/local/tmp/tlw_common.sh

OFF_CACHE=/data/local/tmp/tlw_speed_offset.txt
TARGET_FILE=/data/local/tmp/tlw_speed_target.txt
DAEMON_PIDF=/data/local/tmp/tlw_speed_daemon.pid
BIN=/data/local/tmp/tlw_speed.bin

# Time.timeScale lives at TimeManager + this offset (float)
FIELD_DEC=428

MODE="set"
TARGET=""
for a in "$@"; do
  case "$a" in
    status)  MODE="status" ;;
    detect)  MODE="detect" ;;
    daemon)  MODE="daemon" ;;
    stop)    MODE="stop" ;;
    '') ;;
    *)       TARGET="$a" ;;
  esac
done

PKG=$(detect_pkg)
if [ -z "$PKG" ]; then
  err "game not found"
  exit 1
fi
VER=$(get_version "$PKG")

get_offset() {
  if [ -f "$OFF_CACHE" ]; then
    CF1=$(cut -d' ' -f1 "$OFF_CACHE" 2>/dev/null | tr -d '\r')
    CF2=$(cut -d' ' -f2 "$OFF_CACHE" 2>/dev/null | tr -d '\r')
    if [ -n "$CF2" ]; then
      case "$CF2" in
        0x*)
          if [ "$CF1" = "$VER" ] || [ "$CF1" = "$PKG" ]; then
            echo "$CF2"
            return 0
          fi
          ;;
      esac
    fi
  fi

  KNOWN=$(speed_offset_for "$PKG" "$VER")
  if [ -n "$KNOWN" ]; then
    echo "$VER $KNOWN" > "$OFF_CACHE"
    echo "$KNOWN"
    return 0
  fi

  err "ver $VER unknown - run the bat on PC to detect offset" >&2
  return 1
}

# ---------- read 8 bytes (a pointer) from process memory ----------
# returns 16 lowercase hex chars in memory order, or fails
read_proc_mem8() {
  _pid="$1"
  _addr="$2"
  detect_dd

  _out=$($DD_CMD if=/proc/$_pid/mem bs=1 skip=$_addr count=8 2>/dev/null | od -An -tx1 | head -1 | tr -d ' \n')
  if [ ${#_out} -eq 16 ]; then
    case "$_out" in
      *[!0-9a-f]*) ;;
      *) echo "$_out"; return 0 ;;
    esac
  fi

  if command -v su >/dev/null 2>&1; then
    _out=$(su -c "$DD_CMD if=/proc/$_pid/mem bs=1 skip=$_addr count=8 2>/dev/null | od -An -tx1 | head -1 | tr -d ' \n'" 2>/dev/null)
    if [ ${#_out} -eq 16 ]; then
      case "$_out" in
        *[!0-9a-f]*) ;;
        *) echo "$_out"; return 0 ;;
      esac
    fi
  fi
  return 1
}

# little-endian 16 hex chars -> decimal string (awk keeps 53-bit precision)
le_hex_to_dec() {
  _h="$1"
  _rev=""
  _i=$((${#_h} / 2))
  while [ $_i -ge 1 ]; do
    _p=$(((_i - 1) * 2 + 1))
    _rev="$_rev$(echo "$_h" | cut -c$_p-$((_p + 1)))"
    _i=$((_i - 1))
  done
  awk -v h="$_rev" 'BEGIN{
    n = length(h); v = 0
    for (i = 1; i <= n; i++) {
      c = tolower(substr(h, i, 1))
      d = index("0123456789abcdef", c) - 1
      if (d < 0) d = 0
      v = v * 16 + d
    }
    printf "%.0f", v
  }' 2>/dev/null
}

# resolve TimeManager and return the timeScale address (decimal)
resolve_speed_addr() {
  _pid="$1"
  _slot_off=$(get_offset) || return 1
  _base=$(get_libunity_base "$PKG") || return 1
  [ -z "$_base" ] && return 1

  _slot_hex=$(echo "$_slot_off" | sed 's/^0x//')
  _slot=$(hex_add "$_base" "$_slot_hex") || return 1

  _ptr_hex=$(read_proc_mem8 "$_pid" "$_slot") || return 1
  [ -z "$_ptr_hex" ] && return 1

  _ptr=$(le_hex_to_dec "$_ptr_hex")
  [ -z "$_ptr" ] && return 1
  case "$_ptr" in *[!0-9]*) return 1 ;; esac
  _ok=$(awk -v p="$_ptr" 'BEGIN{ print (p > 1000000000 && p < 9007199254740992) ? 1 : 0 }')
  [ "$_ok" = "1" ] || return 1

  awk -v p="$_ptr" -v f="$FIELD_DEC" 'BEGIN{ printf "%.0f", p + f }'
}

# ---------- float <-> 4 little-endian bytes ----------
# Pure arithmetic: Android's toybox awk has no strtonum / bit operators.
float_to_hex() {
  awk -v v="$1" 'BEGIN{
    neg = 0
    if (v < 0) { neg = 1; v = -v }
    if (v == 0) { print "00000000"; exit }
    e = 0
    while (v >= 2) { v /= 2; e++ }
    while (v < 1)  { v *= 2; e-- }
    e = e + 127
    if (e <= 0) { print "00000000"; exit }
    if (e >= 255) { print "7f800000"; exit }
    m = v - 1
    mi = int(m * 8388608 + 0.5)
    if (mi >= 8388608) { mi = 0; e++ }
    b3 = (neg * 128) + int(e / 2)
    b2 = ((e % 2) * 128) + int(mi / 65536)
    b1 = int(mi / 256) % 256
    b0 = mi % 256
    printf "%02x%02x%02x%02x", b0, b1, b2, b3
  }' 2>/dev/null
}

hex_to_float() {
  awk -v h="$1" 'BEGIN{
    if (length(h) != 8) { print "0"; exit }
    dig = "0123456789abcdef"
    v0 = 0; v1 = 0; v2 = 0; v3 = 0
    for (i = 1; i <= 8; i++) {
      c = substr(h, i, 1)
      d = index(dig, c) - 1
      if (d < 0) d = 0
      if (i == 1 || i == 2) v0 = v0 * 16 + d
      else if (i == 3 || i == 4) v1 = v1 * 16 + d
      else if (i == 5 || i == 6) v2 = v2 * 16 + d
      else v3 = v3 * 16 + d
    }
    s = (v3 >= 128) ? -1 : 1
    e = (v3 % 128) * 2 + int(v2 / 128)
    m = (v2 % 128) * 65536 + v1 * 256 + v0
    if (e == 0 && m == 0) { print "0"; exit }
    if (e == 255) { print "NaN"; exit }
    v = (1 + m / 8388608) * (2 ^ (e - 127))
    printf "%.4f", s * v
  }' 2>/dev/null
}

# hex string "aabbccdd" -> 4 raw bytes in $BIN
hex_to_bin() {
  _h="$1"
  _b0=$((0x$(echo "$_h" | cut -c1-2)))
  _b1=$((0x$(echo "$_h" | cut -c3-4)))
  _b2=$((0x$(echo "$_h" | cut -c5-6)))
  _b3=$((0x$(echo "$_h" | cut -c7-8)))
  printf "\\$(printf '%03o' $_b0)\\$(printf '%03o' $_b1)\\$(printf '%03o' $_b2)\\$(printf '%03o' $_b3)" > "$BIN"
}

read_mem4() {
  read_proc_mem "$1" "$2"
}

save_target() { echo "$1" > "$TARGET_FILE"; }
load_target() {
  if [ -f "$TARGET_FILE" ]; then
    cat "$TARGET_FILE" 2>/dev/null | tr -d '\r\n '
  fi
}

write_speed() {
  VAL="$1"
  PID=$(pidof "$PKG" 2>/dev/null)
  [ -z "$PID" ] && return 1

  ADDR=$(resolve_speed_addr "$PID")
  [ -z "$ADDR" ] && return 1

  HEX=$(float_to_hex "$VAL")
  [ -z "$HEX" ] && return 1

  hex_to_bin "$HEX" || return 1

  CUR=$(read_mem4 "$PID" "$ADDR")
  WANT=$(od -An -tx1 "$BIN" | tr -d ' \n')
  [ -z "$CUR" ] && return 1
  [ "$CUR" = "$WANT" ] && return 2

  if write_proc_mem "$PID" "$ADDR" "$BIN"; then
    return 0
  fi
  return 1
}

case "$MODE" in

  detect)
    info "pkg: $PKG"
    info "ver: $VER"
    OFF=$(get_offset)
    if [ -n "$OFF" ]; then
      ok "slot offset: $OFF"
    else
      err "detect failed"
      exit 1
    fi
    ;;

  status)
    PID=$(pidof "$PKG" 2>/dev/null)
    [ -z "$PID" ] && { err "game not running"; exit 1; }
    OFF=$(get_offset)
    [ -z "$OFF" ] && { err "offset unknown"; exit 1; }
    ADDR=$(resolve_speed_addr "$PID")
    if [ -z "$ADDR" ]; then
      err "cannot resolve TimeManager (game not ready?)"
      exit 1
    fi
    RAW=$(read_mem4 "$PID" "$ADDR")
    echo "pkg       : $PKG"
    echo "ver       : $VER"
    echo "slot      : $OFF"
    echo "addr      : $ADDR"
    echo "raw bytes : $RAW"
    if [ -z "$RAW" ]; then
      echo "status    : READ FAILED"
    else
      VAL=$(hex_to_float "$RAW")
      echo "speed     : x$VAL"
    fi
    ;;

  daemon)
    if [ -z "$TARGET" ]; then
      TARGET=$(load_target)
      if [ -n "$TARGET" ]; then
        info "daemon using saved target: x${TARGET}"
      else
        info "daemon: no saved target, exiting"
        exit 1
      fi
    else
      info "daemon using explicit target: x${TARGET}"
    fi

    save_target "$TARGET"

    if [ -f "$DAEMON_PIDF" ]; then
      OLD=$(cat "$DAEMON_PIDF" 2>/dev/null)
      [ -n "$OLD" ] && kill -9 "$OLD" 2>/dev/null
    fi
    echo $$ > "$DAEMON_PIDF"

    LAST=""
    FIXES=0
    while true; do
      PID=$(pidof "$PKG" 2>/dev/null)
      if [ -n "$PID" ] && [ "$PID" != "$LAST" ]; then
        echo "[$(date +%H:%M:%S)] attached pid=$PID"
        LAST="$PID"
      fi
      if [ -n "$PID" ]; then
        write_speed "$TARGET"
        RC=$?
        if [ "$RC" = "0" ]; then
          FIXES=$((FIXES + 1))
          echo "[$(date +%H:%M:%S)] re-applied x${TARGET} (fix #$FIXES)"
        fi
      fi
      sleep 1
    done
    ;;

  stop)
    if [ -f "$DAEMON_PIDF" ]; then
      OLD=$(cat "$DAEMON_PIDF" 2>/dev/null)
      [ -n "$OLD" ] && kill -9 "$OLD" 2>/dev/null
      rm -f "$DAEMON_PIDF"
    fi
    pkill -f "tlw_speed.sh daemon" 2>/dev/null
    ok "speed daemon stopped"
    ;;

  set)
    if [ -z "$TARGET" ]; then
      err "usage: sh tlw_speed.sh <1.0|2.0|0.5|status|detect>"
      exit 1
    fi
    echo "$TARGET" > "$TARGET_FILE"
    write_speed "$TARGET"
    RC=$?
    case "$RC" in
      0) ok "applied speed x$TARGET" ;;
      2) ok "already x$TARGET" ;;
      *) err "write failed" ;;
    esac

    # A running daemon keeps its own TARGET in memory; restart it with the
    # new value so it does not force the old speed back every second.
    WAS_RUNNING=""
    if [ -f "$DAEMON_PIDF" ]; then
      OLD=$(cat "$DAEMON_PIDF" 2>/dev/null)
      if [ -n "$OLD" ] && kill -0 "$OLD" 2>/dev/null; then
        WAS_RUNNING="1"
      fi
    fi
    if [ -z "$WAS_RUNNING" ]; then
      for pr in /proc/[0-9]*; do
        if [ -r "$pr/cmdline" ]; then
          cc=$(tr '\0' ' ' < "$pr/cmdline" 2>/dev/null)
          case "$cc" in
            *tlw_speed.sh\ daemon*) WAS_RUNNING="1" ;;
          esac
        fi
      done
    fi
    if [ -n "$WAS_RUNNING" ]; then
      info "restarting speed daemon with new target"
      sh "$0" daemon "$TARGET" >/dev/null 2>&1 &
    fi
    ;;

esac
