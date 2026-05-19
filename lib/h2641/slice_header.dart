import 'dart:typed_data';
import 'bitstream.dart';

class SliceHeader {
  int firstMb;
  int sliceType;
  int picParameterSetId;

  SliceHeader(this.firstMb, this.sliceType, this.picParameterSetId);
}

class SliceHeaderParser {
  SliceHeader parse(Uint8List rbsp) {
    final bs = BitStream(rbsp);

    bs.readBits(8); // header

    final firstMb = bs.readUE();
    final sliceType = bs.readUE();
    final ppsId = bs.readUE();

    return SliceHeader(firstMb, sliceType, ppsId);
  }
}