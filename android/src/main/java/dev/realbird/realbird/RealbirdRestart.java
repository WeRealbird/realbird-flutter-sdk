package dev.realbird.realbird;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.AlarmManager;
import android.app.Application;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.media.AudioManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.os.SystemClock;
import android.system.ErrnoException;
import android.system.Os;
import android.system.StructStat;
import android.util.Log;
import java.io.File;

/**
 * Restarts the app while nobody uses it, so that a patch downloaded or withdrawn since it
 * started takes effect without the user closing it (realbird.yaml: restart_in_background).
 *
 * <p>When the last screen of the app goes to the background and the Dart code to run has
 * changed since the process started, an inexact alarm that never wakes the device is set
 * for the delay Dart wrote in boot/restart. When it rings, the process ends only if the app
 * is still in the background, Android counts the process as cached (no screen, no service,
 * nothing the user would notice), and no audio is playing. The next time the user opens the
 * app, Android starts it again on the new code, as after reclaiming its memory. Opening the
 * app cancels the alarm; when the app is busy, the alarm is set again for later.
 *
 * <p>An alarm rather than a timer: from Android 14, a cached process is frozen seconds after
 * it becomes cached, and its timers stop. The alarm's broadcast wakes it.
 */
final class RealbirdRestart implements Application.ActivityLifecycleCallbacks {
  private static final String TAG = "Realbird";

  /** Lets Android finish delivering the alarm and count the process as cached again. */
  private static final long SETTLE_MS = 2000;

  private static RealbirdRestart instance;

  private final Context context;
  private final File library;
  private final File setting;
  private final String startedWith;
  private final Handler handler = new Handler(Looper.getMainLooper());
  private int started;
  private long backgroundSince = -1;
  private boolean scheduled;

  private RealbirdRestart(Context context, File boot) {
    this.context = context;
    this.library = new File(boot, "libapp.so");
    this.setting = new File(boot, "restart");
    this.startedWith = identity(library);
  }

  /** Called once the loader has chosen the code this process runs. */
  static void watch(Application application, File boot) {
    if (instance != null) {
      return;
    }
    instance = new RealbirdRestart(application, boot);
    application.registerActivityLifecycleCallbacks(instance);
  }

  /** The alarm rang. In a process started to deliver it, nothing is waiting. */
  static void onAlarm() {
    RealbirdRestart restart = instance;
    if (restart != null) {
      restart.handler.postDelayed(restart::tryRestart, SETTLE_MS);
    }
  }

  @Override
  public void onActivityStarted(Activity activity) {
    if (started++ == 0) {
      backgroundSince = -1;
      cancel();
    }
  }

  @Override
  public void onActivityStopped(Activity activity) {
    if (started > 0) {
      started--;
    }
    if (started == 0 && !activity.isChangingConfigurations()) {
      backgroundSince = SystemClock.elapsedRealtime();
      schedule();
    }
  }

  private void tryRestart() {
    scheduled = false;
    long delay = delay();
    if (started > 0 || backgroundSince < 0 || delay < 0 || !changed()) {
      return;
    }
    if (SystemClock.elapsedRealtime() - backgroundSince < delay || busy()) {
      schedule();
      return;
    }
    Log.i(TAG, "Restarting in the background to run the new patch.");
    Process.killProcess(Process.myPid());
  }

  private void schedule() {
    long delay = delay();
    if (delay < 0 || !changed()) {
      return;
    }
    try {
      AlarmManager alarms = (AlarmManager) context.getSystemService(Context.ALARM_SERVICE);
      alarms.set(AlarmManager.ELAPSED_REALTIME, SystemClock.elapsedRealtime() + delay, alarm());
      scheduled = true;
    } catch (RuntimeException e) {
      // The patch applies at the next start anyway.
      Log.w(TAG, "Cannot schedule the restart.", e);
    }
  }

  private void cancel() {
    if (!scheduled) {
      return;
    }
    scheduled = false;
    try {
      ((AlarmManager) context.getSystemService(Context.ALARM_SERVICE)).cancel(alarm());
    } catch (RuntimeException ignored) {
      // tryRestart checks again that the app is in the background.
    }
  }

  private PendingIntent alarm() {
    Intent intent = new Intent(context, RealbirdRestartReceiver.class);
    return PendingIntent.getBroadcast(
        context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
  }

  /** Whether ending the process now would interrupt something: Android's own judgment. */
  private boolean busy() {
    ActivityManager.RunningAppProcessInfo info = new ActivityManager.RunningAppProcessInfo();
    ActivityManager.getMyMemoryState(info);
    if (info.importance < ActivityManager.RunningAppProcessInfo.IMPORTANCE_CACHED) {
      Log.d(TAG, "Restart put off: the app is in use (importance " + info.importance + ").");
      return true;
    }
    AudioManager audio = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
    if (audio != null && audio.isMusicActive()) {
      Log.d(TAG, "Restart put off: audio is playing.");
      return true;
    }
    return false;
  }

  /** The delay set by Dart, in milliseconds, or -1 when the restart is off. */
  private long delay() {
    String text = RealbirdInitProvider.read(setting);
    if (text == null) {
      return -1;
    }
    try {
      long delay = Long.parseLong(text.trim());
      return delay < 0 ? -1 : delay;
    } catch (NumberFormatException e) {
      return -1;
    }
  }

  /** Whether the code the next start would run differs from the code running now. */
  private boolean changed() {
    return !identity(library).equals(startedWith);
  }

  /** The installer replaces the library by a rename: a new patch is a new file. */
  private static String identity(File file) {
    try {
      StructStat stat = Os.stat(file.getPath());
      return stat.st_ino + ":" + stat.st_size + ":" + stat.st_mtime;
    } catch (ErrnoException e) {
      return "none";
    }
  }

  @Override
  public void onActivityCreated(Activity activity, Bundle state) {}

  @Override
  public void onActivityResumed(Activity activity) {}

  @Override
  public void onActivityPaused(Activity activity) {}

  @Override
  public void onActivitySaveInstanceState(Activity activity, Bundle state) {}

  @Override
  public void onActivityDestroyed(Activity activity) {}
}
