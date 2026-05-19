
import 'dart:typed_data';
import 'onyxd_int.dart';
import 'decodeframe.dart';

void vp8dxReceiveCompressedData(VP8D_COMP pbi,
    int size,
    Uint8List source,
    int deadline) {
  vp8DecodeFrame(source, pbi);
}
