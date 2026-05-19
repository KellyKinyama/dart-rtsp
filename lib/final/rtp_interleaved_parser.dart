// lib/rtsp/rtp_interleaved_parser.dart
import 'dart:typed_data';

class RtpInterleavedParser {
  void pushBytes(Uint8List data, void Function(Uint8List nalu) emit) {
    int offset = 0;

    while (offset < data.length) {
      if (data[offset] != 0x24) return; // "$"

      int channel = data[offset + 1];
      int size = (data[offset + 2] << 8) | data[offset + 3];

      if (offset + 4 + size > data.length) return;

      final rtpPacket = data.sublist(offset + 4, offset + 4 + size);

      // Skip RTP header (12 bytes)
      final nalu = rtpPacket.sublist(12);

      emit(nalu);

      offset += 4 + size;
    }
  }
}