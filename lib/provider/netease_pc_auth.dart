import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';

import '../utils/cookie_import.dart';
import '../utils/cookie_utils.dart';
import '../utils/response_utils.dart';

// Never import arbitrary account metadata or forward unrelated cookies.
class NeteaseSession {
  static const names = {
    'MUSIC_U',
    '__csrf',
    'MUSIC_R_T',
    '__remember_me',
    'NMTID',
    '_ntes_nuid',
    '_ntes_nnid',
    'os',
    'osver',
    'appver',
    'deviceId',
    'channel',
  };

  static List<Cookie> parse(String input) {
    if (input.length > CookieImport.maxInputLength) {
      throw const FormatException('授权内容超过 256 KiB');
    }
    final text = input.trim();
    try {
      final entries = text.startsWith('{') || text.startsWith('[')
          ? _json(jsonDecode(text))
          : _text(text);
      return checked(entries);
    } on FormatException catch (e) {
      if (e.source != null) throw const FormatException('授权 JSON 格式不正确');
      rethrow;
    } on ArgumentError {
      throw const FormatException('授权内容包含无效字符');
    }
  }

  static List<Cookie> _text(String text) {
    if (text.contains('\t') &&
        text.split('\n').any((line) => line.split('\t').length >= 7)) {
      final rows = text.split('\n').where((line) {
        final columns = line.split('\t');
        return columns.length >= 7 &&
            _domain(columns.first.replaceFirst('#HttpOnly_', ''));
      }).toList();
      return CookieImport.parse(rows.join('\n'));
    }
    return CookieImport.parse(text);
  }

  static bool _domain(Object? domain) {
    if (domain == null) return true;
    final host = '$domain'.toLowerCase().replaceFirst(RegExp(r'^\.'), '');
    return host == 'music.163.com' ||
        host.endsWith('.music.163.com') ||
        host == '163.com';
  }

  static List<Cookie> _json(dynamic data) {
    if (data is Map) {
      if (data['platform'] != null &&
          !{
            'ne',
            'netease',
            'pc',
          }.contains('${data['platform']}'.toLowerCase())) {
        throw const FormatException('授权文件的平台不是网易云音乐');
      }
      if (!_domain(data['domain'])) {
        throw const FormatException('授权文件的域名不属于网易云音乐');
      }
      if (data['accounts'] is List) {
        final accounts = (data['accounts'] as List).whereType<Map>().toList();
        final active = data['active_uid'];
        final selected = accounts.length == 1
            ? accounts
            : accounts
                  .where((a) => active != null && '${a['uid']}' == '$active')
                  .toList();
        if (selected.length != 1) {
          throw const FormatException('无法确定当前账号，请只导出一个账号');
        }
        data = selected.single;
      }
      data = data['cookie'] ?? data['cookies'] ?? data['ne'] ?? data;
    }
    if (data is String) return _text(data);
    if (data is List) {
      final rows = data
          .whereType<Map>()
          .where((e) => _domain(e['domain']))
          .toList();
      return CookieImport.parse(jsonEncode(rows));
    }
    if (data is Map && _domain(data['domain'])) {
      return [
        for (final name in names)
          if (data[name] is String) Cookie(name, data[name]),
      ];
    }
    throw const FormatException('没有找到网易云授权信息');
  }

  static List<Cookie> checked(Iterable<Cookie> input) {
    final result = <String, Cookie>{};
    for (final c in input) {
      if (names.contains(c.name) && _domain(c.domain)) {
        if (c.value.isEmpty || c.maxAge == 0) {
          result.remove(c.name);
        } else {
          result[c.name] = Cookie(c.name, c.value);
        }
      }
    }
    if (!result.containsKey('MUSIC_U')) {
      throw const FormatException('授权中缺少 MUSIC_U');
    }
    return result.values.toList();
  }

  static List<Cookie> fromHeaders(Headers headers) {
    final cookies = <Cookie>[];
    for (final header in headers['set-cookie'] ?? const <String>[]) {
      for (final part in header.split(RegExp(r',(?=\s*[^\s;,=]+\s*=)'))) {
        try {
          cookies.add(Cookie.fromSetCookieValue(part.trim()));
        } on HttpException {
          // An unrelated invalid cookie must not prevent a valid sign-in.
        }
      }
    }
    return cookies;
  }
}

