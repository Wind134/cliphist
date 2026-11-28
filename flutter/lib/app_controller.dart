import 'dart:async';
import 'dart:io';
import 'dart:ui' show Brightness, Color, Offset, PlatformDispatcher, Rect, Size;

import 'package:flutter/painting.dart' show Alignment;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hotkey_manager_platform_interface/hotkey_manager_platform_interface.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'bridge/streams.dart';
import 'src/rust/api/clipboard.dart' as api_clipboard;
import 'src/rust/api/history.dart' as api_history;
import 'src/rust/api/settings.dart' as api_settings;
import 'src/rust/api/stream.dart' as api_stream;
import 'src/rust/core/settings_store.dart' show Settings, SettingsPatch;
import 'state/providers.dart';
import 'update/update_service.dart';
import 'util/hotkey_parser.dart';
import 'util/toast.dart';
import 'util/window_fx.dart';
import 'util/window_geometry.dart';

/// Process-singleton owning the native window + tray lifecycle and the
/// Rust→Dart stream subscriptions. The window-action dance runs here because
/// the Rust core deliberately owns no native window handle.
///
/// The actual window-action *trigger* still originates in Rust (the hotkey and
/// double-tap paths call `request_window_action`); Dart consumes the coalesced
/// pending flag on its UI isolate. The Dart-side tray path calls
/// [performWindowDance] directly, and both converge on the same sequence.
class ClipHistController with WindowListener, TrayListener {
  ClipHistController._();
  static final ClipHistController instance = ClipHistController._();

  late final ProviderContainer container;

  final List<StreamSubscription<dynamic>> _subscriptions = [];
  Timer? _windowActionPoller;
  Timer? _autoFullscreenPoller;
  Timer? _resizeSaveTimer;
  HotKey? _registeredHotKey;
  bool _quitting = false;
  bool _windowDanceRunning = false;
  bool _windowDanceQueued = false;
  bool _windowActionPollErrorLogged = false;
  bool _quickPasteRunning = false;

