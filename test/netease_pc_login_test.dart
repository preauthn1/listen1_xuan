import 'dart:async';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:listen1_xuan/provider/netease_pc_auth.dart';
import 'package:listen1_xuan/provider/netease.dart';
import 'package:listen1_xuan/provider/base.dart';

class _Picker extends FilePickerPlatform {
  _Picker(this.file);
  final File file;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
    AndroidSAFOptions? androidSafOptions,
  }) async => FilePickerResult([
    PlatformFile(name: 'account.json', size: 0, path: file.path),
  ]);
}

class _Demo extends Netease {
  bool reject = false;

  final requests = <RequestOptions>[];
  final poll = Completer<int>();
  int saves = 0;

  @override
  NeteasePcAuth createPcAuth() {
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) async {
          requests.add(r);
          final status = r.uri.path.endsWith('client/login')
              ? await poll.future
              : 200;
          h.resolve(
            Response(
              requestOptions: r,
              statusCode: 200,
              headers: Headers.fromMap({
                'set-cookie': [if (status == 803) 'MUSIC_U=demo; Path=/'],
              }),
              data: {
                'code': status,
                'unikey': 'sample',
                'account': reject ? null : {'id': 1},
              },
            ),
          );
        },
      ),
    );
    return NeteasePcAuth(eapi: eapi, weapi: weapi, client: dio);
  }

  @override
  Future<void> saveToken(
    dynamic credentials, {
    bool saveRightNow = true,
    bool refreshUser = true,
  }) async {
    saves++;
    loginStatus.value = LoginStatus.loggedIn;
  }
}