/// Dedicated, non-redirecting client: no app cookie jar, logs or existing account
/// on QR requests. Both steps in a scan use the same device identity.
class NeteasePcAuth {
  NeteasePcAuth({required this.eapi, required this.weapi, Dio? client})
    : _dio =
          client ??
          Dio(BaseOptions(connectTimeout: const Duration(seconds: 10)));
  final Map<String, dynamic> Function(String, dynamic) eapi;
  final Map<String, String> Function(Map<String, dynamic>) weapi;
  final Dio _dio;
  final _device = const Uuid().v4();
  final _random = Random.secure();
  static const _pc = {
    'os': 'pc',
    'appver': '3.1.17.204416',
    'osver': 'Microsoft-Windows-10-Professional-build-19045-64bit',
    'channel': 'netease',
  };

  void close() => _dio.close(force: true);

  Future<Response> _post(
    String url,
    Map<String, dynamic> body,
    String cookie,
  ) => _dio.post(
    url,
    data: body,
    options: Options(
      followRedirects: false,
      sendTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
      contentType: Headers.formUrlEncodedContentType,
      headers: {
        'cookie': cookie,
        'referer': 'https://music.163.com/',
        'user-agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/132.0.0.0 Safari/537.36 Listen1/PC',
      },
    ),
  );

  Future<Response> _qr({String? key}) {
    final action = key == null ? 'unikey' : 'client/login';
    final now = DateTime.now().millisecondsSinceEpoch;
    final header = {
      ..._pc,
      'deviceId': _device,
      '__csrf': '',
      'requestId':
          '${now}_${_random.nextInt(10000).toString().padLeft(4, '0')}',
      'buildver': '${now ~/ 1000}',
      'versioncode': '140',
      'resolution': '1920x1080',
      'mobilename': '',
    };
    return _post(
      'https://interface.music.163.com/eapi/login/qrcode/$action',
      eapi('/api/login/qrcode/$action', {
        'type': 3,
        'header': header,
        'e_r': false,
        if (key != null) 'key': key,
      }),
      header.entries
          .map((e) => '${e.key}=${Uri.encodeComponent(e.value)}')
          .join('; '),
    );
  }

  Future<String> create() async {
    final body = decodeResponseData((await _qr()).data);
    final key = body['unikey'] ?? body['data']?['unikey'];
    if (body['code'] != 200 ||
        key is! String ||
        key.isEmpty ||
        key.length > 512) {
      throw const FormatException('未获取到二维码，请重试');
    }
    return key;
  }

  static String qrUrl(String key) =>
      Uri.https('music.163.com', '/login', {'codekey': key}).toString();

  Future<({int code, List<Cookie> cookies})> poll(String key) async {
    final response = await _qr(key: key);
    final body = decodeResponseData(response.data);
    final code = body['code'];
    if (code is! int || code < 800 || code > 803) {
      throw const FormatException('扫码状态异常，请刷新二维码');
    }
    return (
      code: code,
      cookies: code == 803
          ? NeteaseSession.checked([
              ...NeteaseSession.fromHeaders(response.headers),
              for (final field in _pc.entries) Cookie(field.key, field.value),
              Cookie('deviceId', _device),
            ])
          : <Cookie>[],
    );
  }

  // Check only the proposed session. Never let a previous user's cookies
  // turn an expired or incomplete import into a false success.
  Future<List<Cookie>> verify(List<Cookie> cookies) async {
    final csrf = CookieUtils.getCookieValue(cookies, '__csrf') ?? '';
    final response = await _post(
      'https://music.163.com/weapi/w/nuser/account/get',
      weapi({'csrf_token': csrf}),
      CookieUtils.serializeCookies(cookies),
    );
    final body = decodeResponseData(response.data);
    final uid = body['account']?['id'];
    if (body['code'] != 200 || (int.tryParse('$uid') ?? 0) <= 0) {
      throw const FormatException('网易云未确认该账号，请检查授权或重新扫码');
    }
    return NeteaseSession.checked([
      ...cookies,
      ...NeteaseSession.fromHeaders(response.headers),
    ]);
  }
}
