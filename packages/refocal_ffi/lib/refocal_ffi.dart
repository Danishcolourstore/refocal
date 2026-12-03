/// Thin bridge to the Refocal native core (native/include/enh.h).
///
/// Events arrive through one native port per session (`enh_job_start_port`, ADR-0005 after
/// S6): the VM copies each message, nothing crosses the boundary as a pointer, and posting to a
/// dead isolate is harmless. Jobs are destroyed only after their terminal event, so
/// `enh_job_destroy` never blocks the UI isolate (S6).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:refocal_core/refocal_core.dart';

import 'src/enh_bindings.g.dart';

export 'package:refocal_core/refocal_core.dart';

class RefocalNative {
  RefocalNative._(this._b, this._libPath) {
    final abi = _b.enh_abi_version();
    if (abi != ENH_ABI_VERSION) {
      throw StateError('libenh ABI $abi, bindings expect $ENH_ABI_VERSION');
    }
  }

  /// Opens libenh: the APK's libenh.so on Android, the linked framework on iOS.
  factory RefocalNative.open({String? path}) => RefocalNative._(EnhBindings(_open(path)), path);

  final EnhBindings _b;
  final String? _libPath;
  static bool _dartApiReady = false;

  String get version => _b.enh_version().cast<Utf8>().toDartString();

