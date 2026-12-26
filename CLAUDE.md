# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this project is

ApkLoader (`com.mikimn.apkloader`) is a proof-of-concept Android app that dynamically loads and
runs *other* APKs' Activities in-process **without installing them** — no `pm install`, no
`PackageManager` registration. It works by hooking Android's own component-instantiation,
activity-launch and resource-resolution internals via reflection, in the spirit of plugin
frameworks like VirtualApp or Shadow.

Sample target APKs used for manual testing live in `app/src/main/assets/` (`calculator.apk`,
`flappy-bird-1-3.apk`, `simple.apk`). The main screen also lists every installed non-system app
and can load it straight from its install directory (`ApplicationInfo.publicSourceDir`).

## Build / test / run

```bash
./gradlew assembleDebug        # build debug APK
./gradlew installDebug         # build + install on connected device/emulator
./gradlew test                 # JVM unit tests
./gradlew testDebugUnitTest --tests "com.mikimn.apkloader.ExampleUnitTest"   # single unit test
./gradlew connectedAndroidTest # instrumented tests (needs a device/emulator)
./gradlew lint
scripts/test-apk.sh path/to/app.apk [activityClassName]   # push + launch a real APK via DCLActivity
scripts/test-installed-apps.sh [package ...]               # sweep every installed app through the loader
```

There is no CI and no CLI-runnable emulator config baked into the repo — instrumented tests and
manual verification require a connected device/emulator at API level ≥ 30 (see `minSdk` below).
Test layout, process-isolation rules and the shared helpers are in [`docs/TESTING.md`](docs/TESTING.md).
Real-APK test results, and the root-cause write-ups behind most fixes, are recorded in
[`docs/apk-test-log.md`](docs/apk-test-log.md) — add a row there when testing a new APK.

## Architecture

### The hook chain: how an external APK's Activity ends up running

1. `AndroidManifest.xml` declares `android:appComponentFactory=".dcl.DCLAppComponentFactory"`,
   so the framework routes *every* component instantiation for this process through it.
   `instantiateActivity` also preloads the APK named by the intent (`ApkLoading.preload`) so a hosted
   activity restored into a fresh process can unmarshal its saved state before `onCreate` runs.
2. [`DCLAppComponentFactory`](app/src/main/java/com/mikimn/apkloader/dcl/DCLAppComponentFactory.kt)
   (`CoreComponentFactory` subclass) installs a `FileTrackingClassLoader` at
   `instantiateClassLoader`, and in `instantiateActivity` redirects any activity class name it
   doesn't recognize (including `DCLActivityProxyN` slots) to a real `DCLActivity` instance.
3. [`DCLApplication`](app/src/main/java/com/mikimn/apkloader/dcl/DCLApplication.kt) (the host
   `Application`) installs [`ActivityTaskManagerHook`](app/src/main/java/com/mikimn/apkloader/dcl/ActivityTaskManagerHook.kt)
   at startup: it swaps the process's cached `IActivityTaskManager` binder client for a
   `java.lang.reflect.Proxy`. Every outgoing `startActivity*` intent whose component belongs to a
   loaded APK (`FileTrackingClassLoader.ownerOf`) is rewritten to the next
   [`DCLActivityProxyPool`](app/src/main/java/com/mikimn/apkloader/dcl/DCLActivityProxyPool.kt)
   slot (manifest-declared placeholder activities chosen by the target's own `launchMode` and whether it
   declares `configChanges`; same class -> same slot, so singleTop/clear-top work), with the real
   class/APK name stashed as extras. **This is how a loaded app's own in-app navigation works** — target
   activities don't need host manifest entries.