  Future<void> start(ProviderContainer c, {bool forceVisible = false}) async {
    container = c;

    final s = api_settings.getSettings();
    container.read(settingsProvider.notifier).state = s;

    final size = WindowGeometry.clampSize(
      s.windowWidth.toDouble(),
      s.windowHeight.toDouble(),
    );

    // Do not pass an async callback to waitUntilReadyToShow — it is typed as
    // VoidCallback and the Future is discarded, so show/hide would race.
    await windowManager.waitUntilReadyToShow(
      WindowOptions(
        title: 'My ClipHist',
        size: size,
        minimumSize: WindowGeometry.minSize,
        titleBarStyle: TitleBarStyle.hidden,
        windowButtonVisibility: true,
        backgroundColor: const Color(0x00000000),
        skipTaskbar: s.silentStart && !forceVisible,
      ),
    );

    await _applyWindowGeometry(s, size: size);
    await applyAcrylic(s.acrylicEnabled);

    // Native runners stay hidden until Dart decides. Silent start must not
    // show-then-hide (that is the boot flash + jump to the top-left).
    if (s.silentStart && !forceVisible) {
      await windowManager.hide();
    } else {
      await windowManager.setSkipTaskbar(false);
      await windowManager.show();
      await windowManager.focus();
    }

    // Intercept the native close button so it respects "close to tray".
    try {
      await windowManager.setPreventClose(true);
    } catch (e) {
      api_clipboard.feLog(message: 'setPreventClose failed: $e');
    }
    windowManager.addListener(this);

    if (!Platform.isLinux) {
      try {
        _subscriptions.add(
          HotKeyManagerPlatform.instance.onKeyEventReceiver.listen(
            _handleSystemHotKeyEvent,
          ),
        );
      } catch (e, stack) {
        api_clipboard.feLog(
          message: 'hotkey event subscription failed: $e\n$stack',
        );
      }
    }

    try {
      await applyHotkey(s.hotkey);
    } catch (e, stack) {
      api_clipboard.feLog(
        message: 'startup hotkey registration failed: $e\n$stack',
      );
    }

    // Tray setup is best-effort: a failure here (icon load, context menu,
    // platform channel) must not prevent the window/hotkey paths from
    // working — if the tray never comes up the user can still reach the
    // window via the global hotkey, and the cause is in the log.
    try {
      await _setupTray();
    } catch (e, stack) {
      api_clipboard.feLog(message: '_setupTray failed: $e\n$stack');
    }

    // Native wake events must be consumed on the Flutter UI isolate. The old
    // permanent FRB stream could silently stop delivering on Windows even
    // though the rdev hook logged successful double-taps. Polling one atomic
    // pending flag is deterministic, cheap, and coalesces bursty triggers.
    _windowActionPoller?.cancel();
    _windowActionPoller = Timer.periodic(
      const Duration(milliseconds: 25),
      _pollPendingWindowAction,
    );
    // Automatic 全屏模式 (Windows only): the Rust detector flips an atomic
    // flag; poll it cheaply so the status bar can explain why double-tap is
    // paused. Same rationale as the window-action poller above.
    if (Platform.isWindows) {
      _autoFullscreenPoller?.cancel();
      _autoFullscreenPoller = Timer.periodic(
        const Duration(milliseconds: 500),
        _pollAutoFullscreen,
      );
    }
    try {
      _subscriptions.add(
        api_stream.streamHelperStatus().listen((connected) {
          container.read(helperConnectedProvider.notifier).state = connected;
        }),
      );
    } catch (e, stack) {
      api_clipboard.feLog(
        message: 'streamHelperStatus subscribe failed: $e\n$stack',
      );
    }

    // History-bearing streams → history provider.
    try {
      _subscriptions.addAll(subscribeClipboardStreams(container));
    } catch (e, stack) {
      api_clipboard.feLog(
        message: 'subscribeClipboardStreams failed: $e\n$stack',
      );
    }

    // Never block startup on the network. A successful result is exposed as a
    // compact banner; failures stay quiet until the user checks manually.
    unawaited(checkForUpdates(silent: true));
  }

  void _pollAutoFullscreen(Timer _) {
    if (_quitting) return;
    try {
      final active = api_settings.autoFullscreenActive();
      final notifier = container.read(autoFullscreenActiveProvider.notifier);
      if (notifier.state != active) notifier.state = active;
    } catch (e) {
      _autoFullscreenPoller?.cancel();
      api_clipboard.feLog(message: 'auto fullscreen poll failed: $e');
    }
  }

  /// Consume native wake requests on Flutter's UI isolate.
  void _pollPendingWindowAction(Timer _) {
    if (_quitting) return;
    try {
      if (api_stream.takePendingWindowAction()) {
        unawaited(performWindowDance(source: 'native trigger'));
      }
    } catch (e, stack) {
      if (_windowActionPollErrorLogged) return;
      _windowActionPollErrorLogged = true;
      api_clipboard.feLog(message: 'window action poll failed: $e\n$stack');
    }
  }

