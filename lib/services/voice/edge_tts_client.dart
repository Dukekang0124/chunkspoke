/// Edge Read Aloud 在线语音客户端（仅 dev 测试构建使用）。
///
/// 用途：dev 测试包用 S4_V1 / S4_V3 的**真实原始音色**（Edge TTS / Azure Neural
/// `en-US-AvaMultilingualNeural` / `en-US-AndrewMultilingualNeural`）做整产品试听。
/// 这两个音源是云端音色，本机没有本地模型/权重；因此本客户端**需要网络**，
/// 不提供离线合成，也不做任何「离线」宣称。
///
/// 协议与 edge-tts 7.4.2 等价（WebSocket + SSML + Sec-MS-GEC v2 令牌），
/// 只负责「文本 → MP3 字节」，不做缓存、不播放。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'edge_tts_drm.dart';

/// Edge Read Aloud 端点。
const String kEdgeReadAloudBase =
    'speech.platform.bing.com/consumer/speech/synthesize/readaloud';
const String kEdgeReadAloudWss =
    'wss://$kEdgeReadAloudBase/edge/v1?TrustedClientToken=$kEdgeTrustedClientToken';
const String kEdgeOutputFormatMp3 = 'audio-24khz-48kbitrate-mono-mp3';
const String kEdgeUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36 Edg/143.0.0.0';

/// 客户端错误分类：UI 必须据此给出明确原因，禁止静默换声。
enum EdgeTtsErrorCode { network, rejected, timeout, noAudio, protocol, cancelled }

/// 边缘在线合成失败（含可读中文原因，直接给用户看）。
class EdgeTtsException implements Exception {
  EdgeTtsException(this.code, this.message, {this.cause});

  final EdgeTtsErrorCode code;
  final String message;
  final Object? cause;

  @override
  String toString() => 'EdgeTtsException(${code.name}): $message';
}

/// 合成传输抽象：测试用假实现注入，不联网。
abstract class EdgeTtsTransport {
  Future<Uint8List> synthesize({
    required String voiceId,
    required String text,
    required double rateFactor,
  });
}

/// 与 edge-tts 7.4.2 一致的语音名转换：
/// `en-US-AvaMultilingualNeural` → `Microsoft Server Speech Text to Speech Voice (en-US, AvaMultilingualNeural)`。
String edgeSpeechVoiceName(String voiceId) {
  final m = RegExp(r'^([a-z]{2,})-([A-Z]{2,})-(.+Neural)$').firstMatch(voiceId);
  if (m == null) return voiceId;
  var lang = m.group(1)!;
  var region = m.group(2)!;
  var name = m.group(3)!;
  final dash = name.indexOf('-');
  if (dash != -1) {
    region = '$region-${name.substring(0, dash)}';
    name = name.substring(dash + 1);
  }
  return 'Microsoft Server Speech Text to Speech Voice ($lang-$region, $name)';
}

/// 播放倍率 → Edge prosody rate 串（`+0%` / `-25%` / `+25%`）。
String edgeRateString(double factor) {
  var f = factor.isFinite && factor > 0 ? factor : 1.0;
  if (f > 2.0) f = 2.0;
  if (f < 0.5) f = 0.5;
  final percent = ((f - 1.0) * 100).round();
  return '${percent >= 0 ? '+' : ''}$percent%';
}

/// 清理服务端不兼容控制字符（与 edge-tts `remove_incompatible_characters` 一致：替换为空格）。
String edgeSanitizeText(String text) {
  final chars = text.runes.map((code) {
    if ((code >= 0 && code <= 8) ||
        (code >= 11 && code <= 12) ||
        (code >= 14 && code <= 31)) {
      return 0x20;
    }
    return code;
  });
  return String.fromCharCodes(chars);
}

