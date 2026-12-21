#!/system/bin/sh
# EDID 类模块（LLDV、DP Audio、DP HDR10+、DP HLG、FreeSync HDR、DP 视频模式、DP xvYCC、
# FreeSync/VRR、HDR Vivid、HDR10 峰值亮度）共用。各模块在 edid_cfg.sh 里设置 DATA_DIR、BIT；互斥模块再设置
# OTHER_BIT，被依赖的模块再设置 DEPENDENT_BITS。EDID_TARGET / EDID_DATA_DIR / EDID_MODDIR 可被
# 覆盖，用于离线测试。
#
# edid/list：每行 "name <2048 个 sha256>"，按功能位掩码编号（第 n 列 = 掩码 n-1）：
#   bit0 LLDV、bit1 DP Audio、bit2 DP HDR10+、bit3 DP HLG、bit4 cs_eotf、
#   bit5 DP 视频模式、bit6 DP xvYCC、bit7 FreeSync/VRR、
#   bit8 HDR Vivid 2022、bit9 HDR Vivid 2025（8/9 互斥）、bit10 HDR10 峰值亮度。
# "-" 表示该文件不支持这个组合。各状态内容在 edid/s<掩码>_<name>。
MODDIR=${EDID_MODDIR:-${0%/*}}
. "$MODDIR/edid_cfg.sh"
BIT=${BIT:?}
OTHER_BIT=${OTHER_BIT:-0}
DEPENDENT_BITS=${DEPENDENT_BITS:-0}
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

# state_of <sha> <state sha...>：当前 sha 对应的 1-based 列号
state_of() {
  _so_cur=$1
  shift
  _so_i=1
  for _so_h in "$@"; do
    if [ "$_so_h" = "$_so_cur" ]; then
      echo "$_so_i"
      return 0
    fi
    _so_i=$((_so_i + 1))
  done
  return 1
}

# state_hash <列号> <state sha...>：取指定列的 sha
state_hash() {
  _sh_n=$1
  shift
  while [ "$_sh_n" -gt 1 ]; do
    shift
    _sh_n=$((_sh_n - 1))
  done
  [ $# -gt 0 ] && echo "$1" || echo -
}

# transition <当前列号> <apply|restore>：目标列号，不能转换时返回 1。
# apply 时直接替换 OTHER_BIT（互斥模块），这样切换版本不需要先卸载旧的；
# restore 时一并清除 DEPENDENT_BITS（离开该位就无法单独存在的功能）。
transition() {
  _tr_mask=$(($1 - 1))
  case $2 in
    apply)
      [ $((_tr_mask & BIT)) -eq 0 ] || return 1
      _tr_mask=$(((_tr_mask & ~OTHER_BIT) | BIT))
      ;;
    restore)
      [ $((_tr_mask & BIT)) -ne 0 ] || return 1
      _tr_mask=$(((_tr_mask & ~BIT) & ~DEPENDENT_BITS))
      ;;
    *) return 1 ;;
  esac
  echo $((_tr_mask + 1))
}

# edid_count <apply|restore>：需要转换的文件数
edid_count() {
  _co_mode=$1
  _co_n=0
  while IFS= read -r _co_line; do
    set -- $_co_line
    _co_name=$1
    shift
    [ -f "$TARGET_DIR/$_co_name" ] || continue
    _co_cur=$(sha "$TARGET_DIR/$_co_name")
    _co_idx=$(state_of "$_co_cur" "$@") || continue
    _co_to=$(transition "$_co_idx" "$_co_mode") || continue
    [ "$(state_hash "$_co_to" "$@")" != - ] && _co_n=$((_co_n + 1))
  done <"$LIST"
  echo $_co_n
}

# edid_switch <apply|restore>：把需要转换的文件原地（同大小）改写成目标状态。
# 返回 0 全部改完，2 无需改动，1 失败
edid_switch() {
  _sw_mode=$1
  [ "$(edid_count "$_sw_mode")" -gt 0 ] || return 2
  remount_rw || { log "switch: remount rw refused: $(grep " $MNT " /proc/mounts)"; return 1; }
  _sw_fail=0
  _sw_done=0
  while IFS= read -r _sw_line; do
    set -- $_sw_line
    _sw_name=$1
    shift
    _sw_file=$TARGET_DIR/$_sw_name
    [ -f "$_sw_file" ] || continue
    _sw_cur=$(sha "$_sw_file")
    _sw_idx=$(state_of "$_sw_cur" "$@") || continue
    _sw_to=$(transition "$_sw_idx" "$_sw_mode") || continue
    _sw_hash=$(state_hash "$_sw_to" "$@")
    [ "$_sw_hash" != - ] || continue
    _sw_src=$MODDIR/edid/s$((_sw_idx - 1))_$_sw_name
    _sw_dst=$MODDIR/edid/s$((_sw_to - 1))_$_sw_name
    cat "$_sw_dst" >"$_sw_file"
    sync
    if [ "$(sha "$_sw_file")" = "$_sw_hash" ]; then
      _sw_done=$((_sw_done + 1))
    else
      _sw_fail=$((_sw_fail + 1))
      log "switch: verify failed for $_sw_name, putting the previous content back"
      cat "$_sw_src" >"$_sw_file"
      sync
    fi
  done <"$LIST"
  remount_ro
  log "switch: changed=$_sw_done failed=$_sw_fail"
  [ "$_sw_fail" = 0 ]
}

edid_apply() { edid_switch apply; }
edid_restore() { edid_switch restore; }
