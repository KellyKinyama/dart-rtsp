
import 'dart:typed_data';
import 'dboolhuff.dart';
import 'onyxd_int.dart';

int vp8DecodeFrame(Uint8List data, VP8D_COMP decoder) {
  if (data.length < 3) return -1;

  int first = data[0];
  decoder.common.isKeyframe = ((first & 1) == 0);
  decoder.common.showFrame = ((first >> 4) & 1) == 1;

  int firstPartition = (first >> 5) |
      (data[1] << 3) |
      (data[2] << 11);

  int offset = 3;

  if (decoder.common.isKeyframe) {
    offset += 7;
    decoder.common.width =
        (data[6] | ((data[7] & 0x3F) << 8));
    decoder.common.height =
        (data[8] | ((data[9] & 0x3F) << 8));

    decoder.mbCols = (decoder.common.width + 15) >> 4;
    decoder.mbRows = (decoder.common.height + 15) >> 4;
  }

  if (offset + firstPartition > data.length) return -1;

  decoder.boolDecoder.start(data, offset, firstPartition);

  if (decoder.common.isKeyframe) {
    decoder.boolDecoder.readLiteral(2);
  }

  print("Parsed VP8 frame");
  print("Keyframe: ${decoder.common.isKeyframe}");
  print("Size: ${decoder.common.width}x${decoder.common.height}");
  return 0;
}
