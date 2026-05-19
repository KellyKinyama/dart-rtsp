// vp8_codec.dart
//
// Pure Dart translation of your JS VP8 decoder wrapper.
// This file does NOT decode VP8; it only provides the API layer,
// just like the JS version. You will plug in your VP8 interface later.

import 'dart:typed_data';

import 'vp8_iface.dart';

/// Codec context (similar to vpx_codec_ctx_t)
class VpxCodecCtx {
  late VpxCodecIface iface;
  late String name;
  dynamic priv;
  int initFlags = 0;

  final config = _CodecConfig();
}

class _CodecConfig {
  final dec = _DecConfig();
}

class _DecConfig {
  // Later you can store VP8 config fields here (width, height, threads, etc.)
}

int VPX_CODEC_ABI_VERSION = 1;
int VPX_DECODER_ABI_VERSION = VPX_CODEC_ABI_VERSION + 3;

/// Helper (equivalent to get_alg_priv)
dynamic getAlgPriv(VpxCodecCtx ctx) => ctx.priv;

/// Initialize codec (wrapper)
int vpxCodecDecInit(
  VpxCodecCtx ctx,
  VpxCodecIface iface,
  dynamic cfg,
  int flags,
) {
  return vpxCodecDecInitVer(ctx, iface, cfg, flags, VPX_DECODER_ABI_VERSION);
}

/// Initialize decoder (real version)
int vpxCodecDecInitVer(
  VpxCodecCtx ctx,
  VpxCodecIface iface,
  dynamic cfg,
  int flags,
  int ver,
) {
  ctx.iface = iface;
  ctx.name = iface.name;
  ctx.priv = null;
  ctx.initFlags = flags;

  ctx.config.dec; // unused but matches JS

  // Call init on interface
  ctx.iface.init(ctx, null);
  return 0;
}

/// Equivalent to vpx_codec_decode()
int vpxCodecDecode(
  VpxCodecCtx ctx,
  Uint8List data,
  int dataSz,
  dynamic userPriv,
  int deadline,
) {
  return ctx.iface.dec.decode(
    getAlgPriv(ctx),
    data,
    dataSz,
    userPriv,
    deadline,
  );
}

/// Equivalent to vpx_codec_get_frame()
dynamic vpxCodecGetFrame(VpxCodecCtx ctx, dynamic iter) {
  return ctx.iface.dec.getFrame(ctx, iter);
}

/// Placeholder (same as JS)
void vpxCodecRegisterPutFrameCb() {}

void vpxCodecRegisterPutSliceCb() {}
