package com.beekeeper.slim;

import static com.beekeeper.slim.Catalog.*;
import static com.beekeeper.slim.Shell.*;

import android.content.DialogInterface;
import java.util.ArrayList;
import java.util.List;

/** 点“应用”后：汇总勾选变化、确认、生成并执行 root 脚本。 */
final class ApplyRunner extends Part {

  ApplyRunner(MainActivity a) {
    super(a);
  }

  boolean needsRepair(Group g) {
    if (!g.box.isChecked()) return false;
    if (g.kind == KIND_DB) return dbState() == DB_SYSTEM;
    if (g.kind == KIND_APK) return state(g.pkgs[0]) == DISABLED || a.ls.needsFix(g.pkgs[0]);
    if (g.kind != KIND_MOD || !modInstalled(g)) return false;
    return a.modDisabled.contains(g.modId)
        || g.companion != null && (state(g.pkgs[0]) != ENABLED || a.ls.needsFix(g.pkgs[0]));
  }

  void confirmApply() {
    final List<String> toDisable = new ArrayList<String>();
    final List<String> toEnable = new ArrayList<String>();
    for (Group g : a.GROUPS) {
      if (g.kind != KIND_PKGS || g.box.isChecked() == g.shown) continue;
      for (String p : g.pkgs) {
        int s = state(p);
        if (g.box.isChecked() && s == ENABLED) toDisable.add(p);
        if (!g.box.isChecked() && s == DISABLED) toEnable.add(p);
      }
    }
    boolean dbWant = groupOfKind(KIND_DB).box.isChecked();
    int dbSt = dbState();
    final boolean dbOn = dbWant && dbSt != DB_ACTIVE && dbSt != DB_PENDING;
    final boolean dbOff = !dbWant && (dbSt == DB_ACTIVE || dbSt == DB_SYSTEM || dbSt == DB_PENDING);
    boolean nhWant = dbWant && groupOfKind(KIND_NOHOME).box.isChecked();
    boolean nhCur = state(STOCK_HOME_PKG) == DISABLED;
    final boolean nhOn = nhWant && !nhCur && noHomeReady();
    final boolean nhOff = !nhWant && nhCur;
    final List<Group> modOn = new ArrayList<Group>();
    final List<Group> modOff = new ArrayList<Group>();
    // 顺序沿用 GROUPS：FreeSync/VRR 必须排在 FreeSync HDR 前，后者依赖它补的 AMD VSDB。
    for (Group g : a.GROUPS) {
      if (g.kind == KIND_APK) {
        boolean inst = state(g.pkgs[0]) != MISSING;
        if (g.box.isChecked() && (!inst || needsRepair(g))) modOn.add(g);
        if (!g.box.isChecked() && inst) modOff.add(g);
        continue;
      }
      if (g.kind != KIND_MOD || a.modPresent == null) continue;
      boolean want = g.box.isChecked(), cur = modInstalled(g);
      if (want && (!cur || needsRepair(g))) modOn.add(g);
      if (!want && cur) modOff.add(g);
    }
    if (toDisable.isEmpty()
        && toEnable.isEmpty()
        && !dbOn
        && !dbOff
        && !nhOn
        && !nhOff
        && modOn.isEmpty()
        && modOff.isEmpty()) {
      showResult("没有需要修改的项目。");
      return;
    }
    StringBuilder msg = new StringBuilder();
    if (!toDisable.isEmpty()) msg.append("将禁用 ").append(toDisable.size()).append(" 个应用\n");
    if (!toEnable.isEmpty()) msg.append("将恢复 ").append(toEnable.size()).append(" 个应用\n");
    if (dbOn) msg.append("将安装 Aerial 桌面并设为默认桌面（需重启电视）\n");
    if (dbOff) msg.append("将恢复系统桌面，并移除 Aerial 桌面（重启后 Aerial 消失）\n");
    if (nhOn) msg.append("将禁用系统桌面（有风险）\n");
    if (nhOff) msg.append("将重新启用系统桌面\n");
    for (Group g : modOn) {
      boolean fixOnly = g.kind == KIND_APK && state(g.pkgs[0]) != MISSING;
      msg.append(g.kind != KIND_APK ? "将启用：" : fixOnly ? "将在 Xposed 启用：" : "将安装并在 Xposed 启用：")
          .append(g.title)
          .append("\n");
    }
    for (Group g : modOff)
      msg.append(g.kind == KIND_APK ? "将卸载：" : "将关闭：").append(g.title).append("\n");
    msg.append("\n确定继续吗？");
    new Dlg.Builder(a)
        .setTitle("确认")
        .setMessage(Ui.tagged(msg.toString(), a.GROUPS))
        .setPositiveButton(
            "确定",
            new DialogInterface.OnClickListener() {
              public void onClick(DialogInterface d, int w) {
                runApply(toDisable, toEnable, dbOn, dbOff, nhOn, nhOff, modOn, modOff);
              }
            })
        .setNegativeButton("取消", null)
        .show();
  }

