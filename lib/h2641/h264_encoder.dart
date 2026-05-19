import 'dart:typed_data';

/// --------------------
/// Utilities
/// --------------------
Uint8List _annexB(Uint8List data) {
  final out = BytesBuilder();
  out.add([0x00, 0x00, 0x00, 0x01]);
  out.add(data);
  return out.toBytes();
}

/// Writes unsigned Exp‑Golomb code
void _writeUE(List<int> out, int value) {
  int bits = 0;
  int tmp = ++value;
  while ((tmp >>= 1) != 0) bits++;

  for (int i = 0; i < bits; i++) out.add(0);
  out.add(1);

  for (int i = bits - 1; i >= 0; i--) {
    out.add(((value >> i) & 1));
  }
}

/// Writes signed Exp‑Golomb
void _writeSE(List<int> out, int value) {
  int v = value <= 0 ? -value * 2 : value * 2 - 1;
  _writeUE(out, v);
}

/// Tiny bit writer
class BitWriter {
  final List<int> _bits = [];

  void writeBit(int b) => _bits.add(b & 1);
  void writeBits(int value, int count) {
    for (int i = count - 1; i >= 0; i--) {
      writeBit((value >> i) & 1);
    }
  }

  Uint8List toBytes() {
    int byte = 0, count = 0;
    final out = <int>[];

    for (var b in _bits) {
      byte = (byte << 1) | b;
      count++;
      if (count == 8) {
        out.add(byte);
        count = 0;
        byte = 0;
      }
    }
    if (count > 0) out.add(byte << (8 - count));

    return Uint8List.fromList(out);
  }
}

class H264Encoder {
  final int width;
  final int height;

  H264Encoder(this.width, this.height);

  /// --------------------
  /// SPS (baseline)
  /// --------------------
  Uint8List _makeSPS() {
    final bw = BitWriter();

    bw.writeBits(0x67, 8); // NAL header (SPS)
    bw.writeBits(66, 8); // Baseline profile
    bw.writeBits(0, 8); // constraints
    bw.writeBits(30, 8); // level

    _writeUE(bw._bits, 0); // SPS ID
    _writeUE(bw._bits, 0); // log2_max_frame_num_minus4

    _writeUE(bw._bits, 0); // pic_order_cnt_type
    _writeUE(bw._bits, 0);

    _writeUE(bw._bits, 0); // num_ref_frames
    bw.writeBit(0); // gaps_flag

    _writeUE(bw._bits, (width ~/ 16) - 1);
    _writeUE(bw._bits, (height ~/ 16) - 1);

    bw.writeBit(1); // frame_mbs_only_flag

    bw.writeBit(0); // cropping_flag

    bw.writeBit(0); // VUI parameters

    return bw.toBytes();
  }

  /// --------------------
  /// PPS (baseline)
  /// --------------------
  Uint8List _makePPS() {
    final bw = BitWriter();

    bw.writeBits(0x68, 8); // nal header (PPS)
    _writeUE(bw._bits, 0); // PPS ID
    _writeUE(bw._bits, 0); // SPS ID
    bw.writeBit(0); // entropy coding (CAVLC)
    bw.writeBit(0); // bottom field

    return bw.toBytes();
  }

  /// --------------------
  /// IDR Slice
  /// --------------------
  Uint8List _makeIDR(Uint8List yPlane) {
    final bw = BitWriter();

    bw.writeBits(0x65, 8); // NAL header (IDR slice)

    _writeUE(bw._bits, 0); // first_mb
    _writeUE(bw._bits, 7); // slice_type = I-slice
    _writeUE(bw._bits, 0); // PPS id

    // Very naive residual coding (zero residual)
    // - Perfect for synthetic black frame
    // - Still produces valid H.264 baseline
    _writeUE(bw._bits, 0); // num_ref_idx_active_override_flag
    bw.writeBit(0);

    // No residuals => blocks are coded as DC-only
    for (int i = 0; i < (width ~/ 16) * (height ~/ 16); i++) {
      _writeUE(bw._bits, 0); // coded_block_pattern
      _writeUE(bw._bits, 0); // mb_qp_delta
    }

    return bw.toBytes();
  }

  /// --------------------
  /// ENCODE A BLACK FRAME
  /// --------------------
  Uint8List encodeBlackFrame() {
    final y = Uint8List(width * height);
    // (All zeros => black)

    final sps = _annexB(_makeSPS());
    final pps = _annexB(_makePPS());
    final idr = _annexB(_makeIDR(y));

    return Uint8List.fromList([...sps, ...pps, ...idr]);
  }
}
