package dev.realbird.realbird;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Receives the alarm {@link RealbirdRestart} sets. Not exported: only this app can send it. */
public class RealbirdRestartReceiver extends BroadcastReceiver {
  @Override
  public void onReceive(Context context, Intent intent) {
    RealbirdRestart.onAlarm();
  }
}
