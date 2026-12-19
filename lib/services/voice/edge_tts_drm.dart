/// Edge Read Aloud 通道的 Sec-MS-GEC v2 令牌算法（纯 Dart 移植）。
///
/// 来源：本机 edge-tts 7.4.2 `drm.py`（`generate_sec_ms_gec_v2` / `_sha256_digest`
/// / `_cs64_digest`）逐字等价移植；本文件只做纯计算，不联网、不读写文件。
///
/// 仅用于 **dev 测试构建**（`APP_ENV=dev` + `CS_DEV_VOICE=true`）验证
/// S4_V1 / S4_V3 两个指定音色的真实听感；正式分发仍 fail-closed，
/// 且该自动化通道的生产使用需微软书面授权（见 D2 报告 P0 红线）。
library;

import 'dart:convert';
import 'dart:typed_data';

/// Edge Read Aloud 公共客户端令牌（与 edge-tts 7.4.2 `constants.py` 一致）。
const String kEdgeTrustedClientToken = '6A5AA1D4EAFF4E9FB37E23D68491D6F4';

/// 令牌版本串（对应 Chromium/Edge 143）。
const String kEdgeSecMsGecVersion = '2-143.0.3650.75';

/// Edge Read Aloud WebSocket 版本标识。
const String kEdgeBrowserVersion = '143.0.3650.75';

const double _winEpoch = 11644473600.0;
const int _u32 = 0xFFFFFFFF;

const List<int> _sha256Initial = <int>[
  0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
  0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
];
const List<int> _sha256State = <int>[
  0xFD9FBEA2, 0x91243CE7, 0xBE499094, 0xCD2E1E0A,
  0x6C006F49, 0x04BD35AB, 0xFEB0A7E4, 0x03EFFBD2,
];
const List<int> _sha256Schedule = <int>[
  0xEB24BF9E, 0x1558691F, 0xA0C09EE2, 0x0CFA32BA,
  0xA622EE8C, 0xD1DD9491, 0xC0DD25A0, 0xF9E70AB6,
  0xF0C31573, 0x7058CE4E, 0x7188E606, 0x00E5AB33,
  0xD258B060, 0x72766564,
];
const List<int> _sha256RoundConstants = <int>[
  0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5,
  0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
  0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3,
  0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
  0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC,
  0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
  0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7,
  0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
  0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13,
  0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
  0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3,
  0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
  0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5,
  0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
  0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208,
  0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
];
const int _sha256Adjustment = 0xC9DC06A7;
const int _sha256Sigma0Adjustment = 0x059C0B80;
const int _sha256Sigma1Adjustment = 0x000B92C0;

final List<int> _sha256BlockConstants = <int>[
  ..._sha256RoundConstants.sublist(0, 14),
  _sha256Adjustment,
  ..._sha256RoundConstants.sublist(15),
];

const List<List<int>> _cs64Coefficients = <List<int>>[
  <int>[0xE82E91B1, 0xB32700D0],
  <int>[0x44DE24C6, 0x88DFF51D],
  <int>[0x3BEB65BC, 0x29514038],
  <int>[0xC89C5933, 0xB328CBDF],
  <int>[0x8D1EC211, 0xD405B4D5],
  <int>[0x314EF5D5, 0x26E55F3C],
  <int>[0xE92491B1, 0x607801C6],
  <int>[0xF0A5B9D5, 0x82B2C1FB],
  <int>[0x06064CF3, 0xFA51A3DA],
  <int>[0xDA79FA60, 0x207CC464],
  <int>[0xBED20560, 0x3C3C74F3],
  <int>[0x89F9C9F8, 0xD2D14B61],
  <int>[0x35FA38C6, 0xBB04A2C1],
  <int>[0xCB49E3C6, 0xC5626167],
];
const int _cs64Factor = 0x82893933;
const int _cs64Adjustment0 = 0xF2F90B1A;
const int _cs64Adjustment1 = 0x0B1A0000;

int _rol16(int value) {
  final v = value & _u32;
  return ((v << 16) | (v >> 16)) & _u32;
}

int _rotr(int value, int shift) {
  final v = value & _u32;
  return ((v >> shift) | (v << (32 - shift))) & _u32;
}

int _sigma0(int value) =>
    ((value >> 7) ^
        (value << 25) ^
        (value >> 18) ^
        (value << 14) ^
        (value >> 3)) &
    _u32;

