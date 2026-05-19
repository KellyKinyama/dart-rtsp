// lib/h264/cavlc.dart
import 'bitstream.dart';

class Cavlc {
  List<int> decodeResidual(BitStream bs, int maxCoeffs) {
    final coeffToken = _readCoeffToken(bs);
    final totalCoeff = coeffToken.totalCoeff;
    final trailingOnes = coeffToken.trailingOnes;

    if (totalCoeff == 0) {
      return List<int>.filled(maxCoeffs, 0);
    }

    // ---- Trailing ones ----
    final levels = <int>[];
    for (int i = 0; i < trailingOnes; i++) {
      final sign = bs.readBit();
      levels.add(sign == 1 ? -1 : 1);
    }

    // ---- Levels ----
    int levelSuffixSize = trailingOnes > 0 ? 1 : 0;
    final remaining = totalCoeff - trailingOnes;

    for (int i = 0; i < remaining; i++) {
      int prefix = 0;
      while (bs.readBit() == 1) prefix++;

      int levelCode;
      if (prefix == 0) {
        levelCode = 1;
      } else if (prefix < 14) {
        final suffix = levelSuffixSize > 0 ? bs.readBits(levelSuffixSize) : 0;
        levelCode = (prefix << levelSuffixSize) + suffix + 1;
      } else if (prefix == 14) {
        final suffix = bs.readBits(4);
        levelCode = 15 + suffix;
      } else {
        final suffix = bs.readBits(12);
        levelCode = 29 + suffix;
      }

      int level = (levelCode + 1) >> 1;
      if ((levelCode & 1) == 0) level = -level;

      levels.add(level);

      if (i == 0 && trailingOnes < 3) {
        levelSuffixSize = 1;
      } else if (levelSuffixSize < 6) {
        levelSuffixSize++;
      }
    }

    // ---- Total zeros ----
    final totalZeros = _readTotalZeros(bs, totalCoeff, maxCoeffs);

    // ---- Run before ----
    final runs = _readRunBefore(bs, totalCoeff, totalZeros);

    // ---- Reconstruct ----
    final coeffs = List<int>.filled(maxCoeffs, 0);

    int pos = maxCoeffs - 1;
    int l = 0;

    for (int i = totalCoeff - 1; i >= 0; i--) {
      pos -= runs[l];
      coeffs[pos] = levels[l];
      pos--;
      l++;
    }

    return coeffs;
  }

  // ---------------------------------------------------------------------------
  // coeff_token
  // ---------------------------------------------------------------------------

  _CoeffToken _readCoeffToken(BitStream bs) {
    int code = 0;

    for (int length = 1; length <= 16; length++) {
      code = (code << 1) | bs.readBit();

      final key = _CoeffTokenKey(length, code);
      if (_coeffTokenTable.containsKey(key)) {
        return _coeffTokenTable[key]!;
      }
    }

    throw Exception("Invalid coeff_token");
  }

  // ✅ Using a SAFE key object instead of illegal expressions
  static final Map<_CoeffTokenKey, _CoeffToken> _coeffTokenTable = {
    _CoeffTokenKey(1, 1): _CoeffToken(0, 0),
    _CoeffTokenKey(2, 2): _CoeffToken(1, 0),
    _CoeffTokenKey(3, 4): _CoeffToken(2, 0),
    _CoeffTokenKey(4, 8): _CoeffToken(1, 1),
    _CoeffTokenKey(5, 16): _CoeffToken(3, 0),
    _CoeffTokenKey(6, 32): _CoeffToken(2, 1),
    // Add more entries here when expanding
  };

  // ---------------------------------------------------------------------------
  // total_zeros
  // ---------------------------------------------------------------------------

  int _readTotalZeros(BitStream bs, int totalCoeff, int maxCoeffs) {
    if (totalCoeff == maxCoeffs) return 0;

    int code = 0;

    for (int length = 1; length <= 16; length++) {
      code = (code << 1) | bs.readBit();

      final key = _TotalZerosKey(totalCoeff, length, code);
      if (_totalZerosTable.containsKey(key)) {
        return _totalZerosTable[key]!;
      }
    }

    throw Exception("Invalid total_zeros");
  }

  static final Map<_TotalZerosKey, int> _totalZerosTable = {
    _TotalZerosKey(1, 1, 1): 0,
    _TotalZerosKey(1, 2, 2): 1,
    _TotalZerosKey(1, 3, 4): 2,
    _TotalZerosKey(1, 4, 8): 3,

    _TotalZerosKey(2, 1, 1): 0,
    _TotalZerosKey(2, 2, 2): 1,
    _TotalZerosKey(2, 3, 4): 2,
    _TotalZerosKey(2, 4, 8): 3,
    _TotalZerosKey(2, 5, 16): 4,
  };

  // ---------------------------------------------------------------------------
  // run_before
  // ---------------------------------------------------------------------------

  List<int> _readRunBefore(BitStream bs, int totalCoeff, int totalZeros) {
    final runs = <int>[];

    int zerosLeft = totalZeros;

    for (int i = 0; i < totalCoeff - 1; i++) {
      if (zerosLeft == 0) {
        runs.add(0);
        continue;
      }

      int code = 0;

      for (int length = 1; length <= 16; length++) {
        code = (code << 1) | bs.readBit();

        final key = _RunBeforeKey(zerosLeft, length, code);
        if (_runBeforeTable.containsKey(key)) {
          final r = _runBeforeTable[key]!;
          runs.add(r);
          zerosLeft -= r;
          break;
        }
      }
    }

    runs.add(zerosLeft);
    return runs;
  }

  static final Map<_RunBeforeKey, int> _runBeforeTable = {
    _RunBeforeKey(1, 1, 1): 0,
    _RunBeforeKey(1, 2, 2): 1,

    _RunBeforeKey(2, 1, 1): 0,
    _RunBeforeKey(2, 2, 2): 1,
    _RunBeforeKey(2, 3, 4): 2,
  };
}

// --- Helper structs ----------------------------------------------------------

class _CoeffToken {
  final int totalCoeff;
  final int trailingOnes;
  const _CoeffToken(this.totalCoeff, this.trailingOnes);
}

class _CoeffTokenKey {
  final int length;
  final int bits;
  const _CoeffTokenKey(this.length, this.bits);

  @override
  bool operator ==(Object other) =>
      other is _CoeffTokenKey && other.length == length && other.bits == bits;

  @override
  int get hashCode => length.hashCode ^ bits.hashCode;
}

class _TotalZerosKey {
  final int totalCoeff;
  final int length;
  final int bits;
  const _TotalZerosKey(this.totalCoeff, this.length, this.bits);

  @override
  bool operator ==(Object other) =>
      other is _TotalZerosKey &&
      other.totalCoeff == totalCoeff &&
      other.length == length &&
      other.bits == bits;

  @override
  int get hashCode => totalCoeff.hashCode ^ length.hashCode ^ bits.hashCode;
}

class _RunBeforeKey {
  final int zerosLeft;
  final int length;
  final int bits;
  const _RunBeforeKey(this.zerosLeft, this.length, this.bits);

  @override
  bool operator ==(Object other) =>
      other is _RunBeforeKey &&
      other.zerosLeft == zerosLeft &&
      other.length == length &&
      other.bits == bits;

  @override
  int get hashCode => zerosLeft.hashCode ^ length.hashCode ^ bits.hashCode;
}
