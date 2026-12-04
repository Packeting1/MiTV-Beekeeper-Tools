#!/system/bin/sh
# EDID 类模块（Support LLDV、DP Audio、DP HDR10+、DP HLG、FreeSync HDR）共用。各模块在
# edid_cfg.sh 里设置 DATA_DIR、APPLY、RESTORE。EDID_TARGET / EDID_DATA_DIR / EDID_MODDIR
# 可被覆盖，用于离线测试。
#
# edid/list：每行 "name <32 个 sha256>"，按功能位掩码编号（第 n 列 = 掩码 n-1）：
#   bit0 LLDV、bit1 DP Audio、bit2 DP HDR10+、bit3 DP HLG、bit4 cs_eotf。
# "-" 表示该文件不支持这个组合。各状态内容在 edid/s<掩码>_<name>。
# APPLY / RESTORE 是空格分隔的 "from:to" 列号对，列号从 1 开始。
MODDIR=${EDID_MODDIR:-${0%/*}}
. "$MODDIR/edid_cfg.sh"
TARGET_DIR=${EDID_TARGET:-/vendor/tvconfig/bsp/common/EDID_BIN}
MNT=/vendor/tvconfig
LOG=$DATA_DIR/edid.log
LIST=$MODDIR/edid/list

mkdir -p "$DATA_DIR" 2>/dev/null
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG"; }

device_ok() { [ "$(getprop ro.product.name)" = "beekeeper" ]; }

sha() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

# Magisk 安装/开机环境下直接 remount 会被拒绝（Permission denied），
# 同一条命令经 nsenter 进入 init 的挂载命名空间执行则可以。
remount_rw() {
  [ -n "$EDID_TARGET" ] && return 0
  mount -o remount,rw "$MNT" 2>/dev/null && return 0
  nsenter --mount=/proc/1/ns/mnt mount -o remount,rw "$MNT" 2>/dev/null
}
remount_ro() {
  [ -n "$EDID_TARGET" ] && return 0
  mount -o remount,ro "$MNT" 2>/dev/null && return 0
  nsenter --mount=/proc/1/ns/mnt mount -o remount,ro "$MNT" 2>/dev/null
}

# 当前 list 行的第 n 列；COLS 由调用方在 read 之后设置。
col() {
  _col_num=$1
  _col_i=1
  for _col_v in $COLS; do
    if [ "$_col_i" = "$_col_num" ]; then
      echo "$_col_v"
      return
    fi
    _col_i=$((_col_i + 1))
  done
}
# usable <p>：当前文件的 "from:to" 两个状态都存在（缺失的状态记为 "-"）
usable() { [ "$(col "${1%:*}")" != - ] && [ "$(col "${1#*:}")" != - ]; }

# edid_count <map>：当前处于 map 中某个 "from" 状态的文件数
edid_count() {
  _map=$1
  _n=0
  while IFS= read -r _line; do
    set -- $_line
    _name=$1
    shift
    COLS="$*"
    [ -f "$TARGET_DIR/$_name" ] || continue
    _c=$(sha "$TARGET_DIR/$_name")
    for p in $_map; do
      usable "$p" && [ "$_c" = "$(col "${p%:*}")" ] && { _n=$((_n + 1)); break; }
    done
  done <"$LIST"
  echo $_n
}

# edid_switch <map>：把处于 map 中 "from" 状态的文件原地（同大小）改写成对应的 "to" 状态，
# 内容是其它任何值的文件不动。
# 返回 0 全部改完，2 无需改动，1 失败
edid_switch() {
  _map=$1
  [ "$(edid_count "$_map")" -gt 0 ] || return 2
  remount_rw || { log "switch: remount rw refused: $(grep " $MNT " /proc/mounts)"; return 1; }
  _fail=0
  _done=0
  while IFS= read -r _line; do
    set -- $_line
    _name=$1
    shift
    COLS="$*"
    t="$TARGET_DIR/$_name"
    [ -f "$t" ] || continue
    _c=$(sha "$t")
    for p in $_map; do
      usable "$p" || continue
      _f=${p%:*}
      _t=${p#*:}
      [ "$_c" = "$(col "$_f")" ] || continue
      _fs="$MODDIR/edid/s$((_f - 1))_$_name"
      _ts="$MODDIR/edid/s$((_t - 1))_$_name"
      cat "$_ts" >"$t"
      sync
      if [ "$(sha "$t")" = "$(col "$_t")" ]; then
        _done=$((_done + 1))
      else
        _fail=$((_fail + 1))
        log "switch: verify failed for $_name, putting the previous content back"
        cat "$_fs" >"$t"
        sync
      fi
      break
    done
  done <"$LIST"
  remount_ro
  log "switch: changed=$_done failed=$_fail"
  [ "$_fail" = 0 ]
}

edid_apply() { edid_switch "$APPLY"; }
edid_restore() { edid_switch "$RESTORE"; }
