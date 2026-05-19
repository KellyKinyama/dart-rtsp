
import 'dboolhuff.dart';

int vp8TreeRead(BoolDecoder bc, List<int> tree, List<int> probs, int pOff) {
  int i = 0;
  while (true) {
    int bit = bc.readBit(probs[pOff + (i >> 1)]);
    i = tree[i + bit];
    if (i <= 0) return -i;
  }
}