int _sigma1(int value) =>
    ((value >> 17) ^
        (value << 15) ^
        (value >> 19) ^
        (value << 13) ^
        (value >> 10)) &
    _u32;

List<int> _wordsLe4Even(Uint8List data) {
  final padLen = (4 - (data.length % 4)) % 4;
  final padded = Uint8List(data.length + padLen)..setRange(0, data.length, data);
  final words = <int>[];
  for (var i = 0; i < padded.length; i += 4) {
    words.add(padded[i] |
        (padded[i + 1] << 8) |
        (padded[i + 2] << 16) |
        (padded[i + 3] << 24));
  }
  if (words.length.isOdd) words.add(0);
  return words;
}

List<int> _sha256Rounds(List<int> state, List<int> words, int firstRound) {
  var a = state[0], b = state[1], c = state[2], d = state[3];
  var e = state[4], f = state[5], g = state[6], h = state[7];
  final constants =
      firstRound == 14 ? _sha256BlockConstants : _sha256RoundConstants;
  for (var i = firstRound; i < 64; i++) {
    final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
    final ch = g ^ (e & (f ^ g));
    final t1 = (h + s1 + ch + constants[i] + words[i]) & _u32;
    final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
    final maj = (a & b) | (c & (a | b));
    final t2 = (s0 + maj) & _u32;
    h = g;
    g = f;
    f = e;
    e = (d + t1) & _u32;
    d = c;
    c = b;
    b = a;
    a = (t1 + t2) & _u32;
  }
  return <int>[a, b, c, d, e, f, g, h];
}

void _expandSchedule(List<int> words, int firstWord) {
  for (var i = firstWord; i < 64; i++) {
    final x = words[i - 2];
    final y = words[i - 15];
    final s1 = _sigma1(x);
    final s0 = _sigma0(y);
    words.add((s1 + words[i - 7] + s0 + words[i - 16]) & _u32);
  }
}

List<int> _sha256Init(Uint8List data) {
  final words = List<int>.filled(14, 0, growable: true);
  words.add((data[0] << 16) | (data[1] << 8) | data[2]);
  words.add((data[3] << 24) | (data[4] << 16) | (data[5] << 8) | data[6]);
  for (var index = 16; index < 30; index++) {
    var value = _sha256Schedule[index - 16];
    if (index - 2 >= 14) {
      final s = _sigma1(words[index - 2]);
      value += index == 16 ? s ^ _sha256Sigma1Adjustment : s;
    }
    if (index - 7 >= 14) {
      value += words[index - 7];
    }
    if (index - 15 >= 14) {
      final s = _sigma0(words[index - 15]);
      value += index == 29 ? s ^ _sha256Sigma0Adjustment : s;
    }
    words.add(value & _u32);
  }
  words.add((_sigma1(words[28]) +
          words[23] +
          _sigma0(words[15]) +
          words[14] +
          _sha256Adjustment -
          _sha256RoundConstants[14]) &
      _u32);
  _expandSchedule(words, 31);
  final working = _sha256Rounds(_sha256State, words, 14);
  return <int>[
    for (var i = 0; i < 8; i++) (_sha256Initial[i] + working[i]) & _u32,
  ];
}

Uint8List _sha256Digest(Uint8List data) {
  if (data.length < 7) {
    throw ArgumentError('Token salt must contain at least seven bytes');
  }
  final length = 57 + data.length;
  final zeroCount = (55 - length) % 64;
  final tail = <int>[
    ...data.sublist(7),
    0x80,
    ...List<int>.filled(zeroCount, 0),
  ];
  final bitLen = length * 8;
  tail.addAll(<int>[
    for (var i = 7; i >= 0; i--) (bitLen >> (i * 8)) & 0xFF,
  ]);
  final padded = Uint8List.fromList(tail);
  var state = _sha256Init(Uint8List.sublistView(data, 0, 7));
  for (var offset = 0; offset < padded.length; offset += 64) {
    final words = <int>[
      for (var i = 0; i < 16; i++)
        (padded[offset + i * 4] << 24) |
            (padded[offset + i * 4 + 1] << 16) |
            (padded[offset + i * 4 + 2] << 8) |
            (padded[offset + i * 4 + 3]),
    ];
    _expandSchedule(words, 16);
    final working = _sha256Rounds(state, words, 0);
    state = <int>[
      for (var i = 0; i < 8; i++) (state[i] + working[i]) & _u32,
    ];
  }
  final out = Uint8List(32);
  for (var i = 0; i < 8; i++) {
    out[i * 4] = (state[i] >> 24) & 0xFF;
    out[i * 4 + 1] = (state[i] >> 16) & 0xFF;
    out[i * 4 + 2] = (state[i] >> 8) & 0xFF;
    out[i * 4 + 3] = state[i] & 0xFF;
  }
  return out;
}

