// studio: 050 — `xcross flutter run --sim` and `xcross sim devices` (C-58,
// C-59; T-M2-061, T-M2-176).
@internal
library;

import 'dart:async';
import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:xcross/src/shared/sim/sim_bridge.dart';
import 'package:xcross/src/shared/sim/sim_job.dart';
import 'package:xcross/src/shared/sim/sim_locator.dart';
import 'package:xcross/src/shared/sim/sim_window.dart';

/// A run the simulator refused before any app code ran (C-58), or a run that
/// ended badly. [exitCode] 5 is a refusal, as the simulator's own programs
/// use it.
@internal
final class SimRunFailed implements Exception {
  const SimRunFailed(
    this.code,
    this.sentence,
    this.action, {
    this.exitCode = 1,
  });

  final String code;
  final String sentence;
  final String? action;
  final int exitCode;

  /// `[code] sentence` plus a `hint:` line (an `error` event with code and
  /// hint in NDJSON mode).
  String get message =>
      '[$code] $sentence${action == null ? '' : '\nhint: $action'}';

  @override
  String toString() => message;
}

/// What to run.
@internal
@immutable
final class SimRunRequest {
  const SimRunRequest({
    required this.app,
    required this.device,
    required this.dataFolder,
    this.background = false,
    this.fonts,
    this.sandbox,
    this.network,
    this.starter,
  });

  /// The app's iOS build: an `.app` folder or an `.ipa`, full path.
  final String app;

  /// The device profile id (`A`, `B`; C-53).
  final String device;

  /// The simulator's data folder (`--data-dir` of the window).
  final String dataFolder;

  /// Open the window without taking the focus.
  final bool background;

  // studio: 050 (pack1) — the stand-in system font folder (the project's
  // Flutter SDK's material fonts), read where it lies, never copied; sent
  // as `fonts` of `run` (older simulator builds ignore the field). Null:
  // the simulator's own default.
  final String? fonts;

  // studio: 050 (pack2) — P7-X-1, P7-X-3, C-61: the worker's sandbox
  // (`appcontainer`), its network mode (`open`, `internet_only`, `offline`)
  // and who started the run (`studio` or `terminal`, for the window's status
  // line). Null fields are not sent (older simulator builds ignore them).
  final String? sandbox;
  final String? network;
  final String? starter;
}

/// studio: 050 (pack2) — P7-S-5: a [SimWindowStarter] that puts every window
/// into [job] at once, before it can start a worker (the window starts one
/// only on `run`, which is sent after `sim_ready`). The worker, a child of
/// the window, is then in the job too. A window the job refuses is ended:
/// no simulator process runs outside the job (`sim.job_failed`).
@internal
SimWindowStarter simStarterInJob(SimWindowStarter start, SimJob job) =>
    (window, arguments) async {
      final process = await start(window, arguments);
      if (!job.hold(process.pid)) {
        process.kill();
        throw const SimRunFailed(
          'sim.job_failed',
          'The simulator could not be put into its Windows job object, so it '
              'could not be ended safely with this command; it was not '
              'started.',
          'Run the command again; if it keeps happening, restart Windows and '
              'report it.',
        );
      }
      return process;
    };

/// Talks to the simulator window for one command of the CLI.
@internal
final class SimSessionRunner {
  SimSessionRunner({
    required this.install,
    required this.start,
    required this.event,
    this.plant = SimPlant.none,
    this.readyTimeout = const Duration(seconds: 30),
    this.runTimeout = const Duration(seconds: 120),
    this.listTimeout = const Duration(seconds: 10),
  });

  /// The window program's arguments for the window-free device list.
  static const simListArguments = ['--list-devices'];

  final SimInstall install;
  final SimWindowStarter start;

  /// Writes the CLI's NDJSON events.
  final SimEmit event;
  final SimPlant plant;
  final Duration readyTimeout;
  final Duration runTimeout;
  final Duration listTimeout;

  /// The simulator's device profiles, as the simulator lists them (C-53):
  /// the `devices` answer (`devices`, `features`, `current`, `note`, ...).
  Future<Map<String, Object?>> devices({
    required String dataFolder,
    bool background = true,
  }) async {
    // studio: 050 (pack1) — without a window when the simulator can.
    if (await _listWithoutWindow() case final listed?) return listed;
    final bridge = await _open(dataFolder, background, quiet: true);
    try {
      final answer = await bridge.request('devices');
      if (!answer.ok) {
        throw SimRunFailed(
          answer.code!,
          answer.message!,
          answer.action ?? 'Check the simulator build.',
        );
      }
      return answer.result!;
    } finally {
      await bridge.close();
    }
  }

