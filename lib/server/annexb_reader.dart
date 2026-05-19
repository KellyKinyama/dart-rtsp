import 'dart:io';
import 'dart:typed_data';

/// Reads H.264 NAL units from an Annex-B formatted byte buffer.
///
/// Annex-B uses start codes `0x000001` or `0x00000001` between NAL units.
/// This reader returns the raw NAL unit bytes (without the start code).
class AnnexBReader {
  final Uint8List _data;

  AnnexBReader(this._data);

  factory AnnexBReader.fromFile(String path) {
    return AnnexBReader(File(path).readAsBytesSync());
  }

  /// Returns all NAL units in the buffer.
  List<Uint8List> readAll() {
    final positions = _findStartCodes();
    final nalus = <Uint8List>[];
    for (var i = 0; i < positions.length; i++) {
      final start = positions[i].nalStart;
      final end = i + 1 < positions.length
          ? positions[i + 1].codeStart
          : _data.length;
      if (end > start) {
        nalus.add(Uint8List.sublistView(_data, start, end));
      }
    }
    return nalus;
  }

  List<_StartCode> _findStartCodes() {
    final out = <_StartCode>[];
    var i = 0;
    while (i + 2 < _data.length) {
      if (_data[i] == 0 && _data[i + 1] == 0) {
        if (_data[i + 2] == 1) {
          out.add(_StartCode(i, i + 3));
          i += 3;
          continue;
        }
        if (i + 3 < _data.length && _data[i + 2] == 0 && _data[i + 3] == 1) {
          out.add(_StartCode(i, i + 4));
          i += 4;
          continue;
        }
      }
      i++;
    }
    return out;
  }
}

class _StartCode {
  final int codeStart;
  final int nalStart;
  _StartCode(this.codeStart, this.nalStart);
}

/// H.264 NAL unit types of interest.
class NaluType {
  static const int sliceNonIdr = 1;
  static const int sliceIdr = 5;
  static const int sei = 6;
  static const int sps = 7;
  static const int pps = 8;
  static const int aud = 9;

  static int of(Uint8List nalu) => nalu[0] & 0x1F;
}