  /// Grains: retouch the original photo and stream a full-size JPEG/PNG on a worker.
  Future<void> retouchOriginal(String input, String output, Map<String, Object?> options) {
    final libPath = _libPath;
    final json = jsonEncode(options);
    return Isolate.run(() {
      final fn = RefocalNative._open(libPath).lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>),
        int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)
      >('enh_grains_retouch');
      final i = input.toNativeUtf8(), o = output.toNativeUtf8(), p = json.toNativeUtf8();
      try {
        RefocalNative._check(fn(i, p, o), 'retouch_original');
      } finally {
        malloc..free(i)..free(o)..free(p);
      }
    });
  }

  /// Throws [EnhException] (signature: mismatch; io; invalid hex) unless [path] has the
  /// SHA-256 [sha256Hex]. Streams the file on a helper isolate (packs are up to ~190 MB).
  Future<void> verifyFile(String path, String sha256Hex) {
    final libPath = _libPath;
    return Isolate.run(() {
      final b = EnhBindings(RefocalNative._open(libPath));
      final p = path.toNativeUtf8(), h = sha256Hex.toNativeUtf8();
      try {
        RefocalNative._check(b.enh_verify_file(p.cast(), h.cast()), 'verify_file');
      } finally {
        malloc
          ..free(p)
          ..free(h);
      }
    });
  }

  /// Unpacks [entry] of the offline pack [rfpackPath] to [dstPath] on a helper isolate, after
  /// the core has checked the archive's whole directory (SEC-INP-005). Throws [EnhException]:
  /// invalid (malformed or forbidden archive, no such entry), limit (over [maxBytes] or the
  /// archive limits), io.
  Future<void> rfpackExtract(String rfpackPath, String entry, String dstPath, int maxBytes) {
    final libPath = _libPath;
    return Isolate.run(() {
      final b = EnhBindings(RefocalNative._open(libPath));
      final r = rfpackPath.toNativeUtf8(), e = entry.toNativeUtf8(), d = dstPath.toNativeUtf8();
      try {
        RefocalNative._check(
          b.enh_rfpack_extract(r.cast(), e.cast(), d.cast(), maxBytes),
          'rfpack_extract',
        );
      } finally {
        malloc
          ..free(r)
          ..free(e)
          ..free(d);
      }
    });
  }

  /// Throws [EnhException] unless [sigPath] is a minisign signature of [msgPath] by one of
  /// [publicKeys] (the key lines of minisign .pub files, ADR-0011).
  void verifyMinisign(String msgPath, String sigPath, List<String> publicKeys) {
    final m = msgPath.toNativeUtf8(), s = sigPath.toNativeUtf8();
    final k = publicKeys.join(',').toNativeUtf8();
    try {
      _check(_b.enh_verify_minisign(m.cast(), s.cast(), k.cast()), 'verify_minisign');
    } finally {
      malloc
        ..free(m)
        ..free(s)
        ..free(k);
    }
  }

  /// The colour matrix of [id] at [amount] (FR-LOOK-*) in the layout of Flutter's
  /// `ColorFilter.matrix`: the export applies exactly this, so the editor previews with it.
  List<double> lookMatrix(LookId id, double amount) {
    final n = id.name.toNativeUtf8();
    final m = calloc<Float>(20);
    try {
      _check(_b.enh_look_matrix(n.cast(), amount, m), 'look_matrix');
      return List<double>.unmodifiable(m.asTypedList(20));
    } finally {
      malloc.free(n);
      calloc.free(m);
    }
  }

  /// The light leaks of a [width] x [height] result (FR-LOOK-003): a small opaque RGBA8 image
  /// the export stretches over the result (bilinear) and blends with "screen".
  ({int width, int height, Uint8List rgba}) lookLeaks(int width, int height) {
    const cap = ENH_LOOK_LEAKS_SIDE * ENH_LOOK_LEAKS_SIDE * 4;
    final buf = calloc<Uint8>(cap);
    final gw = calloc<Int32>(), gh = calloc<Int32>();
    try {
      _check(_b.enh_look_leaks(width, height, buf, cap, gw, gh), 'look_leaks');
      final n = gw.value * gh.value * 4;
      return (width: gw.value, height: gh.value, rgba: Uint8List.fromList(buf.asTypedList(n)));
    } finally {
      calloc
        ..free(buf)
        ..free(gw)
        ..free(gh);
    }
  }

  /// Starts the rotating log file shared by the core and the app (FR-SET-007, PRIV-LOG-002):
  /// [path] and `$path.1`, each at most [maxBytes].
  void openLog(String path, {int maxBytes = 2 << 20}) {
    final p = path.toNativeUtf8();
    try {
      _check(_b.enh_log_open(p.cast(), maxBytes), 'log_open');
    } finally {
      malloc.free(p);
    }
  }

  /// Writes one line; the core redacts paths and URIs before any sink (PRIV-LOG-001).
  void log(LogLevel level, String message) {
    final p = message.toNativeUtf8();
    try {
      _b.enh_log_write(level.code, p.cast());
    } finally {
      malloc.free(p);
    }
  }

  void setLogLevel(LogLevel min) => _b.enh_log_set_level(min.code);

  /// CPU/GPU description used for device tiers (ADR-0017).
  Map<String, Object?> deviceProbe() {
    final s = openSession(modelsDir: '', workDir: '');
    try {
      return s._probe();
    } finally {
      s.close();
    }
  }

  RefocalSession openSession({
    required String modelsDir,
    required String workDir,
    String cacheDir = '',
    EnhBackend backend = EnhBackend.auto,
    String? tier,
    int cpuThreads = 0,
    String? previousExit, // 'native_crash' | 'os_kill' | null (crash sentinel, ADR-0016)
  }) {
    if (!_dartApiReady) {
      if (_b.enh_dart_init(NativeApi.initializeApiDLData) != 0) {
        throw StateError('enh_dart_init failed (Dart API DL version mismatch)');
      }
      _dartApiReady = true;
    }
    final strings = <Pointer<Utf8>>[];
    Pointer<Char> str(String? v) {
      if (v == null) return nullptr;
      final p = v.toNativeUtf8();
      strings.add(p);
      return p.cast();
    }

    final cfg = calloc<enh_session_config>();
    final out = calloc<Pointer<enh_session>>();
    try {
      cfg.ref
        ..struct_size = sizeOf<enh_session_config>()
        ..models_dir = str(modelsDir)
        ..work_dir = str(workDir)
        ..cache_dir = str(cacheDir)
        ..backend_pref = backend.code
        ..cpu_threads = cpuThreads
        ..tier = str(tier)
        ..previous_exit = str(previousExit);
      _check(_b.enh_session_create(cfg, out), 'session_create');
      return RefocalSession._(this, out.value);
    } finally {
      for (final p in strings) {
        malloc.free(p);
      }
      calloc
        ..free(cfg)
        ..free(out);
    }
  }

  static void _check(int code, String what) {
    final s = EnhStatus.fromCode(code);
    if (s != EnhStatus.ok) throw EnhException(s, what);
  }

  static DynamicLibrary _open(String? path) {
    if (path != null) return DynamicLibrary.open(path);
    final env = Platform.environment['REFOCAL_LIBENH'];
    if (env != null && env.isNotEmpty) return DynamicLibrary.open(env);
    if (Platform.isAndroid || Platform.isLinux) return DynamicLibrary.open('libenh.so');
    if (Platform.isIOS || Platform.isMacOS) return DynamicLibrary.process();
    throw UnsupportedError('Refocal native core: unsupported platform');
  }
}