void main() {
  Future<void> open(WidgetTester tester, _Demo provider) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => provider.login(context),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  testWidgets('PC scan is first, cancelling in flight does not save', (
    tester,
  ) async {
    final provider = _Demo();
    await open(tester, provider);
    expect(find.byType(QrImageView), findsOneWidget);
    expect(find.text('网页登录'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(provider.requests, hasLength(2));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    provider.poll.complete(803);
    await tester.pump(const Duration(seconds: 3));
    expect(provider.saves, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'file entry stops QR polling and masks pasted data on a small screen',
    (tester) async {
      tester.view.physicalSize = const Size(320, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final provider = _Demo();
      await open(tester, provider);
      final link = find.text('粘贴或导入 PC 授权');
      await tester.ensureVisible(link);
      await tester.tap(link);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 3));
      expect(provider.requests, hasLength(1));
      expect(find.text('从文件导入'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).obscureText,
        isTrue,
      );
      expect(tester.takeException(), isNull);
      final folder = await tester.runAsync(
        () => Directory.systemTemp.createTemp('pc-file-'),
      );
      final file = File('${folder!.path}/account.json');
      addTearDown(() => folder.delete(recursive: true));
      final oldPicker = FilePickerPlatform.instance;
      addTearDown(() => FilePickerPlatform.instance = oldPicker);
      FilePickerPlatform.instance = _Picker(file);
      const json = '{"MUSIC_U":"example"}';
      await tester.runAsync(() async {
        await file.writeAsString(json);
        await tester.tap(find.text('从文件导入'));
        for (
          int i = 0;
          i < 50 &&
              tester
                  .widget<TextField>(find.byType(TextField))
                  .controller!
                  .text
                  .isEmpty;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        json,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a confirmed scan verifies once, saves once, then closes', (
    tester,
  ) async {
    final provider = _Demo();
    await open(tester, provider);
    provider.poll.complete(803);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(provider.saves, 1);
    expect(provider.requests.last.uri.path, '/weapi/w/nuser/account/get');
    expect(find.byType(QrImageView), findsNothing);
  });

  test('only a verified account can replace the previous login', () async {
    final provider = _Demo()..reject = true;
    await expectLater(
      provider.importCookies('MUSIC_U=expired'),
      throwsFormatException,
    );
    expect(provider.saves, 0);
    provider.reject = false;
    expect(await provider.importCookies('{"cookie":"MUSIC_U=demo"}'), 1);
    expect(provider.saves, 1);
    expect(provider.requests.last.headers['cookie'], 'MUSIC_U=demo');
  });

  test(
    'PC exports: header, flat JSON, cookie wrapper, active account and browser formats',
    () {
      for (final input in [
        'Cookie: MUSIC_U=demo==; unrelated=ignore',
        '{"MUSIC_U":"demo==","password":"ignore"}',
        '{"cookies":{"MUSIC_U":"demo=="}}',
        '{"cookie":"MUSIC_U=demo=="}',
        '{"active_uid":2,"accounts":[{"uid":1,"cookie":"MUSIC_U=no"},{"uid":2,"cookie":"MUSIC_U=demo=="}]}',
        '[{"name":"MUSIC_U","value":"demo==","domain":".music.163.com"}]',
        '#HttpOnly_.music.163.com\tTRUE\t/\tTRUE\t0\tMUSIC_U\tdemo==',
      ]) {
        expect(NeteaseSession.parse(input).single.value, 'demo==');
      }
      for (final input in [
        '{"accounts":[{"uid":1,"cookie":"MUSIC_U=a"},{"uid":2,"cookie":"MUSIC_U=b"}]}',
        '[{"name":"MUSIC_U","value":"no","domain":"mail.163.com"}]',
        'MUSIC_U=',
        '__csrf=alone',
        '{invalid',
        'MUSIC_U=${'x' * 262144}',
      ]) {
        expect(() => NeteaseSession.parse(input), throwsFormatException);
      }
    },
  );

  test(
    'PC QR requests are isolated, use one device and require a session on confirmation',
    () async {
      final calls = <RequestOptions>[];
      final dio = Dio();
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (r, h) {
            calls.add(r);
            final code = [200, 801, 802, 803, 800, 803, 200][calls.length - 1];
            h.resolve(
              Response(
                requestOptions: r,
                statusCode: 200,
                headers: Headers.fromMap({
                  'set-cookie': [
                    if (calls.length == 4)
                      'MUSIC_U=sample; Path=/; HttpOnly, __csrf=before; Path=/',
                    if (calls.length == 7) '__csrf=after; Path=/',
                  ],
                }),
                data: {
                  'code': code,
                  'unikey': 'demo&key',
                  'account': {'id': 1},
                },
              ),
            );
          },
        ),
      );
      final auth = NeteasePcAuth(
        eapi: (path, data) => data as Map<String, dynamic>,
        weapi: (data) => {'params': 'test'},
        client: dio,
      );
      addTearDown(auth.close);
      final key = await auth.create();
      expect(Uri.parse(NeteasePcAuth.qrUrl(key)).queryParameters, {
        'codekey': 'demo&key',
      });
      expect((await auth.poll(key)).code, 801);
      expect((await auth.poll(key)).code, 802);
      final result = await auth.poll(key);
      expect(result.code, 803);
      expect((await auth.poll(key)).code, 800);
      await expectLater(auth.poll(key), throwsFormatException);
      expect(calls.first.uri.path, '/eapi/login/qrcode/unikey');
      final device = calls.first.data['header']['deviceId'];
      expect(device, isNotEmpty);
      for (final r in calls) {
        expect(r.uri.host, 'interface.music.163.com');
        expect(r.followRedirects, isFalse);
        expect(r.data['type'], 3);
        expect(r.data['header']['os'], 'pc');
        expect(r.data['header']['deviceId'], device);
        expect(r.headers['cookie'], isNot(contains('MUSIC_U')));
        if (r != calls.first) expect(r.data['key'], key);
      }
      final verified = await auth.verify(result.cookies);
      expect(verified.singleWhere((c) => c.name == '__csrf').value, 'after');
      expect(calls.last.uri.host, 'music.163.com');
      expect(calls.last.headers['cookie'], contains('MUSIC_U=sample'));
    },
  );

  test('wrong platform fails before account request or write', () async {
    final provider = Netease();
    // Wrong platform: reject locally, before any account request or write.
    await expectLater(
      provider.importCookies('{"MUSIC_U":"sample","platform":"qq"}'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('平台'),
        ),
      ),
    );
  });
}
