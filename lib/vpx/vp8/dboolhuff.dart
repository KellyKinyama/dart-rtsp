
// dboolhuff.dart
class BoolDecoder {
  int range = 0;
  int value = 0;
  late List<int> input;
  int pos = 0;
  int inputLen = 0;
  int bitCount = 0;

  void start(List<int> data, int offset, int size) {
    if (size >= 2) {
      value = (data[offset] << 8) | data[offset + 1];
      input = data;
      pos = offset + 2;
      inputLen = size - 2;
    } else {
      value = 0;
      input = [];
      inputLen = 0;
    }
    range = 255;
    bitCount = 0;
  }

  int readBit(int prob) {
    int split = 1 + (((range - 1) * prob) >> 8);
    int v = value >> (bitCount & 7);
    int bit = v >= split ? 1 : 0;

    if (bit == 1) {
      value -= (split << (bitCount & 7));
      range -= split;
    } else {
      range = split;
    }

    while (range < 128) {
      range <<= 1;
      value <<= 1;
      bitCount--;
      if (bitCount < 0 && pos < input.length) {
        value |= input[pos++];
        bitCount += 8;
      }
    }
    return bit;
  }

  int readLiteral(int bits) {
    int v = 0;
    for (int i = 0; i < bits; i++) {
      v = (v << 1) | readBit(128);
    }
    return v;
  }
}