enum LogLevel {
  debug(ENH_LOG_DEBUG),
  info(ENH_LOG_INFO),
  warn(ENH_LOG_WARN),
  error(ENH_LOG_ERROR);

  const LogLevel(this.code);
  final int code;
}

enum EnhBackend {
  auto(0),
  vulkan(1),
  cpu(2);

  const EnhBackend(this.code);
  final int code;
}

class RefocalSession {
  RefocalSession._(this._native, this._ptr) {
    _port.listen(_onMessage);
  }

  final RefocalNative _native;
  final Pointer<enh_session> _ptr;
  final _port = ReceivePort('refocal-session');
  final _jobs = <int, RefocalJob>{};
  int _nextToken = 1;
  bool _closed = false;

  EnhBindings get _b => _native._b;

  Map<String, Object?> _probe() {
    final out = calloc<Pointer<Char>>();
    try {
      RefocalNative._check(_b.enh_device_probe(_ptr, out), 'device_probe');
      final json = out.value.cast<Utf8>().toDartString();
      _b.enh_free(out.value.cast());
      return jsonDecode(json) as Map<String, Object?>;
    } finally {
      calloc.free(out);
    }
  }

  /// Starts a job from a request (schema 1, see native/core/src/job/job.hpp).
  RefocalJob start(Map<String, Object?> request) {
    final req = jsonEncode({'schema': 1, ...request}).toNativeUtf8();
    final out = calloc<Pointer<enh_job>>();
    try {
      RefocalNative._check(_b.enh_job_create(_ptr, req.cast(), out), 'job_create');
      return _launch(out.value, request['job_id'] as String);
    } finally {
      malloc.free(req);
      calloc.free(out);
    }
  }

  /// Continues a paused or interrupted job from its directory (checkpoint, ADR-0004).
  RefocalJob resume(String jobDir) {
    final dir = jobDir.toNativeUtf8();
    final out = calloc<Pointer<enh_job>>();
    try {
      RefocalNative._check(_b.enh_job_resume(_ptr, dir.cast(), out), 'job_resume');
      return _launch(out.value, jobDir.split('/').where((s) => s.isNotEmpty).last);
    } finally {
      malloc.free(dir);
      calloc.free(out);
    }
  }

  RefocalJob _launch(Pointer<enh_job> ptr, String jobId) {
    final job = RefocalJob._(this, ptr, _nextToken++, jobId);
    _jobs[job.token] = job;
    final st = _b.enh_job_start_port(ptr, _port.sendPort.nativePort, job.token);
    if (st != ENH_OK) {
      _jobs.remove(job.token);
      _b.enh_job_destroy(ptr);
      RefocalNative._check(st, 'job_start');
    }
    return job;
  }

