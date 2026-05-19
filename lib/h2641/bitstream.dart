import 'dart:typed_data';

class BitStream {
  final Uint8List data;
  int bytePos = 0;
  int bitPos = 0;

  BitStream(this.data);

  int readBit() {
    final v = (data[bytePos] >> (7 - bitPos)) & 1;
    bitPos++;
    if (bitPos == 8) {
      bitPos = 0;
      bytePos++;
    }
    return v;
  }

  int readBits(int n) {
    int v = 0;
    for (int i = 0; i < n; i++) {
      v = (v << 1) | readBit();
    }
    return v;
  }

  int readUE() {
    int zeros = 0;
    while (readBit() == 0) zeros++;
    return (1 << zeros) - 1 + readBits(zeros);
  }

  int readSE() {
    int ue = readUE();
    int val = ((ue + 1) >> 1);
    return (ue & 1) == 0 ? -val : val;
  }
}