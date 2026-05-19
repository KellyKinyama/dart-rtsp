class H264Idct {
  static final List<List<int>> _transform = [
    [1, 1, 1, 1],
    [2, 1, -1, -2],
    [1, -1, -1, 1],
    [1, -2, 2, -1]
  ];

  void inverse4x4(List<int> coeff, List<int> out) {
    final tmp = List<int>.filled(16, 0);

    // horizontal
    for (int y = 0; y < 4; y++) {
      for (int x = 0; x < 4; x++) {
        tmp[y * 4 + x] =
            _transform[x][0] * coeff[y * 4 + 0] +
            _transform[x][1] * coeff[y * 4 + 1] +
            _transform[x][2] * coeff[y * 4 + 2] +
            _transform[x][3] * coeff[y * 4 + 3];
      }
    }

    // vertical
    for (int x = 0; x < 4; x++) {
      for (int y = 0; y < 4; y++) {
        out[y * 4 + x] =
            _transform[y][0] * tmp[0 * 4 + x] +
            _transform[y][1] * tmp[1 * 4 + x] +
            _transform[y][2] * tmp[2 * 4 + x] +
            _transform[y][3] * tmp[3 * 4 + x];
      }
    }
  }
}