  /// Show and restore the window, briefly pulse always-on-top, then focus it.
  /// This raises a hidden Windows window without hiding it a second time first.
  Future<void> performWindowDance({String source = 'app'}) async {
    if (_quitting) return;
    if (_windowDanceRunning) {
      _windowDanceQueued = true;
      return;
    }

    _windowDanceRunning = true;
    try {
      do {
        _windowDanceQueued = false;
        api_clipboard.feLog(message: 'window dance: start ($source)');
        try {
          // Showing/restoring before the temporary top-most pulse is more
          // reliable on Windows than hiding an already-hidden window first.
          await windowManager.setSkipTaskbar(false);
          await _applyWindowGeometry(container.read(settingsProvider));
          await windowManager.show();
          await windowManager.restore();
          await windowManager.setAlwaysOnTop(true);
          await windowManager.focus();
          final wakeGeneration = container.read(windowWakeGenerationProvider);
          container.read(windowWakeGenerationProvider.notifier).state =
              wakeGeneration + 1;
          await Future<void>.delayed(const Duration(milliseconds: 180));
          api_clipboard.feLog(message: 'window dance: completed ($source)');
        } catch (e, stack) {
          api_clipboard.feLog(
            message: 'window dance failed ($source): $e\n$stack',
          );
        } finally {
          try {
            await windowManager.setAlwaysOnTop(false);
          } catch (_) {}
        }
      } while (_windowDanceQueued && !_quitting);
    } finally {
      _windowDanceRunning = false;
    }
  }

  /// Hide the window to the tray (no quit). Used after a copy when
  /// `closeToTray` is on.
  Future<void> hideWindow() async {
    container.read(settingsOpenProvider.notifier).state = false;
    await _persistWindowGeometry();
    await windowManager.hide();
  }

  /// Enable or disable the Windows acrylic backdrop. No-op on other platforms.
  Future<void> applyAcrylic(bool enabled) async {
    if (!Platform.isWindows) return;
    try {
      final dark = _isDarkTheme();
      final Color color;
      if (enabled) {
        color = dark ? const Color(0xB81C1C20) : const Color(0xB8FAFAFC);
      } else {
        color = dark ? const Color(0xFF1B1B1E) : const Color(0xFFFFFFFF);
      }
      await windowManager.setBackgroundColor(color);
      await WindowFx.setAcrylic(enabled);
    } catch (e) {
      api_clipboard.feLog(message: 'applyAcrylic($enabled) failed: $e');
    }
  }

  bool _isDarkTheme() {
    final mode = container.read(settingsProvider).themeMode;
    if (mode == 'dark') return true;
    if (mode == 'light') return false;
    return PlatformDispatcher.instance.platformBrightness == Brightness.dark;
  }

  /// Register/unregister a login auto-launch entry. Persistence of the
  /// `autoStart` flag itself is done by the settings screen via
  /// `updateSettings`; this applies the OS side-effect. Failures are logged
  /// only — the toggle still reads as saved.
  Future<void> applyAutoStart(bool enabled) async {
    try {
      final ok = enabled
          ? await launchAtStartup.enable()
          : await launchAtStartup.disable();
      if (!ok) {
        throw StateError('系统拒绝了开机启动设置');
      }
    } catch (e, stack) {
      api_clipboard.feLog(message: 'launch_at_startup($enabled) failed: $e');
      api_clipboard.feLog(message: '$stack');
      rethrow;
    }
  }

  /// Drop the OS-level hook so the user can type that combo inside the app
  /// (e.g. while recording a new shortcut). No-op on Linux.
  Future<void> suspendHotkey() async {
    if (Platform.isLinux) return;
    try {
      await HotKeyManagerPlatform.instance.unregisterAll();
      _registeredHotKey = null;
    } catch (e) {
      api_clipboard.feLog(message: 'suspendHotkey failed: $e');
    }
  }

  /// Register a system-wide hotkey through a native Flutter plugin. Keeping
  /// this out of FRB is important: macOS requires registration on its main
  /// event loop, while Windows hotkey handles are thread-affine.
  Future<void> applyHotkey(String shortcut) async {
    // Linux builds are Wayland-only. The desktop environment owns the global
    // shortcut and invokes `cliphist --toggle-window`; no Keybinder/X11 plugin
    // is bundled or called.
    if (Platform.isLinux) {
      _registeredHotKey = null;
      api_clipboard.feLog(
        message: 'Wayland: use a system shortcut for --toggle-window',
      );
      return;
    }

    final previous = _registeredHotKey;
    final next = parseHotKey(shortcut);
    final manager = HotKeyManagerPlatform.instance;

    await manager.unregisterAll();
    _registeredHotKey = null;

    try {
      await manager.register(next);
      _registeredHotKey = next;
      api_clipboard.feLog(message: 'Registered native hotkey: $shortcut');
    } catch (_) {
      if (previous != null) {
        try {
          await manager.register(previous);
          _registeredHotKey = previous;
        } catch (rollbackError) {
          api_clipboard.feLog(
            message: 'hotkey rollback failed: $rollbackError',
          );
        }
      }
      rethrow;
    }
  }

