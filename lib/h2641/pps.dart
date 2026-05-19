import 'dart:typed_data';
import 'bitstream.dart';

class PpsData {
  final int id;
  final int spsId;
  PpsData(this.id, this.spsId);
}

class PpsParser {
  PpsData parse(Uint8List rbsp) {
    final bs = BitStream(rbsp);
    bs.readBits(8);

    int ppsId = bs.readUE();
    int spsId = bs.readUE();

    return PpsData(ppsId, spsId);
  }
}