  /** 安装后用 Vector 的 cli 启用模块并补全作用域，立即生效，不用重启。cli 对不存在的模块也报成功，所以最后再核对状态。 */
  String installApkScript(String pkg, String asset) throws Exception {
    String apk = copyAsset(asset);
    StringBuilder b = new StringBuilder();
    b.append(cleanupFile(apk));
    b.append("pm install -r ").append(quote(apk)).append("\n");
    b.append("pm enable ").append(pkg).append("\n");
    b.append("C=\"timeout 15 sh /data/adb/modules/zygisk_vector/cli\"\n");
    b.append("i=0\n");
    String pattern = pkg.replace(".", "\\.");
    b.append("until $C modules ls 2>/dev/null | grep -q '^").append(pattern).append(" '; do\n");
    b.append("  i=$((i + 1)); [ $i -ge 10 ] && break; sleep 1\n");
    b.append("done\n");
    b.append("$C modules enable ").append(pkg).append(" >/dev/null 2>&1\n");
    String[] scopes = LS_SCOPES.get(pkg);
    if (scopes != null) {
      b.append("$C scope add ").append(pkg);
      for (String s : scopes) b.append(' ').append(s).append("/0");
      b.append(" >/dev/null 2>&1\n");
    }
    b.append("L=$($C modules ls)\n");
    b.append("echo \"$L\" | grep -q '^")
        .append(pattern)
        .append(" .* enabled' || { echo 'Failure: 模块未能在 Xposed 中启用'; return 1; }\n");
    if (scopes != null) {
      b.append("S=$($C scope ls ").append(pkg).append(")\n");
      for (String s : scopes) {
        b.append("echo \"$S\" | grep -qE '(^|[^[:alnum:]_.])")
            .append(s.replace(".", "\\."))
            .append("(/0|[^[:alnum:]_.]|$)' || { echo 'Failure: Xposed 作用域缺 ")
            .append(s)
            .append("'; return 1; }\n");
      }
    }
    return b.toString();
  }

  static String quote(String value) {
    return "'" + value.replace("'", "'\\''") + "'";
  }

  static String cleanupFile(String file) {
    return "trap " + quote("rm -f " + quote(file)) + " EXIT\n";
  }

  /** Xposed 模块的作用域含常驻进程（系统进程、保持后台的播放器）：这些进程只有重启电视才会重新加载。 */
  static boolean inSystemProcess(Group g) {
    String[] scopes = g.kind == KIND_APK ? LS_SCOPES.get(g.pkgs[0]) : null;
    if (scopes != null) {
      for (String s : scopes) {
        if (s.equals("system")
            || s.equals("mitv.service")
            || s.equals("com.mediatek.tv.service")
            || s.equals("com.mediatek.tvinput")
            || s.equals("com.xiaomi.mitv.smartshare")
            || s.equals("com.xiaomi.mitv.tvplayer")) {
          return true;
        }
      }
    }
    return false;
  }

