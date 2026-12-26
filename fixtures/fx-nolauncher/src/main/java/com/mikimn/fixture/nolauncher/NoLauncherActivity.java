package com.mikimn.fixture.nolauncher;

import android.app.Activity;
import android.os.Bundle;

/** Never started through the loader (the fixture has no launcher); exists to keep the manifest honest. */
public class NoLauncherActivity extends Activity {
    @Override protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
    }
}
