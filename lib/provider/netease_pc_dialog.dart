import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'base.dart';
import 'netease_pc_auth.dart';

enum NeteaseLoginChoice { web, file }

class NeteasePcDialog extends StatefulWidget {
  const NeteasePcDialog({
    super.key,
    required this.provider,
    required this.createAuth,
  });
  final BaseProvider provider;
  final NeteasePcAuth Function() createAuth;

  @override
  State<NeteasePcDialog> createState() => _NeteasePcDialogState();
}

class _NeteasePcDialogState extends State<NeteasePcDialog>
    with WidgetsBindingObserver {
  NeteasePcAuth? _auth;
  Timer? _timer;
  String? _key;
  String _status = '';
  bool _active = true;
  bool _saving = false;
  bool _pending = false;
  int _attempts = 0;
  int _version = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _active = state == AppLifecycleState.resumed;
    _timer?.cancel();
    if (_active && _auth != null && _key != null && !_pending) _poll(_auth!);
  }

  bool _current(NeteasePcAuth auth) =>
      mounted &&
      identical(auth, _auth) &&
      ModalRoute.of(context)?.isCurrent == true;

  void _stop() {
    _timer?.cancel();
    final old = _auth;
    _auth = null;
    old?.close();
  }

  void _finish(String message) {
    _stop();
    setState(() {
      _key = null;
      _status = message;
      _saving = false;
    });
  }

  void _exit([NeteaseLoginChoice? choice]) {
    _stop();
    Navigator.of(context).pop(choice);
  }

  Future<void> _start() async {
    _stop();
    final auth = _auth = widget.createAuth();
    _version = widget.provider.credentialVersion;
    _pending = false;
    _attempts = 0;
    setState(() {
      _key = null;
      _status = '正在获取二维码…';
    });
    try {
      final key = await auth.create();
      if (!_current(auth)) return;
      setState(() {
        _key = key;
        _status = '用网易云音乐 App 扫码并确认登录';
      });
      _schedule(auth);
    } catch (_) {
      if (_current(auth)) _finish('获取二维码失败，请刷新或使用其他登录方式');
    }
  }

  void _schedule(NeteasePcAuth auth) {
    if (_active) _timer = Timer(const Duration(seconds: 2), () => _poll(auth));
  }

  Future<void> _poll(NeteasePcAuth auth) async {
    if (!_current(auth) || !_active || _pending || _key == null) return;
    if (++_attempts > 90) return _finish('等待超时，请刷新二维码');
    _pending = true;
    try {
      final result = await auth.poll(_key!);
      if (!_current(auth)) return;
      switch (result.code) {
        case 800:
          return _finish('二维码已过期，请刷新');
        case 801:
          setState(() => _status = '用网易云音乐 App 扫码并确认登录');
        case 802:
          setState(() => _status = '已扫码，请在手机上确认');
        case 803:
          setState(() {
            _key = null;
            _status = '正在验证账号…';
          });
          final cookies = await auth.verify(result.cookies);
          if (!_current(auth)) return;
          if (widget.provider.credentialVersion != _version) {
            return _finish('账号已变更，请重新扫码');
          }
          setState(() => _saving = true);
          await widget.provider.saveToken(cookies);
          if (!_current(auth)) return;
          if (widget.provider.loginStatus.value != LoginStatus.loggedIn) {
            return _finish('授权已保存，但暂未确认登录状态，请到设置刷新');
          }
          return _exit();
      }
    } on DioException {
      if (!_current(auth)) return;
      if (_key == null) return _finish('验证账号失败，请检查网络后重试');
      setState(() => _status = '网络异常，正在重试…');
    } catch (_) {
      if (_current(auth)) _finish('未能完成授权，请刷新二维码重试');
      return;
    } finally {
      if (identical(auth, _auth)) _pending = false;
    }
    if (_current(auth)) _schedule(auth);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: const Text('网易云音乐 · PC 扫码'),
      scrollable: true,
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_key != null)
              SizedBox.square(
                dimension: 208,
                child: QrImageView(
                  data: NeteasePcAuth.qrUrl(_key!),
                  size: 208,
                  backgroundColor: Colors.white,
                  padding: const EdgeInsets.all(16),
                ),
              )
            else if (_auth != null)
              const Padding(
                padding: EdgeInsets.all(20),
                child: CircularProgressIndicator(),
              ),
            const SizedBox(height: 12),
            Text(_status, textAlign: TextAlign.center),
            TextButton.icon(
              onPressed: _saving ? null : _start,
              icon: const Icon(Icons.refresh),
              label: const Text('刷新二维码'),
            ),
            const Divider(),
            Wrap(
              alignment: WrapAlignment.center,
              children: [
                TextButton(
                  onPressed: _saving
                      ? null
                      : () => _exit(NeteaseLoginChoice.file),
                  child: const Text('粘贴或导入 PC 授权'),
                ),
                TextButton(
                  onPressed: _saving
                      ? null
                      : () => _exit(NeteaseLoginChoice.web),
                  child: const Text('网页登录'),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => _exit(),
          child: const Text('取消'),
        ),
      ],
    ),
  );
}