  void _handleSystemHotKeyEvent(Map<Object?, Object?> event) {
    if (event['type'] != 'onKeyDown') return;
    final data = event['data'];
    if (data is! Map) return;
    final identifier = data['identifier'];
    if (identifier != _registeredHotKey?.identifier) return;
    unawaited(performWindowDance(source: 'global hotkey'));
  }

  bool _updateInstallRunning = false;

  Future<void> checkForUpdates({bool silent = false}) async {
    final previous = container.read(updateStateProvider);
    if (previous.phase == UpdatePhase.downloading ||
        previous.phase == UpdatePhase.applying) {
      return;
    }
    container.read(updateStateProvider.notifier).state = previous.copyWith(
      phase: UpdatePhase.checking,
      errorMessage: '',
    );
    final result = await UpdateService().check(
      currentVersion: previous.currentVersion.isEmpty
          ? null
          : previous.currentVersion,
    );
    container.read(updateStateProvider.notifier).state = result;
    if (silent) return;
    switch (result.phase) {
      case UpdatePhase.available:
        showToast(container, '发现新版本 v${result.latestVersion}');
      case UpdatePhase.upToDate:
        showToast(container, '当前已是最新版本');
      case UpdatePhase.failed:
        showToast(container, '检查更新失败: ${result.errorMessage}');
      case UpdatePhase.idle:
      case UpdatePhase.checking:
      case UpdatePhase.downloading:
      case UpdatePhase.applying:
        break;
    }
  }

  Future<void> openLatestRelease() async {
    final uri = container.read(updateStateProvider).releaseUrl;
    if (uri == null) return;
    try {
      await UpdateService.openRelease(uri);
    } catch (e) {
      showToast(container, '打开下载页失败: $e');
    }
  }

  /// Windows: download the setup exe and run it silently, then quit.
  /// macOS: download the dmg and `open` it (user still drags to Applications).
  /// Other platforms, or a release without a matching asset: open the webpage.
  Future<void> downloadAndInstallUpdate() async {
    if (_updateInstallRunning) return;
    final current = container.read(updateStateProvider);
    if (!current.hasUpdate) return;
    if (!current.canInstallInApp || !(Platform.isWindows || Platform.isMacOS)) {
      await openLatestRelease();
      return;
    }

    _updateInstallRunning = true;
    final service = UpdateService();
    try {
      container.read(updateStateProvider.notifier).state = current.copyWith(
        phase: UpdatePhase.downloading,
        downloadProgress: 0,
        errorMessage: '',
      );
      var lastProgress = -1.0;
      var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
      final file = await service.downloadInstaller(
        installer: current.installer!,
        version: current.latestVersion,
        onProgress: (progress) {
          final now = DateTime.now();
          if (progress < 1 &&
              progress - lastProgress < 0.02 &&
              now.difference(lastProgressAt) <
                  const Duration(milliseconds: 200)) {
            return;
          }
          lastProgress = progress;
          lastProgressAt = now;
          final latest = container.read(updateStateProvider);
          container.read(updateStateProvider.notifier).state = latest.copyWith(
            phase: UpdatePhase.downloading,
            downloadProgress: progress,
          );
        },
      );
      container.read(updateStateProvider.notifier).state = current.copyWith(
        phase: UpdatePhase.applying,
        downloadProgress: 1,
      );
      await UpdateService.applyDownloadedInstaller(file);
      if (Platform.isWindows) {
        showToast(container, '正在安装新版本…');
        await Future<void>.delayed(const Duration(milliseconds: 400));
        quit();
        return;
      }
      showToast(container, '已打开安装包，请将应用拖到“应用程序”文件夹');
      container.read(updateStateProvider.notifier).state = current.copyWith(
        phase: UpdatePhase.available,
        downloadProgress: 1,
      );
    } catch (e) {
      api_clipboard.feLog(message: 'in-app update failed: $e');
      final message = UpdateService.friendlyError(e);
      container.read(updateStateProvider.notifier).state = current.copyWith(
        phase: UpdatePhase.available,
        errorMessage: message,
      );
      showToast(container, '更新失败: $message');
    } finally {
      _updateInstallRunning = false;
    }
  }

