import 'dart:typed_data';

class Nalu {
  final int type;
  final Uint8List rbsp;
  Nalu(this.type, this.rbsp);
}