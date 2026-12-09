package dev.realbird.realbird;

import android.app.Activity;
import android.app.Application;
import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.util.Log;
import io.flutter.FlutterInjector;
import io.flutter.embedding.engine.loader.FlutterLoader;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;

/**
 * Chooses, before the Flutter engine starts, the compiled Dart code the app runs: the patch
 * the Dart side of the SDK verified and stored, or the release when there is none.
 *
 * <p>Files, under files/realbird/boot (written by AndroidPatchInstaller in Dart):
 *
 * <ul>
 *   <li>libapp.so: the patched Dart code;
 *   <li>apk: when the app was last installed, so a patch never outlives its release;
 *   <li>pending: screens opened with the patch that Dart has not confirmed yet;
 *   <li>failed: the patch was set aside after crashing, for Dart to report.
 * </ul>
 *
 * <p>Nothing here can stop the app from starting: on any error, it runs the release.
 */
public class RealbirdInitProvider extends ContentProvider {
  private static final String TAG = "Realbird";
  private static final int MAX_UNCONFIRMED_STARTS = 2;

  @Override
  public boolean onCreate() {
    try {
      Context context = getContext();
      if (context != null && isMainProcess(context)) {
        start(context.getApplicationContext());
      }
    } catch (Throwable error) {
      Log.e(TAG, "Patch ignored, starting on the release.", error);
    }
    return true;
  }

  private static void start(Context context) throws Exception {
    File boot = new File(context.getFilesDir(), "realbird/boot");
    File library = new File(boot, "libapp.so");
    File apk = new File(boot, "apk");
    final File pending = new File(boot, "pending");

    // A patch belongs to one build of the app. After a store update or a reinstall, drop it.
    String installed =
        Long.toString(
            context.getPackageManager().getPackageInfo(context.getPackageName(), 0).lastUpdateTime);
    String known = read(apk);
    if (!installed.equals(known)) {
      if (known != null) {
        library.delete();
        pending.delete();
      }
      if (boot.isDirectory() || boot.mkdirs()) {
        write(apk, installed);
      }
    }

    if (!library.isFile()) {
      return;
    }

    if (count(pending) >= MAX_UNCONFIRMED_STARTS) {
      // The app opened with this patch and never reached Dart: back to the release.
      library.delete();
      pending.delete();
      new File(boot, "failed").createNewFile();
      Log.w(TAG, "The patch crashed at startup: starting on the release.");
      return;
    }

    FlutterLoader loader = FlutterInjector.instance().flutterLoader();
    loader.startInitialization(context);
    // The loader keeps the first arguments it is given and falls back to the release
    // library when this one cannot be opened.
    loader.ensureInitializationComplete(
        context, new String[] {"--aot-shared-library-name=" + library.getAbsolutePath()});

    // Counted when a screen opens, not here: the process also starts for background work.
    ((Application) context)
        .registerActivityLifecycleCallbacks(
            new Application.ActivityLifecycleCallbacks() {
              private boolean counted;

              @Override
              public void onActivityCreated(Activity activity, Bundle state) {
                if (counted) {
                  return;
                }
                counted = true;
                try {
                  write(pending, Integer.toString(count(pending) + 1));
                } catch (IOException ignored) {
                  // Without the counter there is no automatic rollback, nothing worse.
                }
              }

              @Override
              public void onActivityStarted(Activity activity) {}

              @Override
              public void onActivityResumed(Activity activity) {}

              @Override
              public void onActivityPaused(Activity activity) {}

              @Override
              public void onActivityStopped(Activity activity) {}

              @Override
              public void onActivitySaveInstanceState(Activity activity, Bundle state) {}

              @Override
              public void onActivityDestroyed(Activity activity) {}
            });
  }

  private static boolean isMainProcess(Context context) {
    String name;
    if (Build.VERSION.SDK_INT >= 28) {
      name = Application.getProcessName();
    } else {
      name = read(new File("/proc/self/cmdline"));
    }
    return name == null || name.trim().equals(context.getPackageName());
  }

  private static int count(File file) {
    try {
      String text = read(file);
      return text == null ? 0 : Integer.parseInt(text.trim());
    } catch (NumberFormatException e) {
      return 0;
    }
  }

  private static String read(File file) {
    if (!file.isFile()) {
      return null;
    }
    try (FileInputStream in = new FileInputStream(file)) {
      byte[] buffer = new byte[256];
      int length = in.read(buffer);
      if (length <= 0) {
        return null;
      }
      // /proc/self/cmdline ends with a NUL byte.
      int end = 0;
      while (end < length && buffer[end] != 0) {
        end++;
      }
      return new String(buffer, 0, end, StandardCharsets.UTF_8);
    } catch (IOException e) {
      return null;
    }
  }

  private static void write(File file, String text) throws IOException {
    try (FileOutputStream out = new FileOutputStream(file)) {
      out.write(text.getBytes(StandardCharsets.UTF_8));
    }
  }

  @Override
  public Cursor query(Uri uri, String[] projection, String selection, String[] args, String order) {
    return null;
  }

  @Override
  public String getType(Uri uri) {
    return null;
  }

  @Override
  public Uri insert(Uri uri, ContentValues values) {
    return null;
  }

  @Override
  public int delete(Uri uri, String selection, String[] args) {
    return 0;
  }

  @Override
  public int update(Uri uri, ContentValues values, String selection, String[] args) {
    return 0;
  }
}