  /// Runs [request] until the app's run ends ([SimBridge.exited]), the window
  /// ends, or [input] ends (Studio has gone) or [interrupts] fires.
  ///
  /// [input] carries Studio's commands, one per line.
  Future<void> run(
    SimRunRequest request, {
    required Stream<String> input,
    Stream<void> interrupts = const Stream.empty(),
  }) async {
    final bridge = await _open(request.dataFolder, request.background);
    final answer = await bridge.request(
      'run',
      args: {
        'app': request.app,
        'device': request.device,
        'mode': 'release',
        'fonts': ?request.fonts,
        'sandbox': ?request.sandbox,
        'network': ?request.network,
        'starter': ?request.starter,
      },
      timeout: runTimeout,
    );
    if (!answer.ok) {
      event('sim_error', {
        'code': answer.code,
        'message': answer.message,
        'action': answer.action,
      });
      await bridge.close();
      throw SimRunFailed(
        answer.code!,
        answer.message!,
        answer.action,
        exitCode: 5,
      );
    }
    final launch = answer.result!['launch'];
    if (launch is Map && launch['notices'] is List) {
      for (final notice in launch['notices'] as List) {
        if (notice is String) event('notice', {'message': notice});
      }
    }
    final stop = Completer<void>();
    final inputs = input.listen(
      bridge.onStudioLine,
      onDone: () => stop.isCompleted ? null : stop.complete(),
      onError: (Object _) {},
    );
    final signals = interrupts.listen((_) {
      if (!stop.isCompleted) stop.complete();
    });
    Map<String, Object?>? exited;
    try {
      await Future.any<void>([
        bridge.exited.then((fields) => exited = fields),
        bridge.gone,
        stop.future,
      ]);
    } finally {
      await inputs.cancel();
      await signals.cancel();
    }
    // Studio has gone or Ctrl+C: closing the window's input stops the app.
    final windowCode = await bridge.close();
    exited ??= await bridge.exited.timeout(
      Duration.zero,
      onTimeout: () => const {},
    );
    if (exited!.isEmpty) {
      if (stop.isCompleted) return;
      event('sim_exited', {
        'code': windowCode,
        'reason': 'error',
        'text': 'The simulator window ended.',
      });
      throw SimRunFailed(
        'sim.window_ended',
        'The simulator window ended (exit code $windowCode).',
        'Run the app again.',
      );
    }
    final reason = exited!['reason'];
    if (reason == 'stopped' || reason == 'closed') return;
    final text = exited!['text'];
    throw SimRunFailed(
      'sim.app_ended',
      'The app ended in the simulator: $reason'
          '${text is String && text != reason ? ' ($text)' : ''}.',
      'Run the app again.',
    );
  }

  /// `--list-devices`: the window program prints the `devices` answer as one
  /// line and ends without opening a window or writing anything. Older
  /// simulator builds do not know the option (they end with exit code 2);
  /// then the list comes from a SimControl session as before.
  Future<Map<String, Object?>?> _listWithoutWindow() async {
    final SimWindowProcess process;
    try {
      process = await start(install.window, simListArguments);
    } on Object {
      return null;
    }
    try {
      final lines = process.lines.toList();
      final code = await process.exitCode.timeout(listTimeout);
      final all = await lines.timeout(
        const Duration(seconds: 2),
        onTimeout: () => const [],
      );
      if (code != 0) return null;
      for (final line in all) {
        final Object? value;
        try {
          value = jsonDecode(line);
        } on FormatException {
          continue;
        }
        if (value is Map<String, Object?> && value['devices'] is List) {
          return value;
        }
      }
      return null;
    } on TimeoutException {
      process.kill();
      return null;
    }
  }

  Future<SimBridge> _open(
    String dataFolder,
    bool background, {
    bool quiet = false,
  }) async {
    final SimWindowProcess window;
    try {
      window = await start(
        install.window,
        simWindowArguments(dataFolder: dataFolder, background: background),
      );
    } on SimRunFailed {
      rethrow;
    } on Object catch (error) {
      throw SimRunFailed(
        'sim.window_failed',
        'The simulator window could not be started: $error',
        'Check the simulator build in ${install.home}.',
      );
    }
    final bridge = SimBridge(
      window: window,
      event: quiet ? (_, _) {} : event,
      plant: plant,
    )..attach();
    final ready = await Future.any<Object?>([
      bridge.ready,
      bridge.gone,
    ]).timeout(readyTimeout, onTimeout: () => null);
    if (ready is! Map) {
      await bridge.close(grace: const Duration(seconds: 1));
      throw SimRunFailed(
        'sim.window_failed',
        'The simulator window did not start.',
        'Check the simulator build in ${install.home}.',
      );
    }
    return bridge;
  }
}

/// studio: 050 (pack2) — the sandbox kind of a run in one sentence (C-61,
/// P7-AC-14): the `sandbox` field of `sim_started`.
@internal
String simSandboxText(Object? sandbox) {
  if (sandbox is! Map) return 'Sandbox: not reported by this simulator.';
  final kind = sandbox['kind'];
  if (kind == 'appcontainer') {
    final caps = sandbox['capabilities'];
    final list = caps is List && caps.isNotEmpty
        ? caps.join(', ')
        : 'no capabilities';
    return 'Sandbox: AppContainer (${sandbox['profile']}), network '
        '${sandbox['network']} ($list).';
  }
  if (kind == 'weak') {
    return 'Sandbox: weaker mode (restricted token), shown because the '
        'AppContainer did not work on this PC.';
  }
  return 'Sandbox: none.';
}

/// A line for a person at a terminal (no `XCROSS_EVENTS=ndjson`), or null
/// for events that only programs need.
@internal
String? simDescribe(String type, Map<String, Object?> fields) {
  switch (type) {
    case 'sim_ready':
      return 'The simulator window is open.';
    case 'sim_started':
      return 'Started ${fields['app'] ?? 'the app'} in the simulator '
          '(profile ${fields['device']}, engine process ${fields['pid']}). '
          '${simSandboxText(fields['sandbox'])} '
          'Keys: q stop, o rotate, a light/dark, s screenshot, h home, l lock, '
          'm memory warning.';
    case 'sim_first_frame':
      return 'First frame after ${fields['ms']} ms.';
    case 'sim_ack':
      return '${fields['cmd']}: done.';
    case 'sim_error':
      final action = fields['action'];
      return '${fields['message']}${action is String ? ' $action' : ''}';
    case 'sim_screenshot':
      return 'Screenshot: ${fields['path']}';
    case 'sim_exited':
      return 'The app ended in the simulator (${fields['reason']}).';
    case 'notice':
      return '${fields['message']}';
  }
  return null;
}
