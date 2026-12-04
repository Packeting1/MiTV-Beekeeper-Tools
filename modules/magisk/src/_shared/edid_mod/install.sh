#!/system/bin/sh
# 旧格式安装脚本：print_modname 留空，Magisk 不显示模块名和作者横幅。

SKIPMOUNT=true
PROPFILE=false
POSTFSDATA=true
LATESTARTSERVICE=true

print_modname() {
  :
}

on_install() {
  if [ "$(getprop ro.product.name)" != "beekeeper" ]; then
    abort "! 不支持此设备"
  fi
  mkdir -p "$MODPATH/edid" || abort "! 创建目录失败"
  for f in "$TMPDIR/edid_lib.sh" "$TMPDIR/edid_cfg.sh" "$TMPDIR/common/edid_lib.sh" "$TMPDIR/common/edid_cfg.sh"; do
    [ -f "$f" ] && cp -af "$f" "$MODPATH/"
  done
  [ -f "$MODPATH/edid_lib.sh" ] && [ -f "$MODPATH/edid_cfg.sh" ] || abort "! 复制文件失败"
  for f in "$TMPDIR"/s*_GPro_* "$TMPDIR"/common/s*_GPro_* "$TMPDIR/list" "$TMPDIR"/common/list; do
    [ -f "$f" ] || continue
    cp -af "$f" "$MODPATH/edid/" || abort "! 复制文件失败"
  done
  [ -f "$MODPATH/edid/list" ] || abort "! 复制文件失败"
  EDID_MODDIR="$MODPATH"
  . "$MODPATH/edid_lib.sh"
  edid_apply
  case $? in
    0) ui_print "- EDID 已写入，请重启电视，并让 Windows 重新读取 EDID（重新插拔线或重启电脑）" ;;
    2) ui_print "- EDID 已经是修改后的版本，或与已知原文件不同，已跳过" ;;
    *) ui_print "- 写入失败，模块已安装，开机时会自动重试。日志: $LOG" ;;
  esac
}

set_permissions() {
  set_perm_recursive "$MODPATH" 0 0 0755 0644
  set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
  set_perm "$MODPATH/service.sh" 0 0 0755
  set_perm "$MODPATH/uninstall.sh" 0 0 0755
}
