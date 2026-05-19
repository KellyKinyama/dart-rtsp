
import 'dart:typed_data';

abstract class VpxDecoderApi {
  int decode(dynamic ctx, Uint8List data, int dataSz, dynamic userPriv, int deadline);
  dynamic getFrame(dynamic ctx, dynamic iter);
}

abstract class VpxCodecIface {
  String get name;
  VpxDecoderApi get dec;
  void init(dynamic ctx, dynamic data);
}
