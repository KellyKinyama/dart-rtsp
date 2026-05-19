// lib/h264/bitstream.dart
import 'dart:typed_data';

class BitStreamReader {
  final Uint8List data;
  int bytePos = 0;
  int bitPos = 0;

  BitStreamReader(this.data);

  int readBit() {
    final value = (data[bytePos] >> (7 - bitPos)) & 1;
    bitPos++;
    if (bitPos == 8) {
      bitPos = 0;
      bytePos++;
    }
    return value;
  }

  int readBits(int count) {
    int v = 0;
    for (int i = 0; i < count; i++) {
      v = (v << 1) | readBit();
    }
    return v;
  }

  int readUE() {
    int zeros = 0;
    while (readBit() == 0) zeros++;
    int value = (1 << zeros) - 1 + readBits(zeros);
    return value;
  }

  int readSE() {
    int ue = readUE();
    int val = ((ue + 1) >> 1);
    return ue % 2 == 0 ? -val : val;
  }
}
