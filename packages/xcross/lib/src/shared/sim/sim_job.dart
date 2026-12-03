// studio: 050 (pack2) — crash isolation (P7-S-5, EN-08, T-M2-262): every
// simulator process belongs to one Windows job object of this CLI process,
// with kill-on-close. The CLI holds the only handle, so when the CLI ends
// in any way (end of run, Ctrl+C, closed terminal, Studio ending it, a force
// quit) Windows ends the window and the worker at once: no orphan stays.
// The window starts the worker itself, so the worker is in this job too
// (a child of a process in a job is in that job). The composition root picks
// the job for its host.
@internal
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

/// Puts processes into the simulator's job object.
@internal
abstract interface class SimJob {
  /// Adds the process [pid] to the job; false when it cannot.
  bool hold(int pid);
}

/// Hosts without job objects (the simulator does not run there).
@internal
final class NoSimJob implements SimJob {
  const NoSimJob();

  @override
  bool hold(int pid) => true;
}

/// Windows without a usable job object: every hold fails, so no simulator
/// process runs without one.
@internal
final class RefusingSimJob implements SimJob {
  const RefusingSimJob();

  @override
  bool hold(int pid) => false;
}

/// The job object of this CLI process on Windows, made on first use and
/// never closed: Windows closes the handle when the process ends, and then
/// ends every process in the job (JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE).
@internal
final class WindowsSimJob implements SimJob {
  WindowsSimJob._(this._job, this._kernel);

  /// The job of this process, or null when Windows cannot make one.
  static WindowsSimJob? shared() => _instance ??= _make();

  static WindowsSimJob? _instance;

  /// JOBOBJECT_EXTENDED_LIMIT_INFORMATION is 144 bytes on x64; LimitFlags is
  /// at offset 16.
  static const _limitSize = 144;
  static const _limitFlagsOffset = 16;

  /// KILL_ON_JOB_CLOSE (0x2000) | DIE_ON_UNHANDLED_EXCEPTION (0x400): an
  /// unhandled exception ends a process at once, without a Windows error box
  /// that would keep a crashed process alive.
  static const limitFlags = 0x2000 | 0x400;

  final int _job;
  final DynamicLibrary _kernel;

  static WindowsSimJob? _make() {
    try {
      final kernel = DynamicLibrary.open('kernel32.dll');
      final create = kernel
          .lookupFunction<
            IntPtr Function(Pointer<Void>, Pointer<Utf16>),
            int Function(Pointer<Void>, Pointer<Utf16>)
          >('CreateJobObjectW');
      final setInfo = kernel
          .lookupFunction<
            Int32 Function(IntPtr, Int32, Pointer<Uint8>, Uint32),
            int Function(int, int, Pointer<Uint8>, int)
          >('SetInformationJobObject');
      // No security attributes: the handle is not inherited, so the window
      // and the worker never hold the job open themselves.
      final job = create(nullptr, nullptr);
      if (job == 0) return null;
      final info = calloc<Uint8>(_limitSize);
      try {
        (info + _limitFlagsOffset).cast<Uint32>().value = limitFlags;
        // JobObjectExtendedLimitInformation = 9
        if (setInfo(job, 9, info, _limitSize) == 0) return null;
      } finally {
        calloc.free(info);
      }
      return WindowsSimJob._(job, kernel);
    } on Object {
      return null;
    }
  }

  @override
  bool hold(int pid) {
    final open = _kernel
        .lookupFunction<
          IntPtr Function(Uint32, Int32, Uint32),
          int Function(int, int, int)
        >('OpenProcess');
    final assign = _kernel
        .lookupFunction<Int32 Function(IntPtr, IntPtr), int Function(int, int)>(
          'AssignProcessToJobObject',
        );
    final close = _kernel
        .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
          'CloseHandle',
        );
    // PROCESS_SET_QUOTA | PROCESS_TERMINATE
    final process = open(0x0100 | 0x0001, 0, pid);
    if (process == 0) return false;
    try {
      return assign(_job, process) != 0;
    } finally {
      close(process);
    }
  }

  /// Whether the process [pid] is in this job (checks and diagnostics).
  bool contains(int pid) {
    final open = _kernel
        .lookupFunction<
          IntPtr Function(Uint32, Int32, Uint32),
          int Function(int, int, int)
        >('OpenProcess');
    final inJob = _kernel
        .lookupFunction<
          Int32 Function(IntPtr, IntPtr, Pointer<Int32>),
          int Function(int, int, Pointer<Int32>)
        >('IsProcessInJob');
    final close = _kernel
        .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
          'CloseHandle',
        );
    // PROCESS_QUERY_LIMITED_INFORMATION
    final process = open(0x1000, 0, pid);
    if (process == 0) return false;
    final result = calloc<Int32>();
    try {
      return inJob(process, _job, result) != 0 && result.value != 0;
    } finally {
      calloc.free(result);
      close(process);
    }
  }
}
