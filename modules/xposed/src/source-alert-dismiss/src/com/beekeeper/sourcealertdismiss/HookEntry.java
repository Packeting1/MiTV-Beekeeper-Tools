package com.beekeeper.sourcealertdismiss;

import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import io.github.libxposed.api.XposedModule;
import java.lang.reflect.Method;
import java.util.Collections;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

/*
 * 输入源接入提醒（SystemUI 的 AlertNotificationDialog）没有自动消失计时器，会一直停在画面上。
 * TvService 发出提醒 5 秒后，调用它自带的 cancelPossibleSourceNotification 撤销提醒，弹窗随之收起。
 */
public final class HookEntry extends XposedModule {

  private static final String TAG = "SourceAlertDismiss";
  private static final String TVSERVICE = "mitv.service";
  private static final String IMPL = "mitv.internal.TvServiceDefaultImpl";
  private static final long DISMISS_MS = 5000;

  private static final Set<String> HOOKED = Collections.synchronizedSet(new HashSet<String>());

  /** 每个信号源当前等待执行的收起任务；5 秒内再次提醒时换成新任务，重新计时。 */
  private final Map<Integer, Runnable> pending = new ConcurrentHashMap<>();

  @Override
  public void onModuleLoaded(ModuleLoadedParam param) {
    log(Log.INFO, TAG, "module loaded in " + param.getProcessName());
  }

  @Override
  public void onPackageLoaded(PackageLoadedParam param) {
    if (!TVSERVICE.equals(param.getPackageName()) || !HOOKED.add(TVSERVICE)) {
      return;
    }
    try {
      Class<?> impl = param.getDefaultClassLoader().loadClass(IMPL);
      Method send =
          impl.getDeclaredMethod("sendSourceConnectedNotification", int.class, boolean.class);
      Method cancel = impl.getDeclaredMethod("cancelPossibleSourceNotification", int.class);
      cancel.setAccessible(true);
      Handler handler = new Handler(Looper.getMainLooper());
      hook(send)
          .intercept(chain -> {
            Object result = chain.proceed();
            try {
              scheduleDismiss(handler, cancel, chain.getThisObject(), (Integer) chain.getArg(0));
            } catch (Throwable t) {
              log(Log.ERROR, TAG, "schedule failed", t);
            }
            return result;
          });
      log(Log.INFO, TAG, "hooked sendSourceConnectedNotification");
    } catch (Throwable t) {
      log(Log.ERROR, TAG, "install failed", t);
    }
  }

  private void scheduleDismiss(Handler handler, Method cancel, Object impl, int source) {
    Runnable task =
        () -> {
          pending.remove(source);
          try {
            cancel.invoke(impl, source);
          } catch (Throwable t) {
            log(Log.ERROR, TAG, "dismiss failed for source=" + source, t);
          }
        };
    Runnable prev = pending.put(source, task);
    if (prev != null) {
      handler.removeCallbacks(prev);
    }
    handler.postDelayed(task, DISMISS_MS);
  }
}