  /** 每个步骤在 root 脚本里的包装：先报“正在…”，结束后只输出一行成功或失败，原始输出不外泄。 */
  private static final String STEP =
      "FAIL=\n"
          + "step() {\n"
          + "  echo \"@@RUN|$1 $2\"\n"
          + "  o=$(set -e; \"$4\" 2>&1)\n"
          + "  rc=$?\n"
          + "  case \"$o\" in\n"
          + "    *Failure*|*Error*|*Exception*|*\"Installation failed\"*) rc=1;;\n"
          + "  esac\n"
          + "  if [ \"$rc\" -ne 0 ]; then\n"
          + "    FAIL=1\n"
          + "    m=$(printf '%s' \"$o\" | grep -v '^$' | tail -n 2 | tr '\\n' ' ')\n"
          + "    echo \"@@FAIL|$1|${m:-退出码 $rc}\"\n"
          + "  else\n"
          + "      m=$(printf '%s\\n' \"$o\" | sed -n 's/^@@MSG //p' | tail -n 1)\n"
          + "      echo \"@@OK|$1|${m:-$3}\"\n"
          + "  fi\n"
          + "}\n";

  private int steps;

  /** 本次 runSteps 成功后不再询问，直接重启（环境迁移用）。 */
  boolean autoReboot;

  StringBuilder newScript() {
    steps = 0;
    return new StringBuilder(STEP);
  }

  void step(StringBuilder script, String label, String run, String done, String body) {
    steps++;
    script.append("s").append(steps).append("() {\n").append(body).append("}\n");
    script
        .append("step '")
        .append(label)
        .append("' '")
        .append(run)
        .append("' '")
        .append(done)
        .append("' s")
        .append(steps)
        .append("\n");
  }