  void _onMessage(dynamic msg) {
    final m = msg as List;
    final job = _jobs[m[0] as int];
    if (job == null) return; // late event of a destroyed job (S6): ignore
    final payload = jsonDecode(m[5] as String) as Map<String, Object?>;
    final ev = JobEvent.fromNative(m[1] as int, m[3] as int, m[4] as int, payload);
    if (ev == null) return;
    job._deliver(ev);
    if (ev.isTerminal) {
      _jobs.remove(job.token);
      _b.enh_job_destroy(job._ptr); // worker has finished: returns immediately
    }
  }

  /// Encodes the job's result into [dst] on a helper isolate (can take seconds); any number of
  /// times from one result (FR-EXP-007).
  ///
  /// [format]: jpeg | png | webp, or the two HEIC steps (FR-EXP-002): rgba (raw pixels for the
  /// platform encoder, with the thumbnail) and heic, which adds the metadata to the platform's
  /// file [heifInput]. [quality]: JPEG and lossy WebP; [lossless]: WebP only.
  /// [strength] 0..1 blends the result with a Lanczos upscale of the input (FR-ENH-005); below 1
  /// the input file must still exist. [look] is applied after it (FR-LOOK-*).
  /// Metadata (ADR-0018): the source EXIF is carried without GPS unless [keepGps] and without
  /// it at all unless [exif]; [aiMarker] writes the XMP DigitalSourceType marker.
  /// [thumbnail]: also writes a JPEG of the exported pixels there, <= [thumbnailMaxSide] px and
  /// without metadata (the history preview, FR-HIST-001); it is not left behind on failure.
  Future<Map<String, Object?>> export(
    String jobDir,
    String dst, {
    String format = 'jpeg',
    int quality = 92,
    bool lossless = false,
    double strength = 1,
    Look? look,
    bool exif = true,
    bool keepGps = false,
    bool aiMarker = true,
    String? thumbnail,
    int thumbnailMaxSide = 512,
    String? heifInput,
  }) async {
    final libPath = _native._libPath;
    final sessionAddr = _ptr.address;
    final json = await Isolate.run(() {
      final b = EnhBindings(RefocalNative._open(libPath));
      final dir = jobDir.toNativeUtf8();
      final opt = jsonEncode({
        'format': format,
        'quality': quality,
        'lossless': lossless,
        'strength': strength,
        'look': ?look?.toJson(),
        'metadata': {'exif': exif, 'gps': keepGps, 'ai_marker': aiMarker},
        if (thumbnail != null) 'thumbnail': {'path': thumbnail, 'max_side': thumbnailMaxSide},
        'heif_input': ?heifInput,
      }).toNativeUtf8();
      final d = dst.toNativeUtf8();
      final out = calloc<Pointer<Char>>();
      try {
        final st = b.enh_export(
          Pointer.fromAddress(sessionAddr),
          dir.cast(),
          opt.cast(),
          d.cast(),
          out,
        );
        RefocalNative._check(st, 'export');
        final s = out.value.cast<Utf8>().toDartString();
        b.enh_free(out.value.cast());
        return s;
      } finally {
        malloc
          ..free(dir)
          ..free(opt)
          ..free(d);
        calloc.free(out);
      }
    });
    return jsonDecode(json) as Map<String, Object?>;
  }

  /// The device micro-benchmark (ADR-0017, 05 §6.2) on a helper isolate (seconds): per backend
  /// time on a 128 px tile and the GPU gate, the fastest healthy backend and the tier for
  /// [ramBytes]. See native/core/src/policy/benchmark.hpp for the result.
  Future<Map<String, Object?>> benchmark({required int ramBytes, int runs = 5}) async => jsonDecode(
    await _callJson(_benchmark, 'benchmark', jsonEncode({'runs': runs, 'ram_bytes': ramBytes})),
  ) as Map<String, Object?>;

  /// What Auto needs to know about the photo at [inputPath] (FR-ENH-007): size, noise and faces
  /// (the bundled detector). Decodes the whole photo on a helper isolate (up to a second or
  /// two); waits for a running job's current tile.
  Future<PhotoAnalysis> analyze(String inputPath) async => PhotoAnalysis.fromJson(
    jsonDecode(await _callJson(_analyze, 'analyze', inputPath)) as Map<String, Object?>,
  );