  /// Quick-paste path: copy the item (overlapping with [waitBeforeFocusYield]
  /// such as waiting for digit KeyUp), yield focus (hiding the window when
  /// `hideAfterQuickPaste` is enabled), wait for the target app to regain
  /// focus, then simulate Ctrl/Cmd+V. LRU reordering runs off the paste
  /// critical path so disk I/O never delays injection.
  Future<void> quickPaste(
    BigInt id, {
    Future<void>? waitBeforeFocusYield,
  }) async {
    if (_quickPasteRunning) {
      api_clipboard.feLog(message: 'quick paste: ignored duplicate id=$id');
      return;
    }
    _quickPasteRunning = true;
    api_clipboard.feLog(message: 'quick paste: start id=$id');
    try {
      // Start copying immediately so clipboard write + image decoding overlap
      // with waiting for the digit key release.
      final copyFuture = api_clipboard.copyToClipboard(id: id);
      try {
        await copyFuture;
      } catch (e) {
        api_clipboard.feLog(message: 'quick paste: copy failed id=$id: $e');
        showToast(container, '复制失败: $e');
        return;
      }
      unawaited(_moveToTopBestEffort(id));
      if (waitBeforeFocusYield != null) {
        await waitBeforeFocusYield;
      }

      final hideAfterQuickPaste = container
          .read(settingsProvider)
          .hideAfterQuickPaste;
      var hidForPaste = false;
      try {
        if (_windowDanceRunning) {
          await windowManager.setAlwaysOnTop(false);
        }
        // Windows' Hide() only calls ShowWindow(SW_HIDE), which does not
        // deterministically activate the previously focused window. Blur()
        // explicitly activates the next visible native window first.
        if (Platform.isWindows || Platform.isMacOS) {
          await windowManager.blur();
          if (hideAfterQuickPaste) {
            await windowManager.hide();
            hidForPaste = true;
          }
        } else {
          await windowManager.hide();
          hidForPaste = true;
        }
      } catch (e) {
        api_clipboard.feLog(message: 'quick paste: hide failed id=$id: $e');
        showToast(container, '无法切回上一个窗口: $e');
        return;
      }
      api_clipboard.feLog(
        message: 'quick paste: focus yielded (hidden=$hidForPaste) id=$id',
      );
      await _waitForPasteTargetFocus();
      try {
        await api_clipboard.simulatePasteCmd();
        api_clipboard.feLog(message: 'quick paste: completed id=$id');
      } catch (e) {
        api_clipboard.feLog(
          message: 'quick paste: injection failed id=$id: $e',
        );
        showToast(container, '自动粘贴暂不可用: $e');
      }
      if (!hideAfterQuickPaste && hidForPaste) {
        try {
          await windowManager.show();
        } catch (e) {
          api_clipboard.feLog(
            message: 'quick paste: restore window failed id=$id: $e',
          );
        }
      }
    } finally {
      _quickPasteRunning = false;
    }
  }

