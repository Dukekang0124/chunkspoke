import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Float32 [-1,1] 单声道采样 → 16-bit PCM WAV（MediaPlayer 直接可读）。
Uint8List encodeWav(Float32List samples, int sampleRate) {
  final dataBytes = samples.length * 2;
  final out = Uint8List(44 + dataBytes);
  final bd = ByteData.sublistView(out);
  void tag(int offset, String s) {
    for (var i = 0; i < s.length; i++) {
      out[offset + i] = s.codeUnitAt(i);
    }
  }

  tag(0, 'RIFF');
  bd.setUint32(4, 36 + dataBytes, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little); // PCM
  bd.setUint16(22, 1, Endian.little); // mono
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, sampleRate * 2, Endian.little); // byte rate
  bd.setUint16(32, 2, Endian.little); // block align
  bd.setUint16(34, 16, Endian.little); // bits per sample
  tag(36, 'data');
  bd.setUint32(40, dataBytes, Endian.little);
  for (var i = 0; i < samples.length; i++) {
    final v = (samples[i].clamp(-1.0, 1.0) * 32767).round();
    bd.setInt16(44 + i * 2, v, Endian.little);
  }
  return out;
}

Future<File> writeWavFile(
    File target, Float32List samples, int sampleRate) async {
  await target.parent.create(recursive: true);
  await target.writeAsBytes(encodeWav(samples, sampleRate), flush: true);
  return target;
}

/// 波形时长（秒），用于审计对账。
double wavSeconds(Float32List samples, int sampleRate) =>
    sampleRate <= 0 ? 0 : samples.length / sampleRate;

/// 从 WAV 头解析时长（秒）。
///
/// 系统 TTS 输出的声道数/位深由各引擎决定，不能按 16-bit 单声道推算；
/// 只认头里的 byteRate 与 data 块长度。结构残缺或截断时返回 null。
double? wavDurationSecondsFromHeader(Uint8List bytes) {
  if (bytes.length < 12) return null;
  bool tagAt(int offset, String tag) {
    if (offset + tag.length > bytes.length) return false;
    for (var i = 0; i < tag.length; i++) {
      if (bytes[offset + i] != tag.codeUnitAt(i)) return false;
    }
    return true;
  }

  if (!tagAt(0, 'RIFF') || !tagAt(8, 'WAVE')) return null;
  final bd = ByteData.sublistView(bytes);
  int? byteRate;
  int? dataBytes;
  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final size = bd.getUint32(offset + 4, Endian.little);
    final body = offset + 8;
    if (tagAt(offset, 'fmt ') && size >= 12 && body + 12 <= bytes.length) {
      byteRate = bd.getUint32(body + 8, Endian.little);
    } else if (tagAt(offset, 'data')) {
      dataBytes = size;
      if (byteRate != null) break;
    }
    // chunk 按偶数字节对齐；size 越界说明文件残缺，直接终止扫描。
    if (size > bytes.length) break;
    offset = body + size + (size.isOdd ? 1 : 0);
  }
  if (byteRate == null || byteRate <= 0 || dataBytes == null || dataBytes <= 0) {
    return null;
  }
  return dataBytes / byteRate;
}

/// 读取 WAV 文件头时长；只读前 64KB（fmt/data 头远小于此）。
Future<double?> readWavDurationSeconds(File file) async {
  try {
    final raf = await file.open();
    try {
      final len = await raf.length();
      final n = len < 65536 ? len : 65536;
      return wavDurationSecondsFromHeader(await raf.read(n));
    } finally {
      await raf.close();
    }
  } catch (_) {
    return null;
  }
}

/// 峰值与 RMS：供取证脚本判断是否静音/削波，不做播放决策。
({double peak, double rms}) wavLevels(Float32List samples) {
  if (samples.isEmpty) return (peak: 0, rms: 0);
  var sum = 0.0;
  var peak = 0.0;
  for (final s in samples) {
    sum += s * s;
    peak = max(peak, s.abs());
  }
  return (peak: peak, rms: sqrt(sum / samples.length));
}

// ---------------------------------------------------------------------------
// MP3 时长（dev S4 在线音色走 MP3 缓存；正式路径 WAV 逻辑不变）。
// ---------------------------------------------------------------------------

const List<int> _kMp3BitrateV1L3 = <int>[
  0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0,
];
const List<int> _kMp3BitrateV2L3 = <int>[
  0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0,
];
const List<int> _kMp3SampleRateV1 = <int>[44100, 48000, 32000, 0];
const List<int> _kMp3SampleRateV2 = <int>[22050, 24000, 16000, 0];
const List<int> _kMp3SampleRateV2_5 = <int>[11025, 12000, 8000, 0];

