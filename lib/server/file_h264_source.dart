import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'annexb_reader.dart';
import 'h264_source.dart';

/// Replays a raw H.264 Annex-B file at a fixed frame rate, looping forever.
/// Behaves like a live source so the same [RtspServer] code drives both.
class FileH264Source implements H264Source {
  final String path;
  final int frameRate;

  late final Uint8List _sps;
  late final Uint8List _pps;
  late final List<AccessUnit> _accessUnits;

  final StreamController<AccessUnit> _ctrl =
      StreamController<AccessUnit>.broadcast();
  Timer? _timer;
  int _index = 0;
  Duration _wallPts = Duration.zero;
  AccessUnit? _latestKey;

  FileH264Source({required this.path, this.frameRate = 25});

  @override
  Uint8List get sps => _sps;
  @override
  Uint8List get pps => _pps;
  @override
  Stream<AccessUnit> get accessUnits => _ctrl.stream;
  @override
  AccessUnit? get latestKeyframe => _latestKey;

  @override
  void requestKeyframe() {}

  @override
  Future<void> start() async {
    final file = File(path);
    if (!file.existsSync()) {
      throw FileSystemException('Video file not found', path);
    }
    final nalus = AnnexBReader(file.readAsBytesSync()).readAll();
    if (nalus.isEmpty) {
      throw StateError('No NAL units found in $path. Must be raw Annex-B.');
    }

    Uint8List? sps;
    Uint8List? pps;
    for (final n in nalus) {
      final t = NaluType.of(n);
      if (t == NaluType.sps) sps = n;
      if (t == NaluType.pps) pps = n;
      if (sps != null && pps != null) break;
    }
    if (sps == null || pps == null) {
      throw StateError(
        'Stream missing SPS/PPS. Encode with global headers '
        '(ffmpeg -bsf:v h264_mp4toannexb, x264 --repeat-headers).',
      );
    }
    _sps = sps;
    _pps = pps;

    _accessUnits = _groupAccessUnits(nalus, frameRate: frameRate);
    if (_accessUnits.isEmpty) {
      throw StateError('No access units assembled from $path');
    }
    _latestKey = _accessUnits.firstWhere(
      (a) => a.keyframe,
      orElse: () => _accessUnits.first,
    );

    final periodUs = (1000000 / frameRate).round();
    _timer = Timer.periodic(Duration(microseconds: periodUs), (_) => _tick());
  }

  void _tick() {
    if (_ctrl.isClosed) return;
    final au = _accessUnits[_index % _accessUnits.length];
    _index++;
    final out = AccessUnit(
      nalus: au.nalus,
      pts: _wallPts,
      keyframe: au.keyframe,
    );
    if (au.keyframe) _latestKey = out;
    _wallPts += Duration(microseconds: (1000000 / frameRate).round());
    _ctrl.add(out);
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    await _ctrl.close();
  }

  static List<AccessUnit> _groupAccessUnits(
    List<Uint8List> nalus, {
    required int frameRate,
  }) {
    final units = <AccessUnit>[];
    var pending = <Uint8List>[];
    var sawVcl = false;
    var pendingIsIdr = false;

    bool isVcl(int t) => t >= 1 && t <= 5;

    void flush() {
      if (pending.isEmpty) return;
      units.add(
        AccessUnit(
          nalus: pending,
          // pts is rewritten per-tick in [_tick]; placeholder here.
          pts: Duration.zero,
          keyframe: pendingIsIdr,
        ),
      );
      pending = <Uint8List>[];
      sawVcl = false;
      pendingIsIdr = false;
    }

    for (final n in nalus) {
      final t = NaluType.of(n);
      if (t == NaluType.aud) continue;
      if (isVcl(t)) {
        if (sawVcl) flush();
        pending.add(n);
        sawVcl = true;
        if (t == NaluType.sliceIdr) pendingIsIdr = true;
      } else {
        pending.add(n);
      }
    }
    flush();
    return units;
  }
}