  void runApply(
      final List<String> toDisable,
      final List<String> toEnable,
      final boolean dbOn,
      final boolean dbOff,
      final boolean nhOn,
      final boolean nhOff,
      final List<Group> modOn,
      final List<Group> modOff) {
    final Progress pg = new Progress(a);
    pg.waiting("正在执行……");
    final Dlg progress =
        new Dlg.Builder(a).setTitle("正在执行").setView(pg.box).setCancelable(false).show();
    new Thread(
            new Runnable() {
              public void run() {
                final StringBuilder script = newScript();
                String err = null;
                if (!toDisable.isEmpty()) {
                  StringBuilder b = new StringBuilder();
                  for (String p : toDisable) {
                    b.append("pm disable-user --user 0 ").append(p).append("\n");
                    b.append("am force-stop ").append(p).append("\n");
                  }
                  step(script, "已选应用", "正在禁用", "已禁用 " + toDisable.size() + " 个", b.toString());
                }
                if (!toEnable.isEmpty()) {
                  StringBuilder b = new StringBuilder();
                  for (String p : toEnable) b.append("pm enable ").append(p).append("\n");
                  step(script, "已选应用", "正在恢复", "已恢复 " + toEnable.size() + " 个", b.toString());
                }
                if (dbOn) {
                  try {
                    String apk = copyAsset("aerial.apk");
                    step(script, "Aerial 桌面", "正在安装", "已安装", aerialScript(apk));
                  } catch (Exception e) {
                    err = (err == null ? "" : err) + "无法读取内置的 Aerial 安装包：" + e + "\n";
                  }
                }
                if (nhOn && err == null) {
                  step(script, "系统桌面", "正在禁用", "已禁用", noHomeScript());
                }
                if (nhOff || dbOff) {
                  step(script, "系统桌面", "正在恢复", "已恢复", "pm enable " + STOCK_HOME_PKG + "\n");
                }
                if (dbOff) {
                  step(
                      script,
                      "Aerial 桌面",
                      "正在移除",
                      "已移除，重启后消失",
                      "cmd package set-home-activity "
                          + STOCK_HOME_COMP
                          + "\nrm -rf /data/adb/modules/"
                          + DB_MODULE
                          + "\n");
                }
                for (Group g : modOn) {
                  if (g.kind == KIND_APK) {
                    try {
                      boolean fresh = state(g.pkgs[0]) == MISSING;
                      step(
                          script,
                          g.title,
                          fresh ? "正在安装" : "正在启用",
                          fresh ? "已安装" : "已启用",
                          installApkScript(g.pkgs[0], g.asset));
                    } catch (Exception e) {
                      err = (err == null ? "" : err) + "无法读取内置安装包 " + g.asset + "：" + e + "\n";
                    }
                    continue;
                  }
                  if (g.zygisk) {
                    step(script, g.title, "正在开启", "已开启，重启后生效", zygiskScript(1));
                    continue;
                  }
                  if (g.companion != null) {
                    try {
                      step(
                          script,
                          g.title + " 配套 APK",
                          "正在安装",
                          "已安装",
                          installApkScript(g.pkgs[0], g.companion));
                    } catch (Exception e) {
                      err = (err == null ? "" : err) + "无法读取内置安装包 " + g.companion + "：" + e + "\n";
                    }
                  }
                  try {
                    step(script, g.title, "正在安装", "已安装，重启后生效", installModScript(g));
                  } catch (Exception e) {
                    err = (err == null ? "" : err) + "无法读取内置模块 " + g.asset + "：" + e + "\n";
                  }
                }
                for (Group g : modOff) {
                  StringBuilder b = new StringBuilder();
                  if (g.kind == KIND_APK) {
                    b.append("pm uninstall ").append(g.pkgs[0]).append("\n");
                    // 钩子重启前仍在运行，清掉配置才能立即恢复语音键
                    if (VoiceKey.MODULE.equals(g.pkgs[0])) {
                      b.append("settings delete global voicekeymap\n");
                    }
                    step(script, g.title, "正在卸载", "已卸载", b.toString());
                    continue;
                  }
                  if (g.zygisk) {
                    step(script, g.title, "正在关闭", "已关闭，重启后生效", zygiskScript(0));
                    continue;
                  }
                  if (g.companion != null) {
                    step(
                        script,
                        g.title + " 配套 APK",
                        "正在卸载",
                        "已卸载",
                        "pm uninstall " + g.pkgs[0] + "\n");
                  }
                  step(script, g.title, "正在关闭", "已关闭", removeModScript(g.modId));
                }
                boolean modReboot = false, apkOn = false;
                for (Group g : modOn) {
                  if (g.kind == KIND_MOD) modReboot = true;
                  else apkOn = true;
                }
                for (Group g : modOff) if (g.kind == KIND_MOD) modReboot = true;
                boolean sysApk = false;
                for (Group g : modOn) sysApk |= inSystemProcess(g);
                for (Group g : modOff) sysApk |= inSystemProcess(g);
                final boolean needReboot = dbOn || dbOff || modReboot || sysApk;
                runSteps(script, err, pg, progress, needReboot, apkOn && !needReboot);
              }
            },
            "slim-apply")
        .start();
  }

  static String removeModScript(String id) {
    return "rm -rf /data/adb/modules_update/"
        + id
        + "\nif [ -d /data/adb/modules/"
        + id
        + " ]; then\n  touch /data/adb/modules/"
        + id
        + "/remove\n  echo '@@MSG 已关闭，重启后生效'\n"
        + "else echo '@@MSG 已移除'; fi\n";
  }

  /** 清除已安装及暂存更新的停用、移除标记；保留暂存更新的内容。 */
  String installModScript(Group g) throws Exception {
    String zip = copyAsset(g.asset);
    StringBuilder b = new StringBuilder();
    b.append(cleanupFile(zip));
    b.append("if [ -d /data/adb/modules/").append(g.modId).append(" ]; then\n");
    b.append("  echo '@@MSG 已启用，重启后生效'\n");
    b.append("else magisk --install-module ").append(quote(zip)).append("; fi\n");
    for (String dir : new String[] {"/data/adb/modules/", "/data/adb/modules_update/"}) {
      b.append("rm -f ").append(dir).append(g.modId).append("/remove ");
      b.append(dir).append(g.modId).append("/disable\n");
    }
    b.append("[ -f /data/adb/modules/").append(g.modId).append("/module.prop ] || ");
    b.append("[ -f /data/adb/modules_update/").append(g.modId).append("/module.prop ]\n");
    return b.toString();
  }