/// 从 MP3 字节流帧头累计时长（秒）。CBR/VBR 均可用（按实际帧数）。
///
/// 只用于读取我们自己缓存的音频时长（时长校验用），不做解码/播放。
double? mp3DurationSecondsFromBytes(Uint8List bytes) {
  var offset = 0;
  // 跳过 ID3v2 标签。
  if (bytes.length >= 10 &&
      bytes[0] == 0x49 &&
      bytes[1] == 0x44 &&
      bytes[2] == 0x33) {
    final size = ((bytes[6] & 0x7F) << 21) |
        ((bytes[7] & 0x7F) << 14) |
        ((bytes[8] & 0x7F) << 7) |
        (bytes[9] & 0x7F);
    offset = 10 + size;
  }
  var seconds = 0.0;
  var frames = 0;
  var guard = 0;
  while (offset + 4 <= bytes.length && guard < 2000000) {
    guard++;
    if (bytes[offset] != 0xFF || (bytes[offset + 1] & 0xE0) != 0xE0) {
      offset++;
      continue;
    }
    final b1 = bytes[offset + 1];
    final versionBits = (b1 >> 3) & 0x03; // 3=MPEG1, 2=MPEG2, 0=MPEG2.5
    final layerBits = (b1 >> 1) & 0x03; // 1=Layer III
    if (versionBits == 1 || layerBits == 0) {
      offset++;
      continue;
    }
    final b2 = bytes[offset + 2];
    final bitrateIndex = (b2 >> 4) & 0x0F;
    final srIndex = (b2 >> 2) & 0x03;
    final padding = (b2 >> 1) & 0x01;
    if (bitrateIndex == 0 || bitrateIndex == 15 || srIndex == 3) {
      offset++;
      continue;
    }
    final isV1 = versionBits == 3;
    final bitrateKbps =
        (isV1 ? _kMp3BitrateV1L3 : _kMp3BitrateV2L3)[bitrateIndex];
    final sampleRate = (isV1
        ? _kMp3SampleRateV1
        : versionBits == 2
            ? _kMp3SampleRateV2
            : _kMp3SampleRateV2_5)[srIndex];
    if (bitrateKbps == 0 || sampleRate == 0) {
      offset++;
      continue;
    }
    final layer = 4 - layerBits; // 3=Layer I, 2=Layer II, 1=Layer III
    int samplesPerFrame;
    int frameLen;
    final bitrate = bitrateKbps * 1000;
    if (layer == 1) {
      samplesPerFrame = 384;
      frameLen = ((12 * bitrate / sampleRate) + padding).floor() * 4;
    } else if (layer == 2) {
      samplesPerFrame = 1152;
      frameLen = (144 * bitrate / sampleRate).floor() + padding;
    } else {
      if (isV1) {
        samplesPerFrame = 1152;
        frameLen = (144 * bitrate / sampleRate).floor() + padding;
      } else {
        samplesPerFrame = 576;
        frameLen = (72 * bitrate / sampleRate).floor() + padding;
      }
    }
    if (frameLen <= 0 || offset + frameLen > bytes.length + 4) {
      offset++;
      continue;
    }
    seconds += samplesPerFrame / sampleRate;
    frames++;
    offset += frameLen;
  }
  if (frames < 2 || seconds <= 0) return null;
  return seconds;
}

/// 自动识别 WAV / MP3 并返回时长（秒）；结构残缺返回 null。
double? audioDurationSecondsFromBytes(Uint8List bytes) {
  final wav = wavDurationSecondsFromHeader(bytes);
  if (wav != null) return wav;
  return mp3DurationSecondsFromBytes(bytes);
}

/// 只读文件头解析时长（WAV 头 / MP3 前若干帧），用于缓存命中时的廉价校验。
///
/// 不把整个文件读进内存；结构残缺仍返回 null，调用方应把缓存视为失效。
Future<double?> readAudioHeaderDurationSeconds(
  File file, {
  int headerBytes = 64 * 1024,
}) async {
  try {
    final len = await file.length();
    if (len <= 0 || len > 8 * 1024 * 1024) return null;
    final raf = await file.open();
    try {
      final bytes = await raf.read(headerBytes < len ? headerBytes : len);
      return audioDurationSecondsFromBytes(bytes);
    } finally {
      await raf.close();
    }
  } catch (_) {
    return null;
  }
}

/// 读取音频文件（WAV 或 MP3）时长；失败返回 null。
Future<double?> readAudioDurationSeconds(File file) async {
  try {
    final len = await file.length();
    if (len <= 0) return null;
    // 句级音频通常几 KB~几百 KB；超出 8MB 视为异常文件不解析。
    if (len > 8 * 1024 * 1024) return null;
    return audioDurationSecondsFromBytes(await file.readAsBytes());
  } catch (_) {
    return null;
  }
}
