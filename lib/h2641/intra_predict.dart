class IntraPredict {
  void predictDC(List<int> out, int above, int left) {
    int v = ((above + left) >> 1);
    for (int i = 0; i < 16; i++) out[i] = v;
  }
}