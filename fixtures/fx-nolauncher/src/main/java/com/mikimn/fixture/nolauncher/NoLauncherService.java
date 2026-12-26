package com.mikimn.fixture.nolauncher;

import android.app.Service;
import android.content.Intent;
import android.os.IBinder;

/** Never started through the loader; exists to keep the manifest honest. */
public class NoLauncherService extends Service {
    @Override public IBinder onBind(Intent intent) {
        return null;
    }
}
