package com.beekeeper.sourcealertdismiss;

import android.os.Handler;
import android.util.Log;
import io.github.libxposed.api.XposedModule;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;

/*
 * 输入源接入提醒弹窗出现 5 秒后自动收起。
 *
 * TvService (mitv.service) 在 SourceListener.onSourceConnected 时调用
 * TvServiceDefaultImpl.sendSourceConnectedNotification(source, notify) 发送 category=2 通知；
 * SystemUI 的 AlertNotificationDialog 没有自动消失计时器，默认会一直停留在屏幕上。
 * 这里在通知发出 5 秒后调用 TvServiceDefaultImpl.cancelPossibleSourceNotification(source)
 * 触发 SystemUI 的 onRemoveNotification 将弹窗收起。
 */
public final class HookEntry extends XposedModule {

  private static final String TAG = "SourceAlertDismiss";
  private static final String TARGET_PKG = "mitv.service";
  private static final String IMPL_CLASS = "mitv.internal.TvServiceDefaultImpl";
  private static final long DISMISS_MS = 5000L;

  private static final Set<String> HOOKED = Collections.synchronizedSet(new HashSet<>());
  private final Map<Integer, Runnable> pending = Collections.synchronizedMap(new HashMap<>());

  private Method cancelSource;
  private Method getSourceId;
  private Field handlerField;
  private Field notifManagerField;

  @Override
  public void onModuleLoaded(ModuleLoadedParam param) {
    log(Log.INFO, TAG, "module loaded in " + param.getProcessName());
  }

  @Override
  public void onPackageLoaded(PackageLoadedParam param) {
    if (!TARGET_PKG.equals(param.getPackageName()) || !HOOKED.add(TARGET_PKG)) {
      return;
    }
    try {
      Class<?> implClass = param.getDefaultClassLoader().loadClass(IMPL_CLASS);
      cancelSource = findDeclaredMethod(implClass, "cancelPossibleSourceNotification", int.class);
      getSourceId = findDeclaredMethod(implClass, "getSourceNotificationId", int.class);
      handlerField = findField(implClass, "mHandler");
      notifManagerField = findField(implClass, "mMiTvNotificationManager");

      Method sendMethod =
          findDeclaredMethod(
              implClass, "sendSourceConnectedNotification", int.class, boolean.class);
      if (sendMethod == null) {
        log(Log.ERROR, TAG, "sendSourceConnectedNotification(int, boolean) not found");
        return;
      }

      hook(sendMethod)
          .intercept(
              chain -> {
                Object result = chain.proceed();
                try {
                  Object impl = chain.getThisObject();
                  int source = (Integer) chain.getArg(0);
                  boolean willNotify = (Boolean) chain.getArg(1);
                  if (willNotify && impl != null) {
                    scheduleDismiss(impl, source);
                  }
                } catch (Throwable t) {
                  log(Log.ERROR, TAG, "failed to schedule auto-dismiss", t);
                }
                return result;
              });
      log(Log.INFO, TAG, "hooked sendSourceConnectedNotification");
    } catch (Throwable t) {
      log(Log.ERROR, TAG, "install failed", t);
    }
  }

  private void scheduleDismiss(Object impl, int source) {
    Handler handler = getHandler(impl);
    Runnable task =
        () -> {
          pending.remove(source);
          dismiss(impl, source);
        };
    if (handler != null) {
      Runnable prev = pending.put(source, task);
      if (prev != null) {
        handler.removeCallbacks(prev);
      }
      handler.postDelayed(task, DISMISS_MS);
    } else {
      Thread th =
          new Thread(
              () -> {
                try {
                  Thread.sleep(DISMISS_MS);
                } catch (InterruptedException ignored) {
                  Thread.currentThread().interrupt();
                  return;
                }
                dismiss(impl, source);
              },
              "source-alert-dismiss");
      th.setDaemon(true);
      th.start();
    }
    log(Log.INFO, TAG, "scheduled auto-dismiss in " + DISMISS_MS + "ms for source=" + source);
  }

  private void dismiss(Object impl, int source) {
    if (cancelSource != null) {
      try {
        cancelSource.invoke(impl, source);
        log(Log.INFO, TAG, "auto-dismissed source=" + source);
        return;
      } catch (Throwable t) {
        log(Log.WARN, TAG, "cancelPossibleSourceNotification failed, trying fallback", t);
      }
    }
    try {
      Object mgr = notifManagerField != null ? notifManagerField.get(impl) : null;
      int id = getSourceId != null ? (Integer) getSourceId.invoke(impl, source) : -1;
      if (mgr != null && id != -1) {
        Method cancel = mgr.getClass().getMethod("cancel", int.class);
        cancel.invoke(mgr, id);
        log(Log.INFO, TAG, "auto-dismissed source=" + source + " id=" + id + " (fallback)");
      }
    } catch (Throwable t) {
      log(Log.ERROR, TAG, "auto-dismiss failed for source=" + source, t);
    }
  }

  private Handler getHandler(Object impl) {
    if (handlerField == null) {
      return null;
    }
    try {
      return (Handler) handlerField.get(impl);
    } catch (Throwable t) {
      log(Log.WARN, TAG, "cannot read mHandler", t);
      return null;
    }
  }

  private static Method findDeclaredMethod(Class<?> cls, String name, Class<?>... params) {
    for (Class<?> c = cls; c != null; c = c.getSuperclass()) {
      try {
        Method m = c.getDeclaredMethod(name, params);
        m.setAccessible(true);
        return m;
      } catch (NoSuchMethodException ignored) {
      }
    }
    return null;
  }

  private static Field findField(Class<?> cls, String name) {
    for (Class<?> c = cls; c != null; c = c.getSuperclass()) {
      try {
        Field f = c.getDeclaredField(name);
        f.setAccessible(true);
        return f;
      } catch (NoSuchFieldException ignored) {
      }
    }
    return null;
  }
}
