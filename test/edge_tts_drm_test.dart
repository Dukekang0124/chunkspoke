// Edge Read Aloud v2 令牌算法移植校验：与 edge-tts 7.4.2（Python）参考向量逐字一致。
import 'package:flutter_test/flutter_test.dart';
import 'package:chunkspoke_flutter/services/voice/edge_tts_drm.dart';

void main() {
  test('Sec-MS-GEC v2 令牌与 Python edge-tts 7.4.2 参考向量一致', () {
    const vectors = <(double, String)>[
      (0.0, '52BC7A17B50DFEC9-28C4394775C8751CD2F6859C030C06DB1489ACAB3B3A7651831FC26895177ED6'),
      (1766000000.0, '1440210458CDAC90-E43109B802C1057B5276E6A8F6B216100B036D9DC967AD3953FBC37922E7A32E'),
      (1766000001.0, '1440210458CDAC90-E43109B802C1057B5276E6A8F6B216100B036D9DC967AD3953FBC37922E7A32E'),
      (1766000299.0, '7D293CB9B3F1B8BC-A3EF9CC5E880CEA3BB39186BE6D4AE65A3C86DE83B735E62879FA7B883EAB252'),
      (1766000300.0, '7D293CB9B3F1B8BC-A3EF9CC5E880CEA3BB39186BE6D4AE65A3C86DE83B735E62879FA7B883EAB252'),
      (1766038860.75, 'AE7891A2783AC1D0-D0D7BAD3F37C45444426287CEBF13392A2CA5F7A98CEA4722467CE64F8DD6C80'),
      (1799999999.0, '8DD724B1AF1AEBDA-7EAB32704E1EBDC4C7D8109CC130E2B31826441D7C07CA6E8118FBCE8902837E'),
    ];
    for (final (ts, expected) in vectors) {
      expect(generateSecMsGecV2(unixTimestamp: ts), expected,
          reason: 'timestamp=$ts');
    }
  });

  test('令牌格式：16 位十六进制-64 位十六进制，5 分钟窗口内稳定', () {
    final a = generateSecMsGecV2(unixTimestamp: 1766000500.0);
    final b = generateSecMsGecV2(unixTimestamp: 1766000699.0);
    expect(a, b);
    expect(RegExp(r'^[0-9A-F]{16}-[0-9A-F]{64}$').hasMatch(a), isTrue);
  });
}
