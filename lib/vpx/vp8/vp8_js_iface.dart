
import 'dart:typed_data';
import 'vp8_iface.dart';
import 'onyxd_int.dart';
import 'onyxd_if.dart';

class VpxCodecVP8Js extends VpxCodecIface {
  @override
  String get name => "VP8 Decoder (pure Dart partial)";

  @override
  VpxDecoderApi get dec => _VP8DecoderApi();

  @override
  void init(dynamic ctx, dynamic data) {
    ctx.priv = VP8D_COMP();
  }
}

class _VP8DecoderApi extends VpxDecoderApi {
  @override
  int decode(dynamic ctx, Uint8List data, int dataSz, userPriv, int deadline) {
    return vp8dxReceiveCompressedData(ctx.priv, dataSz, data, deadline);
  }

  @override
  dynamic getFrame(dynamic ctx, iter) {
    return null;
  }
}
