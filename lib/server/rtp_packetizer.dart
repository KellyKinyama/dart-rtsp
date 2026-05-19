import 'dart:typed_data';

/// RTP H.264 packetizer following RFC 6184.
///
/// Produces single NAL unit packets when the NAL fits in MTU, otherwise
/// FU-A fragmented packets.
class RtpH264Packetizer {
  static const int defaultMaxPayload = 1400;

  final int payloadType;
  final int ssrc;
  final int maxPayload;

  int _sequenceNumber;

  RtpH264Packetizer({
    required this.payloadType,
    required this.ssrc,
    int initialSequenceNumber = 0,
    this.maxPayload = defaultMaxPayload,
  }) : _sequenceNumber = initialSequenceNumber & 0xFFFF;

  /// Packetize a single NAL unit into one or more RTP packets.
  /// `marker` should be true for the last packet of an access unit.
  List<Uint8List> packetize({
    required Uint8List nalu,
    required int rtpTimestamp,
    required bool marker,
  }) {
    if (nalu.isEmpty) return const [];
    if (nalu.length <= maxPayload) {
      return [
        _buildPacket(payload: nalu, timestamp: rtpTimestamp, marker: marker),
      ];
    }
    return _fragmentFuA(nalu: nalu, timestamp: rtpTimestamp, marker: marker);
  }

  List<Uint8List> _fragmentFuA({
    required Uint8List nalu,
    required int timestamp,
    required bool marker,
  }) {
    final naluHeader = nalu[0];
    final nri = naluHeader & 0x60;
    final type = naluHeader & 0x1F;

    final body = Uint8List.sublistView(nalu, 1);
    // Reserve 2 bytes for FU indicator + FU header.
    final chunkSize = maxPayload - 2;
    final packets = <Uint8List>[];
    var offset = 0;
    while (offset < body.length) {
      final remaining = body.length - offset;
      final size = remaining > chunkSize ? chunkSize : remaining;
      final isStart = offset == 0;
      final isEnd = (offset + size) == body.length;

      final fuIndicator = nri | 28; // FU-A type = 28
      var fuHeader = type & 0x1F;
      if (isStart) fuHeader |= 0x80;
      if (isEnd) fuHeader |= 0x40;

      final payload = Uint8List(2 + size);
      payload[0] = fuIndicator;
      payload[1] = fuHeader;
      payload.setRange(2, 2 + size, body, offset);

      packets.add(
        _buildPacket(
          payload: payload,
          timestamp: timestamp,
          marker: marker && isEnd,
        ),
      );
      offset += size;
    }
    return packets;
  }

  Uint8List _buildPacket({
    required Uint8List payload,
    required int timestamp,
    required bool marker,
  }) {
    final packet = Uint8List(12 + payload.length);
    final view = ByteData.sublistView(packet);

    // V=2, P=0, X=0, CC=0
    packet[0] = 0x80;
    packet[1] = (marker ? 0x80 : 0x00) | (payloadType & 0x7F);
    view.setUint16(2, _sequenceNumber, Endian.big);
    view.setUint32(4, timestamp & 0xFFFFFFFF, Endian.big);
    view.setUint32(8, ssrc, Endian.big);
    packet.setRange(12, packet.length, payload);

    _sequenceNumber = (_sequenceNumber + 1) & 0xFFFF;
    return packet;
  }
}