  static int _benchmark(
    EnhBindings b,
    Pointer<enh_session> s,
    Pointer<Char> a,
    Pointer<Pointer<Char>> o,
  ) => b.enh_benchmark(s, a, o);

  static int _analyze(
    EnhBindings b,
    Pointer<enh_session> s,
    Pointer<Char> a,
    Pointer<Pointer<Char>> o,
  ) => b.enh_analyze(s, a, o);

  /// Runs a `(session, const char* arg, char** out_json)` call on a helper isolate.
  Future<String> _callJson(
    int Function(EnhBindings, Pointer<enh_session>, Pointer<Char>, Pointer<Pointer<Char>>) call,
    String name,
    String arg,
  ) {
    final libPath = _native._libPath;
    final sessionAddr = _ptr.address;
    return Isolate.run(() {
      final b = EnhBindings(RefocalNative._open(libPath));
      final a = arg.toNativeUtf8();
      final out = calloc<Pointer<Char>>();
      try {
        RefocalNative._check(call(b, Pointer.fromAddress(sessionAddr), a.cast(), out), name);
        final s = out.value.cast<Utf8>().toDartString();
        b.enh_free(out.value.cast());
        return s;
      } finally {
        malloc.free(a);
        calloc.free(out);
      }
    });
  }

  /// 0 T0, 1 T1, 2 T2: tile size and memory budget of later jobs (ADR-0017).
  void setTier(int tier) => _b.enh_set_tier(_ptr, tier);

  void setGpuAllowed(bool allowed) => _b.enh_set_gpu_allowed(_ptr, allowed ? 1 : 0);
  void setMemoryPressure(int level) => _b.enh_set_memory_pressure(_ptr, level);
  void setThermal(int level) => _b.enh_set_thermal(_ptr, level);

  /// Cancels running jobs, waits for their terminal events, then frees the session.
  Future<void> dispose() async {
    final jobs = [..._jobs.values];
    for (final j in jobs) {
      j.cancel();
    }
    await Future.wait(jobs.map((j) => j.done.then((_) {}, onError: (_) {})));
    close();
  }

  /// Frees the session; all jobs must have finished (see [dispose]).
  void close() {
    if (_closed) return;
    if (_jobs.isNotEmpty) throw StateError('session has running jobs; use dispose()');
    _closed = true;
    _b.enh_session_destroy(_ptr);
    _port.close();
  }
}

class RefocalJob {
  RefocalJob._(this._session, this._ptr, this.token, this.jobId);

  final RefocalSession _session;
  final Pointer<enh_job> _ptr;
  final int token;
  final String jobId;
  final _events = StreamController<JobEvent>.broadcast();
  final _done = Completer<JobResult>();
  bool _finished = false;

  Stream<JobEvent> get events => _events.stream;

  /// Completes with the result, or with a [JobFailure] (cancelled, paused, error).
  Future<JobResult> get done => _done.future;

  void _deliver(JobEvent ev) {
    _events.add(ev);
    if (ev is DoneEvent) {
      _finished = true;
      _done.complete(ev.result);
      unawaited(_events.close());
    } else if (ev is FailedEvent) {
      _finished = true;
      _done.completeError(JobFailure(ev));
      unawaited(_events.close());
    }
  }

  void cancel() {
    if (!_finished) _session._b.enh_job_cancel(_ptr);
  }

  void pause() {
    if (!_finished) _session._b.enh_job_pause(_ptr);
  }

  /// Answers a [NeedsUserEvent], e.g. `{'scale': 2, 'fast2': true}`.
  void answer(Map<String, Object?> answer) {
    if (_finished) return;
    final a = jsonEncode(answer).toNativeUtf8();
    try {
      RefocalNative._check(_session._b.enh_job_answer(_ptr, a.cast()), 'job_answer');
    } finally {
      malloc.free(a);
    }
  }
}

class JobFailure implements Exception {
  JobFailure(this.event);
  final FailedEvent event;
  EnhStatus get status => event.status;