List<int> _cs64Digest(Uint8List data, Uint8List digest) {
  final keyA = (digest[0] |
          (digest[1] << 8) |
          (digest[2] << 16) |
          (digest[3] << 24)) |
      1;
  final keyB = (digest[4] |
          (digest[5] << 8) |
          (digest[6] << 16) |
          (digest[7] << 24)) |
      1;
  final factors = <int>[
    (keyA * _cs64Factor) & _u32,
    (keyB * _cs64Factor) & _u32,
  ];
  final terms = <int>[
    for (var i = 0; i < _cs64Coefficients.length; i++)
      (_cs64Coefficients[i][0] * factors[i % 2]) & _u32,
  ];
  final offsets = <int>[
    for (var i = 0; i < _cs64Coefficients.length; i++)
      _cs64Coefficients[i][1],
  ];
  final payload = Uint8List(data.length + 1)..setRange(1, data.length + 1, data);
  final words = _wordsLe4Even(payload);
  for (var index = 0; index < words.length; index++) {
    final word = words[index];
    var term = word * (index.isEven ? keyA : keyB);
    var offset =
        _rol16(word) * (index.isEven ? 0xEF0569FB : 0xC31713DB);
    if (index == 0) {
      term += _cs64Adjustment0 * factors[0];
      offset += _cs64Adjustment1;
    }
    terms.add(term & _u32);
    offsets.add(offset & _u32);
  }
  var swapAcc = 0;
  var swapLast = 0;
  var state = 0;
  var acc = 0;
  for (var index = 0; index < terms.length; index += 2) {
    final x = terms[index];
    final y = terms[index + 1];
    var t = _rol16((offsets[index] + x) & _u32);
    var q = (t * 0x76F50F34) & _u32;
    swapAcc += ((_rol16(q) * 0xC3EFEA97) + q) & _u32;
    t = _rol16((offsets[index + 1] + y) & _u32);
    q = (t * 0x1881CE3C) & _u32;
    swapLast = ((_rol16(q) * 0x35BD1EC9) + q) & _u32;
    swapAcc = (swapAcc + swapLast) & _u32;

    state = (state * keyA + x) & _u32;
    state = (_rol16(state) * 0xCF98B111) & _u32;
    state = (_rol16(state) * 0x87085B9F) & _u32;
    state = (_rol16(state) * 0x12CEB96D) & _u32;
    state = (_rol16(state) * 0x257E1D83) & _u32;
    acc += state;
    t = (state * keyB + y) & _u32;
    t = (_rol16(t) * 0xA27416F5) & _u32;
    t = (_rol16(t) * 0xD38396FF) & _u32;
    state =
        (_rol16((_rol16(t) * 0x7C932B89) & _u32) * 0xBFA49F69) & _u32;
    acc = (acc + state) & _u32;
  }
  final first = (swapLast ^ state) & _u32;
  final second = (swapAcc ^ acc) & _u32;
  return <int>[
    first & 0xFF,
    (first >> 8) & 0xFF,
    (first >> 16) & 0xFF,
    (first >> 24) & 0xFF,
    second & 0xFF,
    (second >> 8) & 0xFF,
    (second >> 16) & 0xFF,
    (second >> 24) & 0xFF,
  ];
}

String _hexUpper(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write((b & 0xFF).toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString().toUpperCase();
}

/// 计算 v2 令牌 `<16 hex>-<64 hex>`。
///
/// [unixTimestamp] 仅用于测试注入固定时间；为 null 用当前 UTC 时间。
String generateSecMsGecV2({double? unixTimestamp, String? token}) {
  var ticks = unixTimestamp ??
      (DateTime.now().toUtc().millisecondsSinceEpoch / 1000.0);
  ticks += _winEpoch;
  ticks -= ticks % 300.0;
  ticks *= 1e7;
  final strToHash =
      '${ticks.toStringAsFixed(0)}${token ?? kEdgeTrustedClientToken}';
  final data = Uint8List.fromList(ascii.encode(strToHash));
  final digest = _sha256Digest(data);
  final cs64 = _cs64Digest(data, digest);
  return '${_hexUpper(cs64)}-${_hexUpper(digest)}';
}
