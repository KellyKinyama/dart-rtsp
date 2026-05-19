// lib/rtsp/h264_nalu_stream.dart
import 'dart:async';
import 'dart:typed_data';

class H264NaluStream {
  final controller = StreamController<Uint8List>.broadcast();
  Stream<Uint8List> get stream => controller.stream;
}