  Future<void> _moveToTopBestEffort(BigInt id) async {
    try {
      await api_history.moveToTop(id: id);
    } catch (e) {
      // Non-fatal — the copy already succeeded, but keep the reason visible.
      api_clipboard.feLog(message: 'quick paste: reorder failed id=$id: $e');
    }
  }

  Future<void> _waitForPasteTargetFocus() async {
    // Check isFocused immediately first since blur()/hide() usually transfer
    // focus synchronously on Windows/macOS, then allow a short settle window
    // for the target app's focus handler before Ctrl/Cmd+V arrives.
    if (Platform.isWindows || Platform.isMacOS) {
      final deadline = DateTime.now().add(const Duration(milliseconds: 350));
      while (true) {
        try {
          if (!await windowManager.isFocused()) break;
        } catch (_) {
          break;
        }
        if (!DateTime.now().isBefore(deadline)) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await Future<void>.delayed(
        Duration(milliseconds: Platform.isWindows ? 20 : 25),
      );
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }

  /// Persist the manual 全屏模式 switch (stored as `gameMode` for backward
  /// compatibility) and keep both the settings screen and tray checkbox in
  /// sync. Rust applies the double-tap suppression atomically after the
  /// settings file has been saved successfully.
  Future<void> setFullscreenMode(bool enabled) async {
    final updated = await api_settings.updateSettings(
      patch: SettingsPatch(gameMode: enabled),
    );
    container.read(settingsProvider.notifier).state = updated;
    try {
      await _setTrayContextMenu();
    } catch (e) {
      // The preference already succeeded; a cosmetic tray refresh must not
      // roll it back or make the setting appear to have failed.
      api_clipboard.feLog(message: 'fullscreen mode tray refresh failed: $e');
    }
  }

  /// Toggle runtime clipboard recording pause (privacy mode) and keep the tray
  /// menu checkbox synchronized.
  Future<void> setRecordingPaused(bool paused) async {
    api_settings.setRecordingPaused(paused: paused);
    container.read(recordingPausedProvider.notifier).state = paused;
    try {
      await _setTrayContextMenu();
    } catch (e) {
      api_clipboard.feLog(message: 'recording pause tray refresh failed: $e');
    }
  }

  Future<void> _setupTray() async {
    // tray_manager's Windows SetIcon uses LoadImage(IMAGE_ICON, LR_LOADFROMFILE),
    // which only reads .ico/.cur/.ani — a .png returns NULL and the icon is
    // silently invisible (setIcon still returns success). Linux (GTK) and
    // macOS (NSImage) load .png fine, so pick the asset by platform.
    final iconPath = Platform.isWindows
        ? 'assets/icon/icon.ico'
        : 'assets/icon/icon.png';
    await trayManager.setIcon(iconPath);
    // Hover label is cosmetic and platform support is asymmetric: tray_manager
    // implements setTitle on Linux but NOT on Windows (NotImplemented → throws
    // MissingPluginException), and setToolTip the other way around on some
    // platforms. Try each best-effort so a missing impl can't abort the
    // context-menu + listener registration below — that abort was why BOTH tray
    // clicks were dead on Windows (setIcon succeeded → icon visible, but
    // setTitle threw → setContextMenu + addListener never ran → no menu, no
    // click handlers).
    try {
      await trayManager.setTitle('My ClipHist');
    } catch (_) {
      // setTitle not implemented on this platform (Windows) — ignore.
    }
    try {
      await trayManager.setToolTip('My ClipHist');
    } catch (_) {
      // setToolTip not implemented on this platform — ignore.
    }
    await _setTrayContextMenu();
    trayManager.addListener(this);
    api_clipboard.feLog(message: '_setupTray done (icon+menu+listener)');
  }

  Future<void> _setTrayContextMenu() async {
    final fullscreenMode = container.read(settingsProvider).gameMode;
    final recordingPaused = container.read(recordingPausedProvider);
    await trayManager.setContextMenu(
      Menu(
        items: [
          MenuItem(
            label: '显示窗口',
            onClick: (_) {
              api_clipboard.feLog(message: 'tray menu: 显示窗口');
              unawaited(performWindowDance(source: 'tray show'));
            },
          ),
          MenuItem(
            label: '设置',
            onClick: (_) async {
              api_clipboard.feLog(message: 'tray menu: 设置');
              container.read(settingsOpenProvider.notifier).state = true;
              await performWindowDance(source: 'tray settings');
            },
          ),
          MenuItem.checkbox(
            key: 'fullscreen-mode',
            label: '全屏模式（双击快捷键不生效）',
            checked: fullscreenMode,
            onClick: (_) async {
              final enabled = !container.read(settingsProvider).gameMode;
              api_clipboard.feLog(
                message: 'tray menu: fullscreen mode ${enabled ? "on" : "off"}',
              );
              try {
                await setFullscreenMode(enabled);
              } catch (e) {
                api_clipboard.feLog(message: 'tray fullscreen mode failed: $e');
              }
            },
          ),
          MenuItem.checkbox(
            key: 'recording-paused',
            label: '暂停记录（隐私模式）',
            checked: recordingPaused,
            onClick: (_) async {
              final next = !container.read(recordingPausedProvider);
              api_clipboard.feLog(
                message: 'tray menu: recording paused ${next ? "on" : "off"}',
              );
              await setRecordingPaused(next);
            },
          ),
          MenuItem.separator(),
          MenuItem(
            label: '清空历史',
            onClick: (_) async {
              api_clipboard.feLog(message: 'tray menu: 清空历史');
              try {
                await api_history
                    .clearHistory(); // emits history-replace(empty)
              } catch (e) {
                api_clipboard.feLog(message: 'tray clear failed: $e');
              }
            },
          ),
          MenuItem(
            label: '检查更新',
            onClick: (_) async {
              container.read(settingsOpenProvider.notifier).state = true;
              await performWindowDance(source: 'tray update');
              await checkForUpdates();
            },
          ),
          MenuItem.separator(),
          MenuItem(
            label: '退出',
            onClick: (_) {
              api_clipboard.feLog(message: 'tray menu: 退出');
              quit();
            },
          ),
        ],
      ),
    );
  }

  // ── TrayListener ────────────────────────────────────────────────────────
  @override
  void onTrayIconMouseDown() {
    unawaited(_handleTrayIconMouseDown());
  }

  Future<void> _handleTrayIconMouseDown() async {
    final visible = await windowManager.isVisible();
    if (visible) {
      await hideWindow();
    } else {
      await performWindowDance(source: 'tray icon');
    }
  }

  @override
  void onTrayIconRightMouseDown() {
    unawaited(_handleTrayIconRightMouseDown());
  }

  Future<void> _handleTrayIconRightMouseDown() async {
    // Windows does not auto-show the context menu on a right-click — the
    // native tray_manager plugin only fires this event (WM_RBUTTONUP →
    // "onTrayIconRightMouseDown"). Pop the menu explicitly so the tray
    // right-click works on Windows. Linux (StatusNotifierItem) and macOS
    // (NSStatusItem.menu) already show the setContextMenu menu on their own,
    // and `popUpContextMenu` is not implemented on those platforms (calling
    // it would throw through the method channel) — so guard to Windows.
    // `bringAppToFront` runs the SetForegroundWindow trick so the menu
    // dismisses on click-away (TrackPopupMenu's classic quirk).
    if (Platform.isWindows) {
      // ignore: deprecated_member_use
      await trayManager.popUpContextMenu(bringAppToFront: true);
    }
  }

  // ── WindowListener ──────────────────────────────────────────────────────
  @override
  void onWindowClose() {
    unawaited(_handleWindowClose());
  }

  Future<void> _handleWindowClose() async {
    final closeToTray = container.read(settingsProvider).closeToTray;
    if (closeToTray) {
      await hideWindow();
    } else {
      quit();
    }
  }

  @override
  void onWindowResized() {
    _scheduleGeometryPersist();
  }

  @override
  void onWindowMoved() {
    _scheduleGeometryPersist();
  }

  void _scheduleGeometryPersist() {
    _resizeSaveTimer?.cancel();
    _resizeSaveTimer = Timer(const Duration(milliseconds: 500), () {
      unawaited(_persistWindowGeometry());
    });
  }

  Future<void> _applyWindowGeometry(Settings s, {Size? size}) async {
    final resolved =
        size ??
        WindowGeometry.clampSize(
          s.windowWidth.toDouble(),
          s.windowHeight.toDouble(),
        );
    try {
      await windowManager.setSize(resolved);
    } catch (e) {
      api_clipboard.feLog(message: 'setSize failed: $e');
    }
    try {
      if (s.windowPositioned) {
        final pos = Offset(s.windowX.toDouble(), s.windowY.toDouble());
        final displays = await _displayRects();
        if (WindowGeometry.isUsablePosition(pos, resolved, displays)) {
          await windowManager.setPosition(pos);
          return;
        }
      }
      await windowManager.setAlignment(Alignment.center);
    } catch (e) {
      api_clipboard.feLog(message: 'setPosition failed: $e');
    }
  }

  Future<List<Rect>> _displayRects() async {
    try {
      final displays = await screenRetriever.getAllDisplays();
      return [
        for (final d in displays)
          Rect.fromLTWH(
            d.visiblePosition?.dx ?? 0,
            d.visiblePosition?.dy ?? 0,
            (d.visibleSize ?? d.size).width,
            (d.visibleSize ?? d.size).height,
          ),
      ];
    } catch (e) {
      api_clipboard.feLog(message: 'getAllDisplays failed: $e');
      return const [];
    }
  }

  Future<void> _persistWindowGeometry() async {
    try {
      if (await windowManager.isMaximized() ||
          await windowManager.isMinimized()) {
        return;
      }
    } catch (_) {}
    try {
      final size = await windowManager.getSize();
      final pos = await windowManager.getPosition();
      final updated = await api_settings.updateSettings(
        patch: SettingsPatch(
          windowWidth: size.width.round(),
          windowHeight: size.height.round(),
          windowUserResized: true,
          windowX: pos.dx.round(),
          windowY: pos.dy.round(),
          windowPositioned: true,
        ),
      );
      container.read(settingsProvider.notifier).state = updated;
    } catch (e) {
      api_clipboard.feLog(message: 'geometry persist failed: $e');
    }
  }

  /// Escape behavior: close settings first; otherwise hide when close-to-tray
  /// is enabled, or quit.
  Future<void> onEscape() async {
    if (container.read(settingsOpenProvider)) {
      container.read(settingsOpenProvider.notifier).state = false;
      return;
    }
    if (container.read(settingsProvider).closeToTray) {
      await hideWindow();
    } else {
      quit();
    }
  }

  void quit() {
    if (_quitting) return;
    _quitting = true;
    _resizeSaveTimer?.cancel();
    _autoFullscreenPoller?.cancel();
    unawaited(_exitAfterPersist());
  }

  Future<void> _exitAfterPersist() async {
    try {
      await _persistWindowGeometry().timeout(const Duration(milliseconds: 400));
    } catch (_) {}
    // Do not await cancellation of permanent FRB streams here. Their Rust
    // producers intentionally live for the process lifetime, so `cancel()` can
    // wait forever. The Windows log proved quit previously stopped on the very
    // first cancellation and never reached exit(0). A process exit is the
    // cleanup boundary; Windows reclaims the window, hooks, threads and tray
    // handle, while Explorer clears the icon on its next notification refresh.
    try {
      api_clipboard.feLog(message: 'quit: immediate exit(0)');
    } catch (_) {}
    exit(0);
  }
}