  @override
  String toString() =>
      'JobFailure(${status.name}${event.message == null ? '' : ': ${event.message}'})';
}

/// One tile of a [RefocalViewer]: [width] x [height] RGBA8.
class ViewerTile {
  const ViewerTile(this.width, this.height, this.rgba);
  final int width, height;
  final Uint8List rgba;
}

/// Tiles of a finished job for the CompareViewer (06 §5): regions of the result (source 0)
/// and of the original scaled to it (source 1), rendered by the core from the BandStore on a
/// dedicated isolate, in the order asked. See `enh_viewer_render` in enh.h.
class RefocalViewer {
  RefocalViewer._(this._requests, this._replies, this._exit);

  final SendPort _requests;
  final ReceivePort _replies, _exit;
  final _pending = <int, Completer<ViewerTile>>{};
  int _next = 0;
  bool _closed = false;

  /// Throws [EnhException] when [jobDir] has no finished result.
  static Future<RefocalViewer> open(RefocalNative native, String jobDir) async {
    final b = native._b;
    final dir = jobDir.toNativeUtf8();
    final out = calloc<Pointer<enh_viewer>>();
    final int addr;
    try {
      RefocalNative._check(b.enh_viewer_open(dir.cast(), out), 'viewer_open');
      addr = out.value.address;
    } finally {
      malloc.free(dir);
      calloc.free(out);
    }
    final replies = ReceivePort('refocal-viewer'), exit = ReceivePort('refocal-viewer-exit');
    final ready = Completer<SendPort>();
    late final RefocalViewer viewer;
    replies.listen((m) {
      if (m is SendPort) return ready.complete(m);
      final [int id, int status, int w, int h, TransferableTypedData? data] = m as List;
      final c = viewer._pending.remove(id);
      if (c == null) return;
      if (status == ENH_OK) {
        c.complete(ViewerTile(w, h, data!.materialize().asUint8List()));
      } else {
        c.completeError(EnhException(EnhStatus.fromCode(status), 'viewer_render'));
      }
    });
    await Isolate.spawn(_worker, (replies.sendPort, native._libPath, addr), onExit: exit.sendPort);
    viewer = RefocalViewer._(await ready.future, replies, exit);
    return viewer;
  }

  /// [x], [y], [w], [h] in result pixels, reduced by [factor]. Throws [EnhException].
  Future<ViewerTile> render(int source, int x, int y, int w, int h, int factor) {
    if (_closed) throw StateError('viewer closed');
    final id = _next++;
    final c = _pending[id] = Completer<ViewerTile>();
    _requests.send([id, source, x, y, w, h, factor]);
    return c.future;
  }

  /// Finishes the tiles asked for, then frees the core's viewer.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _requests.send(null);
    await _exit.first;
    _replies.close();
    _exit.close();
    for (final c in _pending.values) {
      c.completeError(StateError('viewer closed'));
    }
    _pending.clear();
  }

  static void _worker((SendPort, String?, int) args) {
    final (replies, libPath, addr) = args;
    final b = EnhBindings(RefocalNative._open(libPath));
    final v = Pointer<enh_viewer>.fromAddress(addr);
    final requests = ReceivePort();
    replies.send(requests.sendPort);
    requests.listen((m) {
      if (m == null) {
        b.enh_viewer_close(v);
        requests.close();
        return;
      }
      final [int id, int src, int x, int y, int w, int h, int f] = m as List;
      final ow = (w + f - 1) ~/ f, oh = (h + f - 1) ~/ f, n = ow * oh * 4;
      final buf = malloc<Uint8>(n);
      try {
        final st = b.enh_viewer_render(v, src, x, y, w, h, f, buf, n);
        replies.send([
          id,
          st,
          ow,
          oh,
          if (st == ENH_OK) TransferableTypedData.fromList([buf.asTypedList(n)]) else null,
        ]);
      } finally {
        malloc.free(buf);
      }
    });
  }
}
