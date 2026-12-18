package dev.realbird.realbird;

import android.content.Context;
import io.flutter.FlutterInjector;
import io.flutter.embedding.engine.FlutterJNI;
import io.flutter.embedding.engine.loader.FlutterLoader;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * The Flutter loader of an app that starts with a patch: it hands the engine the patched code
 * when the engine initializes, whenever and wherever that happens (an activity, or an engine
 * warmed up in Application.onCreate).
 *
 * <p>It is given to Flutter as part of a {@link FlutterInjector} set before anything reads the
 * injector. Reading it would stop the app from setting its own later, as
 * FlutterPlayStoreSplitApplication does for deferred components: that throws, and the app
 * could not start. An app that sets its own injector replaces this loader and runs its
 * release, which is right: its deferred components were compiled against the release.
 */
final class RealbirdFlutterLoader extends FlutterLoader {
  private final String library;

  private RealbirdFlutterLoader(FlutterJNI jni, ExecutorService executor, String library) {
    super(jni, executor);
    this.library = library;
  }

  /** Makes the engine load {@code library} instead of the release's code. */
  static void install(Context context, String library) {
    String argument = "--aot-shared-library-name=" + library;
    FlutterJNI.Factory jni = new FlutterJNI.Factory();
    ExecutorService executor = Executors.newCachedThreadPool(new Workers());
    try {
      FlutterInjector.setInstance(
          new FlutterInjector.Builder()
              .setFlutterJNIFactory(jni)
              .setExecutorService(executor)
              .setFlutterLoader(new RealbirdFlutterLoader(jni.provideFlutterJNI(), executor, library))
              .build());
    } catch (IllegalStateException alreadyRead) {
      // Something read the injector first, so nobody can set another one any more: give its
      // loader the patch now. It keeps the first arguments it is given.
      executor.shutdown();
      FlutterLoader loader = FlutterInjector.instance().flutterLoader();
      loader.startInitialization(context);
      loader.ensureInitializationComplete(context, new String[] {argument});
    }
  }

  @Override
  public void ensureInitializationComplete(
      Context applicationContext, String[] args) {
    int count = args == null ? 0 : args.length;
    String[] withPatch = new String[count + 1];
    withPatch[0] = "--aot-shared-library-name=" + library;
    if (count > 0) {
      System.arraycopy(args, 0, withPatch, 1, count);
    }
    // The loader falls back to the release's code when this file cannot be opened.
    super.ensureInitializationComplete(applicationContext, withPatch);
  }

  /** Names the threads as Flutter's own injector does. */
  private static final class Workers implements java.util.concurrent.ThreadFactory {
    private final AtomicInteger count = new AtomicInteger();

    @Override
    public Thread newThread(Runnable runnable) {
      Thread thread = new Thread(runnable);
      thread.setName("flutter-worker-" + count.getAndIncrement());
      return thread;
    }
  }
}
