package dev.realbird.realbird;

import io.flutter.embedding.engine.plugins.FlutterPlugin;

/** Nothing to register: the Android side of Realbird runs in {@link RealbirdInitProvider}. */
public class RealbirdPlugin implements FlutterPlugin {
  @Override
  public void onAttachedToEngine(FlutterPluginBinding binding) {}

  @Override
  public void onDetachedFromEngine(FlutterPluginBinding binding) {}
}
