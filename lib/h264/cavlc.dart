// lib/h264/cavlc.dart
import 'bitstream.dart';

class CavlcDecoder {
  List<int> decodeResidual(BitStreamReader bs, int maxCoeff) {
    int coeffCount = bs.readUE();
    int trailingOnes = bs.readUE();

    final coeffs = List<int>.filled(maxCoeff, 0);

    for (int i = 0; i < coeffCount; i++) {
      coeffs[i] = bs.readSE();
    }

    return coeffs;
  }
}