4. [`DCLActivity`](app/src/main/java/com/mikimn/apkloader/dcl/DCLActivity.kt) is the real host.
   `onCreate` either reads the target APK (`KEY_APK_ASSET_FILE_NAME`: an asset name or an
   absolute device path) and loads it via `FileTrackingClassLoader.addApkFile` → `LoadedApk.load()`
   and registers a `ManifestAwarePlugin`, or reuses an already-loaded APK (`KEY_LOADED_APK_NAME`,
   set by the ATM hook). Both extras hold a `LoadedApk.name`, so an activity restored into a fresh
   process after process death simply reloads its APK by name. It then resolves the target
   activity (explicit extra, else the manifest launcher — including `<activity-alias>`
   launchers), instantiates the APK's content providers,
   creates or reuses the **one** shadow `Application` per `LoadedApk`, and uses `ShadowActivity`
   to reflectively call the hidden `Activity.attach(...)` + `Instrumentation.callActivityOnCreate`
   on the real external Activity instance, sharing the host's window and token. Lifecycle callbacks
   on the host are forwarded to the shadow instance — and, because the shadow shares the host's
   token, so are `onActivityResult`/`onRequestPermissionsResult`/`onNewIntent`/
   `onConfigurationChanged`/`onRestoreInstanceState` — with state synced back via `FieldMapper.copy`
   (`mWindowAdded` is deliberately excluded — see the comment on `LIFECYCLE_COPY_FILTER`).
