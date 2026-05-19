import 'dart:typed_data';

class FrameBuffer {
  Uint8List? lastFrame;
  Uint8List? current;

  void saveAsReference(Uint8List frame) {
    lastFrame = Uint8List.fromList(frame);
  }
}