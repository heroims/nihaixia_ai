import 'package:nihaixia_app/core/request_cancellation.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'cloud_config.dart';

class CloudClient {
  static const _timeout = Duration(seconds: 90);
  static bool isPhotoEnabled(CloudConfig c) => c.isConfigured;

  static bool isLiveEnabled(CloudConfig c) => c.isConfigured;

  /// 拼接 OpenAI 兼容 endpoint：去 baseUrl 尾部斜杠后追加 path。
  static String endpoint(CloudConfig c, String path) {
    final base = c.baseUrl.replaceAll(RegExp(r'/+$'), '');
    return '$base/${path.replaceAll(RegExp(r'^/+'), '')}';
  }

  static Map<String, dynamic> buildChatBody(
    CloudConfig c, {
    required List<Map<String, String>> messages,
    bool stream = false,
    String? model,
  }) {
    return {
      'model': model ?? c.defaultModel,
      'messages': messages,
      'stream': stream,
    };
  }

  static Future<String> chat(
    CloudConfig c,
    List<Map<String, String>> messages, {
    bool stream = false,
    RequestCancellation? cancellation,
    Duration timeout = _timeout,
  }) async {
    cancellation?.check();
    final uri = Uri.parse(endpoint(c, 'chat/completions'));
    final client = http.Client();
    final http.Response resp;
    final pendingCancellation = cancellation?.whenCancelled;
    var finished = false;
    if (pendingCancellation != null) {
      unawaited(pendingCancellation.then((_) {
        if (!finished) {
          finished = true;
          client.close();
        }
      }));
    }
    int? receivedStatus;
    try {
      final request = http.Request('POST', uri)
        ..headers.addAll({
          'Authorization': 'Bearer ${c.apiKey}',
          'Content-Type': 'application/json',
        })
        ..body =
            jsonEncode(buildChatBody(c, messages: messages, stream: stream));
      resp = await client.send(request).then((response) {
        receivedStatus = response.statusCode;
        return http.Response.fromStream(response);
      }).timeout(timeout);
    } on SocketException catch (e) {
      throw Exception('网络连接失败，请检查网络设置（$e）');
    } on TimeoutException {
      cancellation?.check();
      final status = receivedStatus;
      final stage = status == null ? '等待响应头' : '读取响应正文（HTTP $status）';
      throw Exception('云端请求超时（$stage，${timeout.inSeconds} 秒），请稍后重试');
    } on http.ClientException catch (e) {
      cancellation?.check();
      throw Exception('网络请求异常，请检查网络设置（$e）');
    } finally {
      if (!finished) client.close();
      finished = true;
    }
    cancellation?.check();
    if (resp.statusCode != 200) {
      throw Exception('云端请求失败: ${resp.statusCode} ${resp.body}');
    }
    final data =
        jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
    return parseContent(data);
  }

  /// 稳健解析 choices[0].message.content：error 形态、非 List choices、
  /// 缺失/非字符串 content 均抛出带错误信息的干净异常。
  static String parseContent(Map<String, dynamic> data) {
    final errorMsg = (data['error'] as Map?)?.isNotEmpty == true
        ? (data['error'] as Map)['message']
        : null;
    final choices = data['choices'];
    if (choices is List && choices.isNotEmpty) {
      final content = (choices.first as Map?)?['message']?['content'];
      if (content is String && content.isNotEmpty) {
        return content;
      }
    }
    final detail = errorMsg == null ? '' : '：$errorMsg';
    throw Exception('云端返回内容解析失败$detail');
  }
}