5. `DCLContext` wraps the base `Context` of the host Application/Activities: `getPackageManager()`
   returns a plugin-based `PackageManagerAggregate`, `getApplicationContext()` returns the shadow
   `Application`, `getResources()` is cached and falls back to the shadow package in
   `getIdentifier`, and `getPackageName()` returns the loaded package **only** when the caller (per
   `CallerClassResolver`'s stack walk) is the loaded APK's own code — platform code such as
   WebView must keep seeing the host package.

The main screen launches APKs with `DCLActivity.intentForAPK(context, apkPath)`; bundled samples
are discovered from `assets/*.apk` (`TEST_APK_DISPLAY_NAMES` only gives them nicer titles). Apps
with no `MAIN` action at all (resource/service-only packages - real things the grid lists) are
refused gracefully by `DCLActivity` (toast + `finish()`), not crashed on; `MAIN`-without-`LAUNCHER`
activities (e.g. icon packs' `MainActivity`) are hosted normally. The app-specific host
manifest entries from before the ATM hook existed (Shazam/WhatsApp/OnePlus activities, Firebase
`datatransport` services, …) have been removed (#73).

### Code & resource loading

`LoadedApk.load()` writes the APK bytes to a read-only file in the host's cache dir (kept for the
process's life, replaced atomically by rename; `LoadedApk.paths`), extracts it into a per-APK cache
dir (`utils/Zip`), discovers `split_config.*.apk` siblings when loaded from an install dir, builds a
file-backed `DexClassLoader` (so ART can dex2oat/verify it; parent: the host classloader's parent) whose native library path is the
install dir's `lib/`, the extracted split `lib/` dirs, and the base APK's own extracted
`lib/<abi>` for the host process's most-preferred ABI. 32-bit-only libs can't load in a 64-bit
host; `LoadedApk` logs a warning when an APK ships libs but none match. It then registers
`ResourcesProvider`s (base + splits, as APK and as extracted directory) via the Android 11+
`ResourcesLoader` API —
**this, not the classic package-ID resource trick, is why `minSdk = 30`.** The host's own
resources use package id `0x8f` (`androidResources.additionalParameters`) so they never collide
with a loaded app's `0x7f`. `FileTrackingClassLoader` is installed as the process's classloader
and delegates `loadClass` across every APK it has loaded, falling back to the host.

### Package manager plugin system (`pm/`, `plugins/`, `apk/`)

- `pm.PackageManagerWrapper` — full `PackageManager` passthrough with logging. New public
  `PackageManager` methods must be overridden explicitly here, or the base class's
  "not implemented" stub is hit instead of the real PM (this has caused real crashes).
- `pm.PackageManagerAggregate` — layers an ordered, mutable list of `pm.PackageManagerPlugin`s
  over a base `PackageManagerWrapper` (first match wins, else falls through).
- `plugins.DefaultPluginProvider` builds the process-wide aggregate:
  `PlayServicesBlockingPackageManager` (pretends GMS isn't installed, whitelists `AdActivity`) as
  the base, plus `pm.DefaultPackageManagerPlugin` (patches Firebase's `ComponentDiscoveryService`
  metadata).
- `apk.ManifestAwarePlugin` answers activity/service/provider/receiver/application info, package info (version,
  permissions, and signatures/signing info read from the persisted APK by the platform), intent queries and
  an honest "no installer" `getInstallSourceInfo`; before it, it answered activity/service/provider/application info and a minimal
  action-only `resolveActivity` by parsing the loaded APK's binary `AndroidManifest.xml` via
  `apk.AndroidManifestReader` (uses the `AXML` library). `DCLActivity.onCreate` registers one per
  loaded APK.

### `reflection/` and `shadow/`

`reflection.FieldMapper` / `ReflectionUtils` are the low-level reflective field/method access
helpers everything above is built on (`HiddenApiBypass` from lsposed for hidden methods). Keep `HiddenApiBypass` current:
4.3 reads ART's class layout through `Unsafe` and segfaults on Android 16 (fixed by 6.1).
`shadow.ShadowActivity` / `ShadowApplication` use them to reach hidden AOSP fields
(`mMainThread`, `mInstrumentation`, `mPackageInfo`, `mInitialApplication`) and hidden methods
(`Activity.attach`, invoked positionally) — inherently fragile across OS versions, which is also
why broad `StrictMode.VmPolicy.permitNonSdkApiUsage()` is set at startup.

### Permissions and unavoidable failures

The host manifest declares every public non-`BIND_*` `android.permission.*` constant, because
the OS checks the *host's* permissions when loaded code calls permission-gated APIs.
Signature-level permissions still can't be held; `DCLApplication` installs a default uncaught
exception handler that swallows only `SecurityException("Permission Denial…")` on background
threads, and `ShadowApplication.onCreate` catches exceptions from the loaded app's
`Application.onCreate`. App-specific one-off patches also exist (`DCLActivity.disableAutoGameSignIn`,
the `MlKitInitProvider` skip) — prefer generic mechanisms for new fixes.

## Non-obvious invariants when extending this code

- Activities of a loaded APK reached via explicit intents are handled by the ATM hook + proxy
  pool. Services, receivers and PendingIntents have their own mechanisms (below); providers reached
  through the system do not — see `docs/ROADMAP.md`.
- Several APKs can be loaded in one process (#22, partial), but some state is still process-global:
  `ShadowApplication` patches `ActivityThread.mInitialApplication` (what `Application.currentApplication()`
  returns: the most recently created shadow app wins), and `DCLContext.shadowPackageName`/`shadowApp` remain as
  last-set fallbacks for contexts that were never told which app they belong to. What is per app: a
  `DCLContext(virtualPackage, appClassLoader)` for the shadow Application/Activity/providers (so
  `getClassLoader()` is the app's own loader - the process-wide `FileTrackingClassLoader` can answer a
  by-name lookup only once per name, ART caches it), `getPackageName()` (the APK owning the *calling class*),
  `getApplicationContext()`, and `LoadedApk.mApplication`, which `ShadowApplication` restores to the host's
  Application after the shadow one's `onCreate` so other components are not attached to it. Known gaps: two
  apps bundling the same library still share `FileTrackingClassLoader.ownerOf` (first match) for caller and
  intent resolution, and `FileTrackingClassLoader.preferred` (the foreground app) only biases process-loader
  lookups. A launch request for a different APK reaching the running `singleTask` `DCLActivity` is hosted in a
  new proxy-slot instance (`DCLActivity.onNewIntent`) instead of being dropped.
- One shadow `Application` per `LoadedApk` (`LoadedApk.shadowApplication`): creating a second one
  per navigation hop breaks apps with path-keyed singletons (e.g. DataStore).
- A hosted activity's `getIntent()` is a copy of the host activity's real intent pointed at the shadow
  class (`ShadowActivity.shadowIntent`; the loader's own routing extras are stripped). It is set once at
  attach: like the platform, `onNewIntent` does not call `setIntent`, so apps that want the new intent
  as `getIntent()` call it themselves.
- **Services** are hosted by a pool of manifest-declared `DCLServiceProxy0..15` slots (`DCLServiceProxyPool`).
  `ActivityManagerHook` retargets `startService`/`bindService`/`stopService` for a loaded service class
  at its slot (`ServiceRouting`), and `DCLAppComponentFactory.instantiateService` turns any slot into a
  `DCLService` that `attach`es and drives the real loaded `Service`. The system creates a service with
  **no intent** (on Android 11 `instantiateService(..., null)`, also on a restart), so what a slot hosts is
  read from its **persisted** `slot -> (class, apk)` assignment (`ServiceSlots`, host SharedPreferences),
  never from extras. A slot is one service instance, so two classes never share one.
- **PendingIntents** a hosted app creates (notification taps, alarms, shortcuts) are fired by the system later and from
  outside the process, so `ActivityManagerHook` rewrites their intents when they are *created*
  (`getIntentSender*`): activity -> `ActivityRouting` proxy slot, service -> `ServiceRouting` slot, broadcast ->
  restricted to the host so the dynamically registered `DCLReceiverProxy` gets it (action-based only: a PendingIntent
  broadcast to a receiver by component can't be delivered, nothing is hooked in-process). The routing extras of
  every proxy-slot launch are **signed** (`RoutingMac`, HMAC with a per-install secret) and the factory refuses
  (`RefusedActivity`, not a crash) a launch whose extras don't verify: a mutable PendingIntent's holder can `fillIn`
  missing extras (never replace set ones), e.g. add an `apkAssetFileName` that wins over `loadedApkName`. Firing
  after process death relies on the extras/persisted slots and is untested.
- **Jobs** (`JobScheduler`, so WorkManager's `SystemJobScheduler`): the system validates a job's service against the
  host manifest, so a loaded app's `getSystemService(JOB_SCHEDULER_SERVICE)` is a `DCLJobScheduler` that retargets
  its `JobInfo` (every `DCLContext` wraps it, not only per-package ones: libraries schedule through `getApplicationContext()`,
  the *host's* Application for a loaded app without one of its own; the calling class then says which app it is) at the one
  manifest-declared `DCLJobService` (`JobRouting`: a parcel copy with the `service` field
  replaced, class/APK/package in the job's own persistable extras, so it survives reboots), and hands pending jobs
  back as the app scheduled them. `DCLJobService` hosts one loaded `JobService` per class (`HostedServices`) and
  gives it the host's `mEngine` (via `HiddenApiBypass`: plain reflection is denied) so `jobFinished()` works. Job ids
  are per *uid* and loaded apps share it: colliding ids across apps are not namespaced, but an app can only see and
  cancel its own routed jobs (`cancelAll()` is scoped by the job's `KEY_APK`; host code, with `ownApk() == null`, sees
  and cancels only jobs that were never routed, i.e. the host's own), every public `JobScheduler` method is overridden
  (`DCLJobSchedulerCompletenessTest`; API 36 additions need a newer `compileSdk`),
  a service the host manifest declares but whose class only a loaded app has (leftover `datatransport` entries) is
  hosted by a `DanglingService`/`DCLJobService` stand-in when the system creates it in a process where no APK is loaded
  (`DCLAppComponentFactory.instantiateService`), instead of crashing the host with `ClassNotFoundException` or
  `NoClassDefFoundError`, and a job whose loaded service fails to start is rescheduled unless the APK is gone or was
  refused by `ApkPolicy`. Known gap: for the application-context path the owner is `ownerOf(callerClass)` (first-match),
  so with two loaded apps bundling WorkManager, app B's `getAllPendingJobs`/`cancelAll` through the host Application can
  be attributed to app A; routing itself uses the job's own service class and is unaffected.
  The two leftover `JobInfoSchedulerService` `<service>` entries in the host manifest exist only so stale pre-#69 jobs
  can be drained by the stand-in; they can be deleted once no device can still have such a job scheduled (i.e. after the
  maximum `JobInfo` period of any app that ever scheduled through the unrewritten host context has elapsed, or on a
  fresh install).
- **The system can't instantiate *any* receiver (or other component created via `handleReceiver`) in the
  host.** On Android 11 `ActivityThread.handleReceiver` casts `app.getBaseContext()` to `ContextImpl`,
  and `DCLApplication` wraps its base context in `DCLContext`, so a receiver declared in the host
  manifest and delivered by the system crashes the process (`ClassCastException`). Loaded apps'
  receivers therefore work only through (a) dynamic registration of `DCLReceiverProxy` per manifest
  intent filter (`ReceiverRegistry`, implicit broadcasts) and (b) `ActivityManagerHook`, which
  dispatches explicit-component broadcasts in-process on the main thread (`ReceiverRouting`). Not
  carried over for explicit broadcasts: `goAsync()`/ordered results. Process-alive only. So the host
  manifest must stay receiver-free: `androidx.profileinstaller.ProfileInstallReceiver` is removed with
  `tools:node="remove"` (#62; a side effect is that Baseline Profile tooling can no longer trigger it by
  broadcast, in-app installation via `androidx.startup` is unaffected) and `tier0.HostManifestTest` fails
  if any `<receiver>` returns.
- Don't hardcode the host package name: derive it from a `Context` or from the intent being
  rewritten (only the dead `MyContextWrapper` and `scripts/test-apk.sh` still hardcode it).
- All loaded apps share the host's uid and granted permissions. Private storage is per package: the
  shadow Application/Activity and loaded providers get a `DCLContext(virtualPackage = ...)` whose
  storage APIs resolve to `<hostDataDir>/virtual/<package>/` (`VirtualDataDirs`; SharedPreferences by
  name prefix); the same context reports the loaded APK's own paths (`getPackageCodePath()`,
  `getPackageResourcePath()`, `getApplicationInfo().sourceDir`/`splitSourceDirs`/`nativeLibraryDir`,
  from `LoadedApk.paths`). Don't pass the host's own context to loaded code, and keep `mBase` out of any
  `FieldMapper.copy` between host and shadow objects. Apps hardcoding `/data/data/<pkg>` still miss. This isolates loaded apps from each other by
  accident; it is not a security boundary (same uid, same process), but package names and file/dir
  names are validated so paths can't be steered outside `virtual/<package>/`.

## Roadmap

[`docs/ROADMAP.md`](docs/ROADMAP.md) lists the remaining generalization work (R1–R20), ordered by
complexity, each written as a fileable issue. Update its status column when an item lands.

## Known dead / in-progress code

- **`pkg/` is entirely unused** — a verbatim port of AOSP's internal `PackageManagerService`
  parsing interfaces. Nothing references it; don't build on it without confirming intent.
- `apk/ApkExtract.kt` is fully commented-out legacy code (an old app-listing adapter).
- `dcl/DCLInstrumentation.kt` (a full `Instrumentation` passthrough) is never instantiated.
- `MyContextWrapper` is only imported by `DCLContext`, not used by it.
- `DCLActivity.onCreate` contains leftover `HandlerThread`/handler scaffolding that no longer
  does anything.
- Assume any given file may have stale/half-finished pieces; check for TODOs before extending a
  class rather than assuming its current behavior is final.
