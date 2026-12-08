// studio: 050 (pack2) — P7-S-5, P7-AC-11, T-M2-262: the simulator's windows
// go into this CLI's job object (kill-on-close); a window the job refuses is
// ended and the run refused (`sim.job_failed`).
import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:test/test.dart';
import 'package:xcross/src/shared/sim/sim_job.dart';
import 'package:xcross/src/shared/sim/sim_locator.dart';
import 'package:xcross/src/shared/sim/sim_run.dart';

import 'fake_sim_window.dart';

/// A job that records what it was asked to hold.
@internal
final class FakeSimJob implements SimJob {
  FakeSimJob({required this.answer});

  final bool answer;
  final held = <int>[];

  @override
  bool hold(int pid) {
    held.add(pid);
    return answer;
  }
}

void main() {
  const install = SimInstall(
    window: r'D:\sim\sim-window2.exe',
    home: r'D:\sim',
    layout: 'bundle',
  );
  const request = SimRunRequest(
    app: r'D:\apps\xs_phone.app',
    device: 'A',
    dataFolder: r'D:\data',
    sandbox: 'appcontainer',
    network: 'offline',
    starter: 'terminal',
  );

  test(
    'P7-S-5 T-M2-262 every window goes into the job before anything is '
    'sent to it; the run names its sandbox, network mode and starter',
    () async {
      final window = FakeSimWindow(pid: 777)
        ..onCommand = (c) => c['cmd'] == 'run' ? {'pid': 9} : null;
      final job = FakeSimJob(answer: true);
      final sentBeforeHold = <int>[];
      final runner = SimSessionRunner(
        install: install,
        start: simStarterInJob((_, _) async => window, job),
        event: (type, fields) {
          if (job.held.isEmpty) sentBeforeHold.add(0);
        },
      );
      final input = StreamController<String>();
      final done = runner.run(request, input: input.stream);
      await settle();
      expect(job.held, [777]);
      expect(sentBeforeHold, isEmpty);
      expect(window.received.single['args'], {
        'app': r'D:\apps\xs_phone.app',
        'device': 'A',
        'mode': 'release',
        'sandbox': 'appcontainer',
        'network': 'offline',
        'starter': 'terminal',
      });
      await input.close();
      await done;
    },
  );

  test('P7-S-5 T-M2-262 a window the job refuses is ended and the run is '
      'refused with sim.job_failed (no process outside the job)', () async {
    final window = FakeSimWindow(pid: 778);
    final runner = SimSessionRunner(
      install: install,
      start: simStarterInJob((_, _) async => window, FakeSimJob(answer: false)),
      event: (_, _) {},
    );
    await expectLater(
      runner.run(request, input: const Stream.empty()),
      throwsA(
        isA<SimRunFailed>()
            .having((e) => e.code, 'code', 'sim.job_failed')
            .having((e) => e.action, 'action', isNotEmpty),
      ),
    );
    expect(window.killed, isTrue);
    expect(window.received, isEmpty, reason: 'nothing was sent to it');
  });

  test('C-61 P7-AC-14 the terminal line names the sandbox kind', () {
    expect(
      simSandboxText({
        'kind': 'appcontainer',
        'profile': 'xcross.sim.test.A',
        'network': 'open',
        'capabilities': ['internetClient', 'privateNetworkClientServer'],
      }),
      'Sandbox: AppContainer (xcross.sim.test.A), network open '
      '(internetClient, privateNetworkClientServer).',
    );
    expect(
      simSandboxText({
        'kind': 'appcontainer',
        'profile': 'xcross.sim.test.B',
        'network': 'offline',
        'capabilities': <String>[],
      }),
      contains('network offline (no capabilities)'),
    );
    expect(simSandboxText({'kind': 'none'}), 'Sandbox: none.');
    expect(simSandboxText(null), contains('not reported'));
    expect(
      simDescribe('sim_started', {
        'app': 'xs_phone',
        'device': 'A',
        'pid': 9,
        'sandbox': {'kind': 'appcontainer', 'profile': 'p', 'network': 'open'},
      }),
      contains('Sandbox: AppContainer (p)'),
    );
  });

  test('P7-S-5 T-M2-262 a real process goes into the real job object of this '
      'process (Windows)', () async {
    final job = WindowsSimJob.shared();
    expect(job, isNotNull, reason: 'Windows makes the job object');
    final held = await Process.start('ping', ['-n', '20', '127.0.0.1']);
    final other = await Process.start('ping', ['-n', '20', '127.0.0.1']);
    try {
      expect(job!.contains(held.pid), isFalse);
      expect(job.hold(held.pid), isTrue);
      expect(job.contains(held.pid), isTrue);
      expect(job.contains(other.pid), isFalse);
    } finally {
      held.kill();
      other.kill();
      await held.exitCode;
      await other.exitCode;
    }
  }, skip: Platform.isWindows ? false : 'Windows job objects');
}