/// XML 文本转义（& < >）。
String edgeEscapeXml(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

/// 超长文本切块：优先换行/空格，保证每块 UTF-8 字节数 ≤ [maxBytes]。
List<String> edgeSplitText(String text, {int maxBytes = 2000}) {
  final out = <String>[];
  var rest = text;
  while (utf8.encode(rest).length > maxBytes) {
    // 按字符逐个累加，找到不超过上限的切点。
    var bytes = 0;
    var cut = 0;
    var lastBreak = -1;
    for (final rune in rest.runes) {
      final ch = String.fromCharCode(rune);
      final n = utf8.encode(ch).length;
      if (bytes + n > maxBytes) break;
      bytes += n;
      cut += ch.length;
      if (ch == '\n' || ch == ' ') lastBreak = cut;
    }
    var at = lastBreak > 0 ? lastBreak : cut;
    if (at <= 0) at = 1;
    // 不切在 XML 实体中间（&amp; 等）。
    final head = rest.substring(0, at);
    final amp = head.lastIndexOf('&');
    if (amp >= 0 && !head.substring(amp).contains(';')) at = amp;
    if (at <= 0) at = 1;
    final piece = rest.substring(0, at).trim();
    if (piece.isNotEmpty) out.add(piece);
    rest = rest.substring(at).trimLeft();
  }
  final tail = rest.trim();
  if (tail.isNotEmpty) out.add(tail);
  return out;
}

/// 解析二进制帧中的音频数据；非音频/无内容返回 null。
Uint8List? parseEdgeBinaryFrame(List<int> frame) {
  if (frame.length < 2) return null;
  final headerLength = (frame[0] << 8) | frame[1];
  if (headerLength + 2 > frame.length) return null;
  final header = latin1.decode(frame.sublist(2, 2 + headerLength));
  final lower = header.toLowerCase();
  if (!lower.contains('path:audio')) return null;
  if (!lower.contains('content-type:audio/mpeg')) return null;
  final data = frame.sublist(2 + headerLength);
  if (data.isEmpty) return null;
  return data is Uint8List ? data : Uint8List.fromList(data);
}

String _uuidHex() {
  final rnd = Random.secure();
  final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
  bytes[6] = (bytes[6] & 0x0F) | 0x40;
  bytes[8] = (bytes[8] & 0x3F) | 0x80;
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

String _muid() {
  final rnd = Random.secure();
  final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString().toUpperCase();
}

String _dateString() {
  // 与 edge-tts `date_to_string()` 同形（JavaScript 风格 UTC 串）。
  const weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  final now = DateTime.now().toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${weekdays[now.weekday - 1]} ${months[now.month - 1]} ${two(now.day)} '
      '${now.year} ${two(now.hour)}:${two(now.minute)}:${two(now.second)} '
      'GMT+0000 (Coordinated Universal Time)';
}

String _ssml({required String voiceName, required String rate, required String text}) {
  return "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='en-US'>"
      "<voice name='$voiceName'>"
      "<prosody pitch='+0Hz' rate='$rate' volume='+0%'>$text</prosody>"
      '</voice></speak>';
}

/// 真实 Edge Read Aloud 客户端（dart:io WebSocket）。
class EdgeTtsClient implements EdgeTtsTransport {
  EdgeTtsClient({
    HttpClient Function()? clientFactory,
    this.connectTimeout = const Duration(seconds: 12),
    this.receiveTimeout = const Duration(seconds: 45),
    this.maxRetries = 1,
  }) : _clientFactory = clientFactory ?? HttpClient.new;

  final HttpClient Function() _clientFactory;
  final Duration connectTimeout;
  final Duration receiveTimeout;
  final int maxRetries;

  @override
  Future<Uint8List> synthesize({
    required String voiceId,
    required String text,
    required double rateFactor,
  }) async {
    final clean = edgeSanitizeText(text).trim();
    if (clean.isEmpty) {
      throw EdgeTtsException(EdgeTtsErrorCode.protocol, '朗读文本为空');
    }
    final rate = edgeRateString(rateFactor);
    final chunks = edgeSplitText(clean);
    final out = BytesBuilder(copy: false);
    for (final chunk in chunks) {
      final bytes = await _synthesizeChunk(
        voiceId: voiceId,
        chunk: chunk,
        rate: rate,
      );
      out.add(bytes);
    }
    final all = out.takeBytes();
    if (all.isEmpty) {
      throw EdgeTtsException(EdgeTtsErrorCode.noAudio, 'S4 语音服务未返回音频，请稍后重试');
    }
    return all;
  }

  Future<Uint8List> _synthesizeChunk({
    required String voiceId,
    required String chunk,
    required String rate,
  }) async {
    Object? lastError;
    for (var attempt = 0; attempt <= maxRetries; attempt++) {
      try {
        return await _synthesizeOnce(voiceId: voiceId, chunk: chunk, rate: rate);
      } on EdgeTtsException catch (e) {
        lastError = e;
        // 只有网络抖动/超时才重试；协议/拒绝类不无意义重试。
        final retryable = e.code == EdgeTtsErrorCode.network ||
            e.code == EdgeTtsErrorCode.timeout ||
            e.code == EdgeTtsErrorCode.noAudio;
        if (!retryable || attempt == maxRetries) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 600 * (attempt + 1)));
      }
    }
    throw EdgeTtsException(EdgeTtsErrorCode.network,
        '无法连接 S4 语音服务（需要网络），请检查网络后重试', cause: lastError);
  }

  Future<Uint8List> _synthesizeOnce({
    required String voiceId,
    required String chunk,
    required String rate,
  }) async {
    final url = '$kEdgeReadAloudWss'
        '&ConnectionId=${_uuidHex()}'
        '&Sec-MS-GEC=${Uri.encodeQueryComponent(generateSecMsGecV2())}'
        '&Sec-MS-GEC-Version=$kEdgeSecMsGecVersion';
    // 注意：Dart 的 HttpClient 会把默认 `Dart/x.y (dart:io)` 前缀拼到
    // headers 里的 User-Agent 前面，服务端会直接 403；必须把 Edge UA 设在
    // HttpClient.userAgent 上，headers 里不再重复传 User-Agent。
    final client = _clientFactory()
      ..connectionTimeout = connectTimeout
      ..userAgent = kEdgeUserAgent;
    final headers = <String, dynamic>{
      'Pragma': 'no-cache',
      'Cache-Control': 'no-cache',
      'Origin': 'chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold',
      'Accept-Language': 'en-US,en;q=0.9',
      'Cookie': 'muid=${_muid()};',
    };
    WebSocket? ws;
    try {
      ws = await WebSocket.connect(
        url,
        headers: headers,
        compression: CompressionOptions.compressionOff,
        customClient: client,
      ).timeout(connectTimeout);
      final requestId = _uuidHex();
      ws.add(
        'X-Timestamp:${_dateString()}\r\n'
        'Content-Type:application/json; charset=utf-8\r\n'
        'Path:speech.config\r\n\r\n'
        '{"context":{"synthesis":{"audio":{"metadataoptions":{'
        '"sentenceBoundaryEnabled":"false","wordBoundaryEnabled":"false"},'
        '"outputFormat":"$kEdgeOutputFormatMp3"}}}}\r\n',
      );
      ws.add(
        'X-RequestId:$requestId\r\n'
        'Content-Type:application/ssml+xml\r\n'
        'X-Timestamp:${_dateString()}Z\r\n'
        'Path:ssml\r\n\r\n'
        '${_ssml(voiceName: edgeSpeechVoiceName(voiceId), rate: rate, text: edgeEscapeXml(chunk))}',
      );

      final audio = BytesBuilder(copy: false);
      var turnEnded = false;
      try {
        await for (final frame in ws.timeout(receiveTimeout)) {
          if (frame is String) {
            final idx = frame.indexOf('\r\n\r\n');
            final header = idx >= 0 ? frame.substring(0, idx) : frame;
            if (header.contains('Path:turn.end')) {
              turnEnded = true;
              break;
            }
            if (header.contains('Path:response')) {
              // 服务端错误会带 JSON（无音频时以 noAudio 上报，不静默换声）。
              continue;
            }
            continue;
          }
          if (frame is List<int>) {
            final data = parseEdgeBinaryFrame(frame);
            if (data != null) audio.add(data);
          }
        }
      } on TimeoutException catch (e) {
        throw EdgeTtsException(
            EdgeTtsErrorCode.timeout, 'S4 语音服务响应超时，请检查网络后重试',
            cause: e);
      }

      final bytes = audio.takeBytes();
      if (!turnEnded || bytes.isEmpty) {
        throw EdgeTtsException(EdgeTtsErrorCode.noAudio,
            'S4 语音服务未返回完整音频，请检查网络后重试');
      }
      return bytes;
    } on EdgeTtsException {
      rethrow;
    } on TimeoutException catch (e) {
      throw EdgeTtsException(
          EdgeTtsErrorCode.timeout, 'S4 语音服务连接超时，请检查网络后重试',
          cause: e);
    } on HandshakeException catch (e) {
      throw EdgeTtsException(EdgeTtsErrorCode.rejected,
          'S4 语音服务连接被拒绝，请检查设备时间与网络后重试', cause: e);
    } on SocketException catch (e) {
      throw EdgeTtsException(EdgeTtsErrorCode.network,
          '无法连接 S4 语音服务（需要网络），请检查网络后重试', cause: e);
    } on WebSocketException catch (e) {
      final msg = e.message;
      final rejected = msg.contains('status code: 403') || msg.contains('403');
      throw EdgeTtsException(
          rejected ? EdgeTtsErrorCode.rejected : EdgeTtsErrorCode.network,
          rejected
              ? 'S4 语音服务拒绝连接（403），请检查设备时间后重试'
              : 'S4 语音连接中断，请检查网络后重试',
          cause: e);
    } catch (e) {
      throw EdgeTtsException(
          EdgeTtsErrorCode.protocol, 'S4 语音合成失败：$e',
          cause: e);
    } finally {
      try {
        await ws?.close();
      } catch (_) {}
      try {
        client.close(force: true);
      } catch (_) {}
    }
  }
}

/// 便于诊断：当前令牌（不联网）。
String edgeSecMsGecNow() => generateSecMsGecV2();
