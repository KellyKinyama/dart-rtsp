import 'dart:typed_data';

import 'nalu_parser.dart';
import 'sps.dart';
import 'pps.dart';
import 'slice_header.dart';
import 'decoder_iframe.dart';
import 'decoder_baseline.dart';

class H264Decoder {
  final parser = NaluParser();
  final spsParser = SpsParser();
  final ppsParser = PpsParser();
  final sliceParser = SliceHeaderParser();

  final baseline = BaselineDecoder();

  SpsData? _sps;
  PpsData? _pps;

  SpsData? get sps => _sps;

  PpsData? get pps => _pps;

  Uint8List decode(Uint8List annexB) {
    final nalus = parser.parse(annexB);

    for (final nalu in nalus) {
      switch (nalu.type) {
        case 7:
          _sps = spsParser.parse(nalu.rbsp);
          continue;
        case 8:
          _pps = ppsParser.parse(nalu.rbsp);
          continue;
        case 5: // IDR
        case 1: // non-IDR P-slice
          return _decodeSlice(nalu.rbsp);
      }
    }

    return Uint8List(0);
  }

  Uint8List _decodeSlice(Uint8List rbsp) {
    final slice = sliceParser.parse(rbsp);

    final width = _sps!.width;
    final height = _sps!.height;

    // TODO:
    // Parse macroblocks + residuals + MVs
    //
    // For now, placeholder:
    final macroblocks = <List<int>>[];
    final motionVectors = <List<int>>[];

    final isI = slice.sliceType == 2 || slice.sliceType == 7;

    return baseline.decodeFrame(
      isIFrame: isI,
      width: width,
      height: height,
      macroblocks: macroblocks,
      motionVectors: isI ? null : motionVectors,
    );
  }
}