  static String zygiskScript(int on) {
    return "magisk --sqlite \"REPLACE INTO settings (key,value) VALUES('zygisk',"
        + on
        + ")\"\nZ=$(magisk --sqlite \"SELECT value FROM settings WHERE key='zygisk'\")\n"
        + "[ \"$Z\" = value="
        + on
        + " ] || { echo 'Failure: Magisk Zygisk 设置未生效'; return 1; }\n";
  }

  private static String aerialScript(String apk) {
    StringBuilder b = new StringBuilder();
    b.append(cleanupFile(apk));
    // 系统拒绝把非系统应用设为默认桌面：用 Magisk 模块把 Aerial 放进 /system/app，重启后生效
    b.append("rm -rf /data/adb/modules/").append(OLD_DB_MODULE).append("\n");
    b.append("PKG=").append(DB_PKG).append("\n");
    b.append("MD=/data/adb/modules/").append(DB_MODULE).append("\n");
    b.append("if [ -d $MD ] && pm list packages -s | grep -q \"package:$PKG\\$\"; then\n");
    b.append("  cmd package set-home-activity --user 0 ").append(DB_COMP).append("\n");
    b.append("  echo '@@MSG 已设为默认桌面'\n");
    b.append("else\n");
    b.append("  rm -rf $MD /data/local/tmp/dbx\n");
    b.append("  mkdir -p $MD/system/app/Aerial/lib/arm64 /data/local/tmp/dbx\n");
    b.append("  cp ").append(apk).append(" $MD/system/app/Aerial/Aerial.apk\n");
    b.append("  unzip -o ").append(apk).append(" -d /data/local/tmp/dbx\n");
    b.append("  cp /data/local/tmp/dbx/lib/arm64-v8a/*.so $MD/system/app/Aerial/lib/arm64/\n");
    b.append("  rm -rf /data/local/tmp/dbx\n");
    b.append(
        "  printf 'id=beekeeper_aerial\\n"
            + "name=Aerial Launcher\\n"
            + "version=2026.10.28\\n"
            + "versionCode=20261028\\n"
            + "author=酷安@pkkka\\n"
            + "description=Installs Aerial as a system app and sets it as the default home.\\n"
            + "' > $MD/module.prop\n");
    b.append("  cat > $MD/service.sh <<'SVCEOF'\n");
    b.append("#!/system/bin/sh\n");
    b.append("until [ \"$(getprop sys.boot_completed)\" = 1 ]; do sleep 3; done\n");
    b.append("sleep 10\n");
    b.append("P=").append(DB_PKG).append("\n");
    b.append(
        "for p in WRITE_SECURE_SETTINGS ACCESS_FINE_LOCATION; do pm grant $P"
            + " android.permission.$p; done\n");
    b.append("cmd package set-home-activity --user 0 ").append(DB_COMP).append("\n");
    b.append("SVCEOF\n");
    b.append("  chmod -R a+rX $MD; chmod 755 $MD/service.sh\n");
    b.append(
        "  if pm list packages -3 | grep -q \"package:$PKG\\$\"; then pm uninstall $PKG; fi\n");
    b.append("  echo '@@MSG 已安装，重启后设为默认桌面'\n");
    b.append("fi\n");
    return b.toString();
  }

  private static String noHomeScript() {
    // 先确认 Aerial 是系统应用；禁用后再确认默认桌面确实落到 Aerial，否则立刻恢复系统桌面。
    StringBuilder b = new StringBuilder();
    b.append("if pm list packages -s | grep -q \"package:").append(DB_PKG).append("\\$\"; then\n");
    b.append("  pm disable-user --user 0 ").append(STOCK_HOME_PKG).append("\n");
    b.append(
        "  H=$(cmd package resolve-activity --brief -a android.intent.action.MAIN"
            + " -c android.intent.category.HOME | tail -1)\n");
    b.append("  case \"$H\" in\n");
    b.append("    ")
        .append(DB_PKG)
        .append("/*) am force-stop ")
        .append(STOCK_HOME_PKG)
        .append("; echo '@@MSG 已禁用';;\n");
    b.append("    *) pm enable ")
        .append(STOCK_HOME_PKG)
        .append("; echo 'Failure: 默认桌面不是 Aerial，已自动恢复系统桌面'; return 1;;\n");
    b.append("  esac\n");
    b.append("else echo 'Failure: Aerial 桌面还不是系统应用，已跳过'; return 1; fi\n");
    return b.toString();
  }

  static boolean stepsComplete(String out, int total) {
    if (out == null || total == 0) return false;
    int ran = 0, finished = 0, ended = 0;
    for (String l : out.split("\n")) {
      if (l.startsWith("@@RUN|")) ran++;
      if (l.startsWith("@@OK|") || l.startsWith("@@FAIL|")) finished++;
      if (l.equals("@@END|" + total)) ended++;
    }
    return ran == total && finished == total && ended == 1;
  }

  /** 在工作线程里执行步骤脚本，实时刷新进度，结束后弹出每项一行的结果（需要重启时带重启按钮）。 */
  void runSteps(
      StringBuilder script,
      String err,
      final Progress pg,
      final Dlg progress,
      final boolean needReboot,
      boolean lateLoad) {
    final int total = steps;
    final int[] done = {0};
    script.append("echo '@@END|").append(total).append("'\n[ -z \"$FAIL\" ]\n");
    final Shell.Result result =
        suResult(
            script.toString(),
            new Shell.Lines() {
              public void line(String l) {
                if (!l.startsWith("@@RUN|")) return;
                final CharSequence t = Ui.tagged(l.substring(6) + "……", a.GROUPS);
                final String title = "正在执行（" + ++done[0] + "/" + total + "）";
                main.post(
                    new Runnable() {
                      public void run() {
                        pg.waiting(t);
                        progress.setTitle(title);
                      }
                    });
              }
            });
    final String out = result == null ? null : result.out;
    final StringBuilder sum = new StringBuilder(err == null ? "" : err);
    boolean good = err == null && result != null && result.rc == 0;
    if (out == null) {
      sum.append("无法使用 root，可能没有授予 root。\n");
      good = false;
    } else {
      for (String l : out.split("\n")) {
        boolean fail = l.startsWith("@@FAIL|");
        if (!fail && !l.startsWith("@@OK|")) continue;
        String[] f = l.substring(fail ? 7 : 5).split("\\|", 2);
        String detail = f.length > 1 ? f[1].trim() : "";
        sum.append(f[0]).append("：");
        if (fail) {
          good = false;
          sum.append("失败").append(detail.isEmpty() ? "" : "（" + detail + "）");
        } else {
          sum.append(detail.isEmpty() ? "完成" : detail);
        }
        sum.append("\n");
      }
      if (!stepsComplete(out, total)) {
        sum.append("执行未完整结束，部分步骤可能已执行，请刷新状态后重试。\n");
        good = false;
      } else if (result.rc != 0 && !out.contains("@@FAIL|")) {
        sum.append("执行失败，脚本返回 ").append(result.rc).append("。\n");
      }
    }
    if (lateLoad && good) sum.append("\nXposed 模块将在目标应用下次启动时生效。");
    final String text = sum.toString().trim();
    final boolean ok = good;
    main.post(
        new Runnable() {
          public void run() {
            if (progress.isShowing()) progress.dismiss();
            if (autoReboot && ok) a.showResultAutoReboot(text);
            else if (needReboot && ok) a.showResultReboot(text);
            else showResult(autoReboot ? "迁移失败" : "执行结果", text);
            autoReboot = false;
            refresh();
          }
        });
  }
}
