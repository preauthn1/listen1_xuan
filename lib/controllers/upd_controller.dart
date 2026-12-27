import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:dio/dio.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' hide CircularProgressIndicator;
import 'package:get/get.dart';
import 'package:install_plugin/install_plugin.dart';
import 'package:listen1_xuan/controllers/controllers.dart';
import 'package:listen1_xuan/widgets/ext/ext_widget.dart';
import 'package:listen1_xuan/widgets/motor_progress_indicator_xuan.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:system_info3/system_info3.dart';
import 'package:url_launcher/url_launcher.dart';

import '../funcs.dart';
import '../global_settings_animations.dart';
import '../services/ffmpeg_config.dart';
import '../services/android_update_package.dart';
import '../services/macos_updater.dart';
import '../settings.dart';
import '../models/GitHubRelease.dart';
import '../models/ReleaseAsset.dart';
import '../widgets/draggable_toast/draggable_toast.dart';
import 'DioController.dart';
import 'hyper_download_controller.dart';
import 'routeController.dart';

import 'settings_controller.dart';
import '../services/app_version.dart';

class UpdController extends GetxController {
  static const String buildGitHash = String.fromEnvironment('gitHash');
  static const bool cronetHttpNoPlay = bool.fromEnvironment('cronetHttpNoPlay');
  @override
  void onInit() {
    super.onInit();
    if (!isIos) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        checkReleasesUpdate();
      });
    }
  }

  Future<void> downloadArtifact() async {
    if (isWindows) {
      await downloadArtifactWindows();
    } else if (isMacOS) {
      await downloadArtifactMacos();
    } else if (isAndroid) {
      await downloadArtifactAndroid();
    } else if (isIos) {
      await downloadArtifactIos();
    } else {
      showWarningSnackbar('当前平台不支持该功能', null);
    }
  }

  /// 获取 GitHub OAuth Token
  Future<String?> getGithubToken() async {
    final s = Get.find<SettingsController>();
    return await s.getString('githubOauthAccessKey');
  }

  /// 获取 GitHub API 请求头
  Map<String, String> _getGithubHeaders(String token) {
    return {
      'accept': 'application/vnd.github.v3+json',
      'authorization': 'Bearer $token',
      'x-github-api-version': '2022-11-28',
    };
  }

  /// 获取 GitHub Actions Artifacts
  Future<List<dynamic>> _fetchArtifacts(String token) async {
    final url_list =
        'https://api.github.com/repos/HBWuChang/listen1_xuan/actions/artifacts';
    final response = await dioWithProxyAdapter.get(
      url_list,
      options: Options(headers: _getGithubHeaders(token)),
    );
    return response.data["artifacts"];
  }

  /// 文件名是否匹配 FFmpeg 变体。
  ///
  /// 命名约定：带 FFmpeg 的产物在 hash 前带 `-ffmpeg`（如
  /// `app-release-ffmpeg-<hash>.apk`），精简版不带（如
  /// `app-release-<hash>.apk`）。
  /// [enabled] 为 null 时使用当前构建的变体。
  bool _matchesFfmpegVariant(String name, {bool? enabled}) {
    return (enabled ?? isFfmpegEnabled) == name.contains('ffmpeg');
  }

  /// 当前运行的 macOS 二进制架构：`arm64` / `x86_64`。
  ///
  /// `SysInfo.kernelArchitecture` 走 `uname -m`：Rosetta 下进程自身报告
  /// x86_64，即系统为当前进程选中的切片，保证更新包与运行中二进制同架构。
  String get macosSelfArch {
    if (!isMacOS) return '';
    switch (SysInfo.kernelArchitecture.name) {
      case "ARM64":
        return 'arm64';
      case "X86_64":
        return 'x86_64';
    }
    return '';
  }

  /// 当前 macOS 芯片对应的资产标记：`apple-silicon` / `intel`。
  ///
  /// 不能用 `arm64` / `x86_64`：Android 端 artifact 选择按这些子串过滤架构，
  /// 会把 macOS 包一并列出来。
  String get macosArchTag {
    switch (macosSelfArch) {
      case 'arm64':
        return 'apple-silicon';
      case 'x86_64':
        return 'intel';
    }
    return '';
  }

  /// 资产名是否对应指定 macOS 芯片标记。
  /// 命名：`listen1_xuan-<ver>-macos-<tag>[-ffmpeg]-<hash>.zip`。
  bool _matchesMacosArch(String name, String tag) {
    if (tag.isEmpty) return false;
    final n = name.toLowerCase();
    return n.contains('-macos-$tag-') || n.contains('-macos-$tag.');
  }

  /// 查找匹配平台和 FFmpeg 变体的 artifact（精确匹配 name）。
  dynamic _findArtifactByPlatform(List<dynamic> artifacts, String platform) {
    for (var artifact in artifacts) {
      if (artifact['name'].toString() == platform) {
        return artifact;
      }
    }
    return null;
  }

  /// 检查文件哈希是否匹配 (通用)
  Future<bool> _checkFileHash(
    String filePath,
    String? expectedHash,
    List<String> hashCommand,
  ) async {
    final expected = expectedHash?.trim().toLowerCase() ?? '';
    if (!RegExp(r'^(sha256:)?[0-9a-f]{64}$').hasMatch(expected)) {
      return false;
    }
    if (!await File(filePath).exists()) return false;

    try {
      final result = await Process.run(hashCommand[0], hashCommand.sublist(1));
      if (result.exitCode != 0) return false;
      final actualHash = _extractHash(result.stdout.toString(), hashCommand[0]);
      final cleanExpected = expected.replaceFirst('sha256:', '');
      return actualHash == cleanExpected;
    } catch (e) {
      debugPrint('哈希检查失败: ${e.runtimeType}');
      return false;
    }
  }

  /// 提取哈希值
  String _extractHash(String output, String command) {
    final matches = RegExp(r'\b[0-9a-fA-F]{64}\b').allMatches(output);
    if (matches.isEmpty) return '';
    return matches.first.group(0)!.toLowerCase();
  }

  /// Query keys GitHub puts on Azure Blob SAS redirects. Actions artifact
  /// downloads use user-delegation SAS URLs, which add the `sk*` and `spr`
  /// keys (verified on a live productionresultssa*.blob.core.windows.net
  /// redirect). `sig` is still required by the callers.
  static const Set<String> _allowedBlobSasQueryKeys = {
    'sv',
    'st',
    'se',
    'sr',
    'sp',
    'spr',
    'sig',
    'rscd',
    'rsct',
    'skoid',
    'sktid',
    'skt',
    'ske',
    'sks',
    'skv',
  };

  bool _isTrustedGithubReleaseUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        uri.hasQuery ||
        uri.hasFragment) {
      return false;
    }
    if (uri.host == 'github.com') {
      final segments = uri.pathSegments;
      return segments.length >= 5 &&
          segments[0] == 'HBWuChang' &&
          segments[1] == 'listen1_xuan' &&
          segments[2] == 'releases' &&
          segments[3] == 'download';
    }
    if (uri.host == 'objects.githubusercontent.com' ||
        uri.host.endsWith('.blob.core.windows.net')) {
      return uri.path.isNotEmpty &&
          (uri.host == 'objects.githubusercontent.com' ||
              (uri.queryParameters.containsKey('sig') &&
                  uri.queryParameters.keys.every(
                    _allowedBlobSasQueryKeys.contains,
                  )));
    }
    if (uri.host == 'api.github.com') {
      final segments = uri.pathSegments;
      return segments.length >= 6 &&
          segments[0] == 'repos' &&
          segments[1] == 'HBWuChang' &&
          segments[2] == 'listen1_xuan' &&
          segments[3] == 'actions' &&
          segments[4] == 'artifacts' &&
          int.tryParse(segments[5]) != null &&
          (segments.length == 6 ||
              (segments.length == 7 && segments[6] == 'zip'));
    }
    return false;
  }

  Future<String> _getActualDownloadUrl(String downloadUrl, String token) async {
    if (!_isTrustedGithubReleaseUrl(downloadUrl)) {
      throw const FormatException('GitHub 下载地址不受信任');
    }
    final redirectResponse = await dioWithProxyAdapter.get(
      downloadUrl,
      options: Options(
        followRedirects: false,
        validateStatus: (status) => status! < 400,
        headers: _getGithubHeaders(token),
      ),
    );

    if (redirectResponse.statusCode == 302) {
      final location = redirectResponse.headers.value('location');
      final target = Uri.tryParse(location ?? '');
      if (target == null ||
          target.scheme != 'https' ||
          target.userInfo.isNotEmpty ||
          target.hasPort ||
          target.hasFragment ||
          (target.host != 'objects.githubusercontent.com' &&
              !target.host.endsWith('.blob.core.windows.net'))) {
        throw const FormatException('GitHub 重定向地址不受信任');
      }
      if (target.host.endsWith('.blob.core.windows.net')) {
        if (!target.queryParameters.containsKey('sig') ||
            target.queryParameters.keys
                .any((key) => !_allowedBlobSasQueryKeys.contains(key))) {
          throw const FormatException('GitHub 签名地址参数不受信任');
        }
      }
      return target.toString();
    }
    return downloadUrl;
  }

  Future<bool> _verifySha256File(String filePath, String expectedHash) async {
    final expected = expectedHash.toLowerCase().replaceFirst('sha256:', '').trim();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(expected)) return false;
    final file = File(filePath);
    if (!await file.exists()) return false;
    try {
      final actual = await sha256.bind(file.openRead()).first;
      return actual.toString().toLowerCase() == expected;
    } catch (error) {
      debugPrint('文件校验失败: ${error.runtimeType}');
      return false;
    }
  }
  /// 使用 HyperDownloadController 下载文件
  Future<void> _downloadWithHyperController({
    required String url,
    required String savePath,
    required String digest,
    required Future<void> Function() onComplete,
  }) async {
    final hyperDownloadController = Get.put(HyperDownloadController());

    await hyperDownloadController.downloadFile(
      url: url,
      savePath: savePath,
      digest: digest,
      onComplete: onComplete,
      onFailed: (String reason) {
        showErrorSnackbar('下载失败', reason);
      },
    );
  }

  /// 关闭进度对话框
  void _closeProgressDialog() {
    try {
      Get.back();
    } catch (e) {
      debugPrint('关闭进度条对话框失败: $e');
    }
  }

  Future<void> downloadArtifactWindows() async {
    try {
      final token = await getGithubToken();
      if (token == null) {
        showWarningSnackbar('请先登录Github', null);
        return;
      }

      final tempPath = (await xuanGetdownloadDirectory()).path;
      final filePath = p.join(tempPath, 'canary.zip');

      final artifacts = await _fetchArtifacts(token);
      final art = _findArtifactByPlatform(
        artifacts,
        isFfmpegEnabled
            ? 'windows-build-artifact-ffmpeg'
            : 'windows-build-artifact',
      );
      if (art == null) {
        showErrorSnackbar('未找到 Windows 版本', null);
        return;
      }

      final digest = (art['digest'] as String?)?.trim();
      if (digest == null || digest.isEmpty) {
        throw _MissingChecksumException(_artifactPageUrl(art));
      }
      final needDownload = !await _checkFileHash(filePath, digest, [
        'certutil',
        '-hashfile',
        filePath,
        'SHA256',
      ]);

      if (needDownload) {
        final downloadUrl = art["archive_download_url"];
        final actualDownloadUrl = await _getActualDownloadUrl(
          downloadUrl,
          token,
        );

        await _downloadWithHyperController(
          url: actualDownloadUrl,
          savePath: filePath,
          digest: digest,
          onComplete: () async {
            if (!await _verifySha256File(filePath, digest)) {
              try {
                await File(filePath).delete();
              } catch (_) {}
              throw const FormatException('构建产物校验失败');
            }
            showSuccessSnackbar('下载成功', null);
            await _performWindowsExtractAndUpdate(tempPath, filePath);
          },
        );
      } else {
        await _performWindowsExtractAndUpdate(tempPath, filePath);
      }
    } on _MissingChecksumException catch (e) {
      // 在开始下载前抛出，此时没有进度框可关。
      await _offerOpenReleasePage(e.pageUrl);
    } catch (e) {
      _closeProgressDialog();
      showErrorSnackbar('下载失败', e.toString());
    }
  }

  Future<void> downloadArtifactAndroid() async {
    try {
      // 安装包写在 xuanGetdownloadDirectory()：新用户为应用专属目录，
      // 由 install_plugin 的 FileProvider（external-files-path）提供给安装器，
      // 不需要「所有文件访问」权限；老用户沿用已授权的公共目录。
      final token = await getGithubToken();
      if (token == null) {
        showWarningSnackbar('请先登录Github', null);
        return;
      }

      final tempPath = (await xuanGetdownloadDirectory()).path;

      // 检查是否已有 APK 文件
      if (await _checkExistingApk(tempPath)) {
        return;
      }

      final filePath = p.join(tempPath, 'canary.zip');
      final artifacts = await _fetchArtifacts(token);
      final selectedArt = await _selectAndroidArtifact(artifacts);
      if (selectedArt == null) {
        return;
      }

      final digest = (selectedArt['digest'] as String?)?.trim();
      if (digest == null || digest.isEmpty) {
        throw _MissingChecksumException(_artifactPageUrl(selectedArt));
      }
      final downloadUrl = selectedArt["archive_download_url"];
      final actualDownloadUrl = await _getActualDownloadUrl(downloadUrl, token);

      await _downloadWithHyperController(
        url: actualDownloadUrl,
        savePath: filePath,
        digest: digest,
        onComplete: () async {
          if (!await _verifySha256File(filePath, digest)) {
            try {
              await File(filePath).delete();
            } catch (_) {}
            throw const FormatException('构建产物校验失败');
          }
          showSuccessSnackbar('下载成功', null);
          await _extractAndInstallApk(tempPath, filePath);
        },
      );
    } on _MissingChecksumException catch (e) {
      // 在开始下载前抛出，此时没有进度框可关。
      await _offerOpenReleasePage(e.pageUrl);
    } catch (e) {
      _closeProgressDialog();
      showErrorSnackbar('下载失败', e.toString());
    }
  }

  /// 检查已有的 APK 文件
  Future<bool> _checkExistingApk(String tempPath) async {
    final tempDir = Directory(tempPath);
    final apkFiles = await tempDir
        .list()
        .where((entity) => entity is File && entity.path.endsWith('.apk'))
        .toList();

    if (apkFiles.isEmpty) {
      return false;
    }

    final res = await showConfirmDialog(
      '检测到已有下载好的安装包',
      '安装包已存在',
      cancelText: '安装已有安装包',
      confirmText: '继续下载最新安装包',
      barrierDismissible: false,
    );

    if (res == false) {
      try {
        final apkPath = (apkFiles.first as File).path;
        debugPrint('apkFile: $apkPath');
        InstallPlugin.installApk(apkPath)
            .then((result) {
              debugPrint('install apk $result');
            })
            .catchError((error) {
              debugPrint('install apk error: $error');
            });
        return true;
      } catch (e) {
        debugPrint('安装APK失败: $e');
        return true;
      }
    } else {
      await delAndroidApkCache();
      return false;
    }
  }

  /// 选择 Android artifact
  Future<dynamic> _selectAndroidArtifact(List<dynamic> artifacts) async {
    debugPrint('Kernel architecture: ${SysInfo.kernelArchitecture.name}');
    List<dynamic> filteredArt = [];

    switch (SysInfo.kernelArchitecture.name) {
      case "ARM64":
        filteredArt = artifacts
            .where((i) => i['name'].toString().contains("arm64"))
            .toList();
        break;
      case "ARM":
        filteredArt = artifacts
            .where((i) => i['name'].toString().contains("armeabi"))
            .toList();
        break;
      case "X86_64":
        filteredArt = artifacts
            .where((i) => i['name'].toString().contains("x86_64"))
            .toList();
        break;
      default:
        filteredArt = artifacts;
    }

    // 按当前构建的 FFmpeg 变体过滤 artifact
    filteredArt = filteredArt
        .where((i) => _matchesFfmpegVariant(i['name'].toString()))
        .toList();

    filteredArt = filteredArt
        .where((art) => isAndroidUpdatePackage(art['name'].toString()))
        .toList();
    filteredArt = preferAndroidZip(
      filteredArt,
      (art) => art['name'].toString(),
      buildKey: (art) =>
          art['workflow_run']?['id']?.toString() ?? art['id'].toString(),
    );

    return await Get.dialog(
      AlertDialog(
        title: Text('选择适合您设备的版本'),
        content: Container(
          width: double.maxFinite,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: filteredArt.length,
            itemBuilder: (context, index) {
              return ListTile(
                title: Text(filteredArt[index]['name']),
                subtitle: Text('创建时间: ${filteredArt[index]['created_at']}'),
                trailing: Text(
                  '${(filteredArt[index]['size_in_bytes'] / 1024 / 1024).toStringAsFixed(2)} MB',
                ),
                onTap: () {
                  Get.back(result: filteredArt[index]);
                },
              );
            },
          ),
        ),
      ),
    );
  }

  /// 解压并安装 APK
  Future<void> _extractAndInstallApk(String tempPath, String filePath) async {
    try {
      final apkPath = filePath.toLowerCase().endsWith('.apk')
          ? filePath
          : await extractAndroidUpdate(filePath, tempPath);
      final result = await InstallPlugin.installApk(apkPath);
      debugPrint('install apk $result');
    } catch (error) {
      debugPrint('解压或安装 APK 失败: $error');
      showErrorSnackbar('解压或安装失败', error.toString());
    }
  }

  Future<void> downloadArtifactMacos() async {
    try {
      final token = await getGithubToken();
      if (token == null) {
        showWarningSnackbar('请先登录Github', null);
        return;
      }

      final tempPath = (await xuanGetdownloadDirectory()).path;
      final filePath = p.join(tempPath, 'canary.zip');

      final artifacts = await _fetchArtifacts(token);
      final artifactBase = isFfmpegEnabled
          ? 'macos-app-artifact-ffmpeg'
          : 'macos-app-artifact';
      final tag = macosArchTag;
      final art =
          _findArtifactByPlatform(
            artifacts,
            tag.isEmpty ? artifactBase : '$artifactBase-$tag',
          ) ??
          // 兼容拆分前的 universal artifact
          _findArtifactByPlatform(artifacts, artifactBase);
      if (art == null) {
        showErrorSnackbar('未找到 macOS 版本', null);
        return;
      }

      // 检查文件哈希
      final digest = (art['digest'] as String?)?.trim();
      if (digest == null || digest.isEmpty) {
        throw _MissingChecksumException(_artifactPageUrl(art));
      }
      final needDownload = !await _checkFileHash(filePath, digest, [
        'shasum',
        '-a',
        '256',
        filePath,
      ]);
      if (needDownload) {
        final downloadUrl = art["archive_download_url"];
        final actualDownloadUrl = await _getActualDownloadUrl(
          downloadUrl,
          token,
        );

        await _downloadWithHyperController(
          url: actualDownloadUrl,
          savePath: filePath,
          digest: digest,
          onComplete: () async {
            if (!await _verifySha256File(filePath, digest)) {
              try {
                await File(filePath).delete();
              } catch (_) {}
              throw const FormatException('构建产物校验失败');
            }
            showSuccessSnackbar('下载成功', null);
            await _performMacosExtractAndUpdate(tempPath, filePath);
          },
        );
        return;
      }

      if (await File(filePath).exists()) {
        await _performMacosExtractAndUpdate(tempPath, filePath);
      } else {
        showErrorSnackbar('安装包文件不存在', null);
      }
    } on _MissingChecksumException catch (e) {
      // 在开始下载前抛出，此时没有进度框可关。
      await _offerOpenReleasePage(e.pageUrl);
    } catch (e) {
      _closeProgressDialog();
      showErrorSnackbar('下载失败', e.toString());
    }
  }

  /// macOS 平台的解压和更新
  Future<void> _performMacosExtractAndUpdate(
    String tempPath,
    String filePath,
  ) async {
    try {
      showSuccessSnackbar('正在解压...', null);

      final newAppPath = await MacosUpdater.extract(
        filePath,
        p.join(tempPath, 'canary'),
      );

      // 获取当前应用路径
      String executablePath = Platform.resolvedExecutable;
      String appPath = executablePath.split('/Contents/MacOS/')[0];

      debugPrint('当前应用路径: $appPath');
      debugPrint('解压路径: ${p.join(tempPath, 'canary')}');

      // 显示更新确认对话框
      await _showMacosUpdateDialog(tempPath, appPath, newAppPath);
    } catch (e) {
      showErrorSnackbar('解压或更新失败', e.toString());
    }
  }

  /// 显示 macOS 更新确认对话框
  Future<void> _showMacosUpdateDialog(
    String tempPath,
    String appPath,
    String newAppPath,
  ) async {
    await Get.dialog(
      AlertDialog(
        title: Text('准备更新'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('应用将自动关闭并更新到最新版本，更新完成后会自动重启。'),
            12.sbh,
            Text(
              '更新前会校验安装包并保留旧版本。若安装位置不可写，请手动安装下载包。'
              '更新日志保存在下载目录的 update_macos.log。',
              style: TextStyle(fontSize: 12, color: Colors.grey[600]),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              Get.back();
            },
            child: Text('取消'),
          ),
          TextButton(
            onPressed: () async {
              try {
                Get.back();
                await MacosUpdater.start(
                  tempPath: tempPath,
                  appPath: appPath,
                  newAppPath: newAppPath,
                );
                closeApp();
              } catch (e) {
                showErrorSnackbar('更新失败', e.toString());
              }
            },
            child: Text('确定'),
          ),
        ],
      ),
    );
  }

  Future<void> downloadArtifactIos() async {
    showWarningSnackbar('暂未实现', null);
  }

  /// Windows 平台的解压和更新辅助函数
  Future<void> _performWindowsExtractAndUpdate(
    String tempPath,
    String filePath,
  ) async {
    try {
      showSuccessSnackbar('正在解压...', null);
      // 删除 canary 文件夹
      final canaryDir = Directory(p.join(tempPath, 'canary'));
      if (await canaryDir.exists()) {
        await canaryDir.delete(recursive: true);
        debugPrint('已删除旧的 canary 文件夹');
      }
      // 解压 ZIP 文件
      await extractFileToDisk(filePath, p.join(tempPath, 'canary'));
      debugPrint('解压完成，准备更新...');

      String executablePath = Platform.resolvedExecutable;
      String executableDir = File(executablePath).parent.path;
      debugPrint('应用目录: $executableDir');

      showSuccessSnackbar('解压成功，准备更新', null);
      createAndRunBatFile(tempPath, executableDir);
    } catch (e) {
      debugPrint('Windows 解压或更新失败: $e');
      showErrorSnackbar('解压或更新失败', e.toString());
    }
  }

  Future<void> delAndroidApkCache() async {
    try {
      Directory tempPath = await xuanGetdownloadDirectory();
      final filelist = tempPath
          .listSync()
          .where(
            (element) =>
                element is File &&
                isAndroidUpdateCache(p.basename(element.path)),
          )
          .toList();
      if (filelist.isEmpty) {
        showWarningSnackbar('没有找到安装包缓存', null);
        return;
      }
      for (var file in filelist) {
        try {
          await file.delete();
        } catch (e) {
          debugPrint('删除文件失败: $e');
        }
      }
      showSuccessSnackbar('清理成功', null);
    } catch (e) {
      showErrorSnackbar('清理安装包缓存失败', '$e');
    }
  }

  /// ===================== Releases 更新检查相关方法 =====================

  /// 删除 releases 缓存文件
  /// [releases] 需要删除缓存的 releases 列表
  Future<void> delReleasesCache(
    List<GitHubRelease> releases,
    String latestBuildNumber,
  ) async {
    try {
      final tempPath = (await xuanGetdownloadDirectory()).path;
      int deletedCount = 0;
      late List<File> toDelFiles;
      if (isWindows) {
        toDelFiles = await Directory(tempPath)
            .list()
            .where(
              (entity) =>
                  entity is File &&
                  p
                      .basenameWithoutExtension(entity.path)
                      .contains('windows-build-artifact') &&
                  !p
                      .basenameWithoutExtension(entity.path)
                      .contains(latestBuildNumber),
            )
            .cast<File>()
            .toList();
      } else if (isMacOS) {
        toDelFiles = await Directory(tempPath)
            .list()
            .where(
              (entity) =>
                  entity is File &&
                  p.basenameWithoutExtension(entity.path).contains('macos') &&
                  (macosArchTag.isEmpty ||
                      _matchesMacosArch(entity.path, macosArchTag) ||
                      (!_matchesMacosArch(entity.path, 'apple-silicon') &&
                          !_matchesMacosArch(entity.path, 'intel'))) &&
                  !p
                      .basenameWithoutExtension(entity.path)
                      .contains(latestBuildNumber),
            )
            .cast<File>()
            .toList();
      } else if (isAndroid) {
        toDelFiles = await Directory(tempPath)
            .list()
            .where(
              (entity) =>
                  entity is File &&
                  isAndroidUpdateCache(
                    p.basename(entity.path).replaceFirst(
                      RegExp(r'\.xuan\.part(?:\.map)?$'),
                      '',
                    ),
                  ) &&
                  !p
                      .basenameWithoutExtension(entity.path)
                      .contains(latestBuildNumber),
            )
            .cast<File>()
            .toList();
      } else {
        toDelFiles = [];
      }
      for (var file in toDelFiles) {
        try {
          await file.delete();
          deletedCount++;
        } catch (e) {
          logger.e('删除 Release 缓存文件 ${file.path} 失败: $e');
        }
      }
      // 遍历所有 releases
      for (final release in releases) {
        // 遍历每个 release 中的 assets
        for (final asset in release.assets) {
          final fileName = asset.name;
          final filePath = p.join(tempPath, fileName);
          if (isAndroid &&
              isAndroidUpdatePackage(fileName) &&
              fileName.endsWith('.zip')) {
            for (final suffix in ['.apk', '.apk.extracting']) {
              final extracted = File(
                p.join(
                  tempPath,
                  '${p.basenameWithoutExtension(fileName)}$suffix',
                ),
              );
              if (await extracted.exists()) {
                await extracted.delete();
                deletedCount++;
              }
            }
          }

          // 检查文件是否存在并删除
          if (await File(filePath).exists()) {
            try {
              await File(filePath).delete();
              debugPrint('已删除 Release 缓存文件: $fileName');
              deletedCount++;
            } catch (e) {
              debugPrint('删除 Release 缓存文件 $fileName 失败: $e');
            }
          }
        }
      }

      if (deletedCount > 0) {
        showSuccessSnackbar('Release 缓存清理完成 (删除了 $deletedCount 个文件)', null);
      }
    } catch (e) {
      debugPrint('清理 Release 缓存失败: $e');
      showErrorSnackbar('清理失败', e.toString());
    }
  }

  /// 本地构建号（pubspec 的 +N）。Android 用原生渠道拿不含 ABI 偏移的基础构建号。
  Future<int> _localBuildNumber() async {
    final version = await loadAppVersion();
    return int.tryParse(version.split('+').last) ?? 0;
  }

  /// Release 的构建号，取自 tag（如 2.7.5+55）。
  static int _releaseBuildNumber(GitHubRelease release) =>
      int.tryParse(release.tagName.split('+').last.trim()) ?? 0;

  /// 检查 Releases 更新
  /// 获取所有 releases 列表，比较最新版本的 buildNumber 和本地应用的 buildNumber
  /// 如果有新版本，弹出更新对话框，并删除除最新版本外的其他缓存文件
  Future<void> checkReleasesUpdate() async {
    try {
      String localBuildNumber = buildGitHash;
      List<GitHubRelease> releases = await Github.getReleasesList();
      if (releases.isEmpty) {
        showDebugSnackbar('未能获取 Releases 列表', null);
        return;
      }
      // releases.sort((a, b) => b.publishedAt.compareTo(a.publishedAt));
      final latestRelease = Get.find<SettingsController>().getPreRelease
          ? releases.first
          : releases.firstWhere(
              (release) => !release.prerelease,
              orElse: () => releases.first,
            );

      final rLatestRelease = releases.first;
      final rLatestBuild = _selectReleaseAsset(rLatestRelease);
      final rLatestBuildNumber = rLatestBuild == null
          ? null
          : p.basenameWithoutExtension(rLatestBuild.name).split('-').last;
      final latestBuild = _selectReleaseAsset(latestRelease);

      if (latestBuild == null) {
        showDebugSnackbar('未能获取最新版本的安装包信息', null);
        return;
      }
      final latestBuildNumber = p
          .basenameWithoutExtension(latestBuild.name)
          .split('-')
          .last;

      showDebugSnackbar(
        '版本检查',
        '本地 $localBuildNumber，最新 $latestBuildNumber',
      );
      // 删除除最新版本外的其他缓存文件
      if (isAndroid || releases.length > 1) {
        await delReleasesCache(releases.skip(1).toList(), latestBuildNumber);
      }

      // 优先按构建号（tag 里 + 后面的数字）判断：本仓库（fork）自己构建的包，
      // 提交号永远不会等于上游 Release 安装包里的提交号，单纯比较提交号会导致
      // 每次启动都提示「新版本」。
      // - 两边构建号都能解析：只有 Release 构建号更大才提示；相同构建号视为
      //   已是最新（同一 tag 下重新上传的包不再提示），更小（fork 领先）不提示。
      // - 任一构建号无法解析（tag 没有 +N，或本地拿不到构建号）：回退到上游
      //   的提交号比较，避免永远不提示更新。
      final localBuild = await _localBuildNumber();
      final releaseBuild = _releaseBuildNumber(latestRelease);
      final hashDiffers = localBuildNumber != latestBuildNumber &&
          localBuildNumber != rLatestBuildNumber;
      final isNewer = (localBuild > 0 && releaseBuild > 0)
          ? releaseBuild > localBuild && hashDiffers
          : hashDiffers;
      showDebugSnackbar(
        '版本检查',
        '本地构建号 $localBuild，最新构建号 $releaseBuild',
      );
      if (isNewer && !kDebugMode) {
        // 有新版本可用
        _showReleaseUpdateDialog(latestRelease, latestBuild);
      } else {
        pendingUpdate.value = null;
      }
    } catch (e, stackTrace) {
      debugPrint('检查 Releases 更新失败: $e\n$stackTrace');
      // Update checks are opportunistic. Do not surface network internals or
      // interrupt the main workspace when GitHub is unavailable.
      showDebugSnackbar('暂时无法检查更新', '将在下次启动时自动重试');
    }
  }

  /// 更新提示的停靠区域：底边让出播放栏（桌面端播放栏约 60px，再留 16px 间距）。
  static EdgeInsets get _updateToastArea => EdgeInsets.fromLTRB(
    16,
    100,
    16,
    (isWindows || isMacOS) ? 92 : 80,
  );

  /// 桌面端：卡片从内容区右下角弹出；收起时不留悬浮圆点（无论停在哪里
  /// 都会压住歌单行或内容），改由侧栏操作栏里的「发现新版本」按钮重新打开。
  static bool get _isDesktopUpdateUi => isWindows || isMacOS;
  static bool get _updateToastAtEnd => _isDesktopUpdateUi;

  /// 已发现但用户暂未处理的更新，供侧栏按钮显示与重新打开。
  final Rxn<(GitHubRelease, ReleaseAsset)> pendingUpdate = Rxn();
  bool _updateDownloading = false;

  void reopenPendingUpdate() {
    final pending = pendingUpdate.value;
    if (pending == null) return;
    _showReleaseUpdateDialog(pending.$1, pending.$2);
  }

  /// 显示 Release 更新对话框
  void _showReleaseUpdateDialog(
    GitHubRelease release,
    ReleaseAsset latestBuild,
  ) {
    if (_isDesktopUpdateUi) {
      pendingUpdate.value = (release, latestBuild);
    }
    // 用于控制下载进度和加载状态
    RxBool isUpdating = false.obs;
    ever(isUpdating, (bool v) => _updateDownloading = v);
    RxString progressText = '准备下载'.obs;

    // 构建进度指示器 widget，支持显示百分比
    Widget _buildProgressIcon({bool isPeekIcon = false}) {
      return Obx(() {
        if (!isUpdating.value) {
          return Icon(
            Icons.system_update_rounded,
            color: isPeekIcon ? Get.theme.colorScheme.onPrimary : null,
          );
        }

        // 从 progressText 中提取百分比Ï
        double progress = 0.0;
        if (progressText.value.contains('%')) {
          try {
            progress =
                double.parse(progressText.value.replaceAll('%', '')) / 100.0;
          } catch (e) {
            progress = 0.0;
          }
        }

        return Center(
          child: Stack(
            alignment: Alignment.center,
            children: [
              MotorCircularProgressIndicator(
                strokeWidth: 2,
                value: progress > 0 ? progress : null,
                color: Get.theme.colorScheme.onPrimary,
              ),
            ],
          ).sbs(16),
        );
      });
    }

    draggableToastManager.show(
      inLockMode: true,
      icon: _buildProgressIcon(isPeekIcon: true),
      config: DraggableToastConfig(
        areaPadding: _updateToastArea,
        startAtEnd: _updateToastAtEnd,
        // 下载中仍收成进度圆点；其余情况桌面端收起即关闭，入口在侧栏。
        dismissOnPeek: _isDesktopUpdateUi ? () => !_updateDownloading : null,
        snapThreshold: 60,
        expandedWidth: 300,
        collapsedSize: 46,
        snapEdges: {ToastSnapEdge.left, ToastSnapEdge.right},
      ),
      onDismiss: () {},
      builder: (context, state, controller) {
        return Padding(
          padding: EdgeInsets.all(8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              ListTile(
                contentPadding: EdgeInsets.only(left: 16),
                title: Text('发现新版本', style: Get.theme.textTheme.titleMedium),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FittedBox(
                      child: Text(
                        '版本: ${release.tagName}',
                        maxLines: 1,
                        style: Get.theme.textTheme.bodyMedium,
                      ),
                    ),
                  ],
                ),
                trailing: IconButton(
                  onPressed: controller.peek,
                  icon: Icon(Icons.minimize_rounded),
                ),
              ),
              FittedBox(
                child: Text(
                  '构建hash:${p.basenameWithoutExtension(latestBuild.name).split('-').last}',
                  maxLines: 1,
                  style: Get.theme.textTheme.bodySmall,
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Obx(
                    () => TextButton(
                      onPressed: isUpdating.value
                          ? null
                          : () {
                              controller.exitLockedMode();
                              debugPrint(controller.isLockedMode.toString());
                              controller.hide();
                            },
                      child: Text(
                        '稍后更新',
                        style: TextStyle(color: Get.theme.colorScheme.primary),
                      ),
                    ),
                  ),
                  Obx(
                    () => ElevatedButton.icon(
                      onPressed: isUpdating.value
                          ? null
                          : () async {
                              // 进入锁定模式，防止用户滑动时关闭Toast
                              controller.enterLockedMode();
                              Future.delayed(Duration(milliseconds: 2000), () {
                                controller.peek();
                              });
                              isUpdating.value = true;
                              progressText.value = '准备下载';
                              await _downloadAndUpdateRelease(
                                latestBuild,
                                isUpdating,
                                progressText,
                              );
                              // 下载完成后返回正常模式
                              controller.exitLockedMode();
                            },
                      icon: _buildProgressIcon(),
                      label: FittedBox(
                        child: Obx(
                          () => Text(
                            isUpdating.value ? progressText.value : '立即更新',
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  /// 下载并更新 Release
  Future<void> _downloadAndUpdateRelease(
    ReleaseAsset latestBuild,
    RxBool isUpdating,
    RxString progressText,
  ) async {
    try {
      progressText.value = '获取链接';
      final downloadUrl = _validatedReleaseDownloadUrl(latestBuild);

      final tempPath = (await xuanGetdownloadDirectory()).path;
      final fileName = latestBuild.name;
      final filePath = p.join(tempPath, fileName);

      progressText.value = '检查本地';
      final digest = _requiredReleaseDigest(latestBuild);
      final needDownload = await _checkReleaseFileHash(filePath, digest);

      if (!needDownload) {
        progressText.value = '正在处理';
        await _processReleaseUpdate(filePath, tempPath);
        isUpdating.value = false;
        return;
      }

      progressText.value = '正在下载';
      final hyperDownloadController = Get.put(HyperDownloadController());

      await hyperDownloadController.downloadFile(
        url: downloadUrl,
        savePath: filePath,
        digest: digest,
        showDialog: false,
        onProgress: (info) {
          progressText.value = info.total > 0
              ? '${(info.fraction * 100).toStringAsFixed(1)}%'
              : '已下载 ${(info.received / 1048576).toStringAsFixed(1)} MB';
        },
        onComplete: () async {
          if (!await _verifySha256File(filePath, digest)) {
            try {
              await File(filePath).delete();
            } catch (_) {}
            throw const FormatException('安装包校验失败，请重新下载');
          }
          progressText.value = '正在处理';
          await _processReleaseUpdate(filePath, tempPath);
          isUpdating.value = false;
        },
        onFailed: (String reason) {
          showErrorSnackbar('下载失败', reason);
          isUpdating.value = false;
        },
      );
      // 下载被取消时两个回调都不会触发，这里兜底恢复按钮状态。
      isUpdating.value = false;
    } on _MissingChecksumException catch (e) {
      isUpdating.value = false;
      await _offerOpenReleasePage(e.pageUrl);
    } catch (e) {
      debugPrint('下载 Release 失败: $e');
      showErrorSnackbar('下载失败', e.toString());
      isUpdating.value = false;
    }
  }

  String _requiredReleaseDigest(ReleaseAsset asset) {
    final digest = asset.digest?.trim() ?? '';
    final match = RegExp(r'^sha256:[0-9a-fA-F]{64}$').firstMatch(digest);
    if (match == null) {
      throw _MissingChecksumException(_releasePageUrl(asset));
    }
    return digest.substring('sha256:'.length).toLowerCase();
  }

  static const String _releasesPageUrl =
      'https://github.com/HBWuChang/listen1_xuan/releases';

  /// Release 页面地址：从安装包地址 `.../releases/download/{tag}/{name}`
  /// 推出 `.../releases/tag/{tag}`，推不出时退回 Releases 列表页。
  static String _releasePageUrl(ReleaseAsset asset) {
    final uri = Uri.tryParse(asset.browserDownloadUrl);
    final segments = uri?.pathSegments ?? const <String>[];
    final index = segments.indexOf('download');
    if (uri != null &&
        uri.scheme == 'https' &&
        uri.host == 'github.com' &&
        index > 0 &&
        segments[index - 1] == 'releases' &&
        index + 1 < segments.length) {
      return '$_releasesPageUrl/tag/${Uri.encodeComponent(segments[index + 1])}';
    }
    return _releasesPageUrl;
  }

  /// 构建产物对应的 Actions 运行页面，拿不到运行 id 时退回 Releases 列表页。
  static String _artifactPageUrl(dynamic artifact) {
    final run = artifact is Map ? artifact['workflow_run'] : null;
    final runId = int.tryParse(
      (run is Map ? run['id'] : null)?.toString() ?? '',
    );
    if (runId == null) return _releasesPageUrl;
    return 'https://github.com/HBWuChang/listen1_xuan/actions/runs/$runId';
  }

  /// 发布文件没有 SHA-256 校验值时不在应用内安装（无法确认文件完整、未被篡改），
  /// 说明原因并让用户选择打开发布页面手动下载。
  Future<void> _offerOpenReleasePage(String pageUrl) async {
    final open = await showConfirmDialog(
      '这个版本的发布文件没有提供 SHA-256 校验值，无法确认下载的文件完整且未被篡改，'
          '因此不会在应用内自动更新。\n\n可以打开发布页面手动下载安装。',
      '发布文件缺少校验值',
      confirmText: '打开发布页面',
      cancelText: '关闭',
    );
    if (!open) return;
    try {
      await launchUrl(Uri.parse(pageUrl), mode: LaunchMode.externalApplication);
    } catch (e) {
      showErrorSnackbar('无法打开发布页面', e.toString());
    }
  }

  String _validatedReleaseDownloadUrl(ReleaseAsset asset) {
    final uri = Uri.tryParse(asset.browserDownloadUrl);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != 'github.com' ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const FormatException('更新下载地址不是受信任的 GitHub 地址');
    }
    final segments = uri.pathSegments;
    if (segments.length != 6 ||
        segments[0] != 'HBWuChang' ||
        segments[1] != 'listen1_xuan' ||
        segments[2] != 'releases' ||
        segments[3] != 'download' ||
        segments[5] != asset.name) {
      throw const FormatException('更新下载地址不属于目标仓库');
    }
    return uri.toString();
  }

  /// 检查 Release 文件哈希是否匹配
  /// 返回 true 表示需要下载，false 表示文件已存在且哈希匹配
  Future<bool> _checkReleaseFileHash(
    String filePath,
    String expectedHash,
  ) async {
    final cleanExpectedHash = expectedHash.trim().toLowerCase();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(cleanExpectedHash)) {
      return true;
    }

    if (!await File(filePath).exists()) {
      return true;
    }

    try {
      if (isAndroid) {
        final digest = await sha256.bind(File(filePath).openRead()).first;
        return digest.toString().toLowerCase() != cleanExpectedHash;
      }
      List<String> hashCommand;
      if (isWindows) {
        hashCommand = ['certutil', '-hashfile', filePath, 'SHA256'];
      } else if (isMacOS) {
        hashCommand = ['shasum', '-a', '256', filePath];
      } else {
        return true;
      }

      final result = await Process.run(hashCommand[0], hashCommand.sublist(1));
      if (result.exitCode != 0) return true;
      final actualHash = _extractHash(result.stdout.toString(), hashCommand[0]);
      return actualHash.toLowerCase() != cleanExpectedHash;
    } catch (e) {
      debugPrint('Release 文件哈希检查失败: $e');
      return true;
    }
  }

  /// 从 Release 中选择对应平台的 Asset
  ReleaseAsset? _selectReleaseAsset(GitHubRelease release) {
    if (release.assets.isEmpty) {
      return null;
    }

    List<ReleaseAsset> assets = release.assets;
    assets.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    // 先按当前构建的 FFmpeg 变体过滤（带 FFmpeg 的产物名含 `ffmpeg`）
    assets = assets
        .where((asset) => _matchesFfmpegVariant(asset.name))
        .toList();
    if (assets.isEmpty) {
      return null;
    }
    if (isWindows) {
      for (var asset in assets) {
        if (asset.name.toLowerCase().contains('windows') &&
            (asset.name.endsWith('.exe') || asset.name.endsWith('.zip'))) {
          return asset;
        }
      }
    } else if (isMacOS) {
      final tag = macosArchTag;
      ReleaseAsset? universal;
      for (final asset in assets) {
        final n = asset.name.toLowerCase();
        if (!n.contains('macos') ||
            !(n.endsWith('.dmg') || n.endsWith('.zip'))) {
          continue;
        }
        if (tag.isEmpty) return asset;
        if (_matchesMacosArch(n, tag)) return asset;
        // 拆分前的老 Release 只有 universal 包，作为兼容兜底
        if (universal == null &&
            !_matchesMacosArch(n, 'apple-silicon') &&
            !_matchesMacosArch(n, 'intel')) {
          universal = asset;
        }
      }
      return universal;
    } else if (isAndroid) {
      List<ReleaseAsset> apkAssets = assets
          .where((asset) => isAndroidUpdatePackage(asset.name))
          .toList();
      if (apkAssets.isNotEmpty) {
        switch (SysInfo.kernelArchitecture.name) {
          case "ARM64":
            apkAssets = apkAssets
                .where((i) => i.name.toString().contains("arm64"))
                .toList();
            break;
          case "ARM":
            apkAssets = apkAssets
                .where((i) => i.name.toString().contains("armeabi"))
                .toList();
            break;
          case "X86_64":
            apkAssets = apkAssets
                .where((i) => i.name.toString().contains("x86_64"))
                .toList();
            break;
          default:
            apkAssets = apkAssets;
        }
        apkAssets.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
        // GitHub release 上传时会把文件名中的空格替换为 `.`，
        // 因此这里用点号匹配 "without.embedded.Cronet"。
        if (cronetHttpNoPlay) {
          apkAssets.removeWhere(
            (asset) => asset.name.contains("without.embedded.Cronet"),
          );
        } else {
          apkAssets.removeWhere(
            (asset) => !asset.name.contains("without.embedded.Cronet"),
          );
        }
        apkAssets = preferAndroidZip(apkAssets, (asset) => asset.name);
        return apkAssets.isNotEmpty ? apkAssets.first : null;
      }
    }

    return null;
  }

  /// ===================== FFmpeg 变体切换 =====================

  /// 目标（相反）FFmpeg 变体：当前带 FFmpeg 则切换到精简版，反之亦然。
  bool get _targetFfmpegEnabled => !isFfmpegEnabled;

  /// 当前平台是否支持 FFmpeg 变体切换（iOS 无自装能力）。
  bool get canSwitchFfmpegVariant => isAndroid || isWindows || isMacOS;

  String _variantDisplayName(bool ffmpegEnabled) =>
      ffmpegEnabled ? '有 FFmpeg 版' : '无 FFmpeg 版';

  /// 从资产名提取构建 hash（资产名以 `-<hash>` 结尾）。
  String _assetHash(String name) =>
      p.basenameWithoutExtension(name).split('-').last;

  /// 按平台与目标变体筛选可安装的 Release 资产。
  List<ReleaseAsset> _filterSwitchAssets(
    List<ReleaseAsset> assets, {
    required bool ffmpegEnabled,
    String? hash,
  }) {
    var list = assets
        .where(
          (asset) => _matchesFfmpegVariant(asset.name, enabled: ffmpegEnabled),
        )
        .where((asset) => hash == null || _assetHash(asset.name) == hash)
        .toList();

    if (isWindows) {
      list = list
          .where(
            (asset) =>
                asset.name.toLowerCase().contains('windows') &&
                asset.name.toLowerCase().endsWith('.zip'),
          )
          .toList();
    } else if (isMacOS) {
      list = list.where((asset) {
        final n = asset.name.toLowerCase();
        return n.contains('macos') && n.endsWith('.zip');
      }).toList();
      final tag = macosArchTag;
      if (tag.isNotEmpty) {
        final exact = list
            .where((a) => _matchesMacosArch(a.name, tag))
            .toList();
        // 精确命中本机芯片；否则只接受无芯片标记的 universal 老包
        list = exact.isNotEmpty
            ? exact
            : list
                  .where(
                    (a) =>
                        !_matchesMacosArch(a.name, 'apple-silicon') &&
                        !_matchesMacosArch(a.name, 'intel'),
                  )
                  .toList();
      }
    } else if (isAndroid) {
      list = list.where((asset) => isAndroidUpdatePackage(asset.name)).toList();
      switch (SysInfo.kernelArchitecture.name) {
        case "ARM64":
          list = list.where((asset) => asset.name.contains('arm64')).toList();
          break;
        case "ARM":
          list = list.where((asset) => asset.name.contains('armeabi')).toList();
          break;
        case "X86_64":
          list = list.where((asset) => asset.name.contains('x86_64')).toList();
          break;
      }
      // GitHub release 上传时会把文件名中的空格替换为 `.`，
      // 因此这里用点号匹配 "without.embedded.Cronet"。
      if (cronetHttpNoPlay) {
        list.removeWhere(
          (asset) => asset.name.contains("without.embedded.Cronet"),
        );
      } else {
        list.removeWhere(
          (asset) => !asset.name.contains("without.embedded.Cronet"),
        );
      }
    } else {
      return [];
    }

    list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return isAndroid ? preferAndroidZip(list, (asset) => asset.name) : list;
  }

  /// 查找与当前构建 hash 完全相同、目标 FFmpeg 变体的资产。
  ///
  /// 仅当同一 Release 同时存在当前变体与目标变体时才算命中，
  /// 避免把仅有单变体命名的旧 Release 误判为精简版。
  ReleaseAsset? _findExactVariantAsset(List<GitHubRelease> releases) {
    for (final release in releases) {
      final current = _filterSwitchAssets(
        release.assets,
        ffmpegEnabled: isFfmpegEnabled,
        hash: buildGitHash,
      );
      if (current.isEmpty) continue;
      final target = _filterSwitchAssets(
        release.assets,
        ffmpegEnabled: _targetFfmpegEnabled,
        hash: buildGitHash,
      );
      if (target.isNotEmpty) return target.first;
    }
    return null;
  }

  /// 从指定 Release 中挑选目标变体的可安装资产。
  ReleaseAsset? _pickTargetVariantAsset(GitHubRelease release) {
    final list = _filterSwitchAssets(
      release.assets,
      ffmpegEnabled: _targetFfmpegEnabled,
    );
    return list.isEmpty ? null : list.first;
  }

  /// 切换到相反的 FFmpeg 变体：优先同 hash 精确匹配，
  /// 未命中时弹窗让用户选择从最新正式版或 PreRelease 下载。
  Future<void> switchFfmpegVariant() async {
    if (!canSwitchFfmpegVariant) {
      showWarningSnackbar('当前平台不支持切换 FFmpeg 变体', null);
      return;
    }
    if (isEmpty(buildGitHash)) {
      showWarningSnackbar('开发构建不支持切换', '当前构建未包含 gitHash');
      return;
    }
    try {
      final releases = await Github.getReleasesList();
      if (releases.isEmpty) {
        showDebugSnackbar('未能获取 Releases 列表', null);
        return;
      }
      final targetAsset = _findExactVariantAsset(releases);
      if (targetAsset != null) {
        await _confirmAndSwitchVariant(targetAsset);
        return;
      }
      await _showVariantFallbackDialog(releases);
    } catch (e) {
      showErrorSnackbar('切换 FFmpeg 变体失败', e.toString());
    }
  }

  /// 切换时的平台特定提示。
  String? _switchPlatformTip() {
    if (isWindows) {
      return '更新时应用会被关闭，由脚本完成替换并重启。';
    } else if (isMacOS) {
      return '若脚本被拦截，请在 系统设置 → 隐私与安全性 中手动允许。';
    } else if (isAndroid) {
      return '安装时请允许来自本应用的未知来源安装。';
    }
    return null;
  }

  /// 拼装切换确认信息（目标变体、hash、大小及平台提示）。
  String _switchVariantMessage(ReleaseAsset asset) {
    final targetName = _variantDisplayName(_targetFfmpegEnabled);
    final sizeMb = (asset.size / 1024 / 1024).toStringAsFixed(2);
    final buffer = StringBuffer()
      ..writeln('目标版本：$targetName')
      ..writeln('Build hash：${_assetHash(asset.name)}')
      ..writeln('文件大小：$sizeMb MB')
      ..writeln()
      ..writeln('切换后用户数据保留，安装将由系统确认。');
    final tip = _switchPlatformTip();
    if (tip != null) buffer.writeln(tip);
    return buffer.toString().trimRight();
  }

  /// 确认后下载并安装目标变体。
  Future<void> _confirmAndSwitchVariant(ReleaseAsset asset) async {
    final targetName = _variantDisplayName(_targetFfmpegEnabled);
    final confirmed = await showConfirmDialog(
      _switchVariantMessage(asset),
      '切换到$targetName',
      confirmText: '下载并安装',
      cancelText: '取消',
    );
    if (confirmed != true) return;
    await _downloadVariantWithProgress(asset, targetName);
  }

  /// 展示可拖动下载进度 Toast 并执行下载安装。
  Future<void> _downloadVariantWithProgress(
    ReleaseAsset asset,
    String targetName,
  ) async {
    final isUpdating = true.obs;
    final progressText = '准备下载'.obs;

    final toastController = draggableToastManager.show(
      inLockMode: true,
      icon: Icon(
        Icons.system_update_alt_rounded,
        color: Get.theme.colorScheme.onPrimary,
      ),
      config: DraggableToastConfig(
        areaPadding: _updateToastArea,
        startAtEnd: _updateToastAtEnd,
        snapThreshold: 60,
        expandedWidth: 300,
        collapsedSize: 46,
        snapEdges: {ToastSnapEdge.left, ToastSnapEdge.right},
      ),
      onDismiss: () {},
      builder: (context, state, controller) {
        return Padding(
          padding: EdgeInsets.all(8),
          child: Row(
            children: [
              Obx(() {
                final text = progressText.value;
                double progress = 0.0;
                if (text.contains('%')) {
                  progress =
                      (double.tryParse(text.replaceAll('%', '')) ?? 0) / 100.0;
                }
                return MotorCircularProgressIndicator(
                  strokeWidth: 2,
                  value: progress > 0 ? progress : null,
                  color: Get.theme.colorScheme.primary,
                );
              }).sbs(16),
              12.sbw,
              Expanded(
                child: Obx(
                  () => Text(
                    '切换到$targetName：${progressText.value}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Get.theme.textTheme.bodyMedium,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );

    try {
      await _downloadAndUpdateRelease(asset, isUpdating, progressText);
    } finally {
      toastController.exitLockedMode();
      toastController.hide();
    }
  }

  /// hash 未命中时的回退弹窗：从最新正式版或最新 PreRelease 下载目标变体。
  Future<void> _showVariantFallbackDialog(List<GitHubRelease> releases) async {
    final targetName = _variantDisplayName(_targetFfmpegEnabled);

    GitHubRelease? stableRelease;
    for (final release in releases) {
      if (!release.prerelease) {
        stableRelease = release;
        break;
      }
    }
    final stable = stableRelease;
    final latestRelease = releases.first;

    final currentBuildNumber =
        int.tryParse((await PackageInfo.fromPlatform()).buildNumber) ?? 0;

    ListTile buildOption({
      required String title,
      required GitHubRelease release,
      required ReleaseAsset? asset,
    }) {
      final targetBuildNumber =
          int.tryParse(release.tagName.split('+').last) ?? 0;
      final isDowngrade =
          currentBuildNumber > 0 &&
          targetBuildNumber > 0 &&
          targetBuildNumber < currentBuildNumber;
      final enabled = asset != null && !isDowngrade;

      String subtitle;
      if (asset == null) {
        subtitle = '该渠道未找到$targetName安装包';
      } else {
        final sizeMb = (asset.size / 1024 / 1024).toStringAsFixed(2);
        subtitle =
            '版本：${release.tagName}\n'
            'Build hash：${_assetHash(asset.name)}\n'
            '文件大小：$sizeMb MB';
        if (isDowngrade) {
          subtitle += '\n目标版本低于当前版本（$currentBuildNumber），已禁用';
        }
      }

      return ListTile(
        enabled: enabled,
        contentPadding: EdgeInsets.zero,
        title: Text(title),
        subtitle: Text(subtitle),
        onTap: enabled ? () => Get.back(result: asset) : null,
      );
    }

    final selected = await Get.dialog<ReleaseAsset>(
      AlertDialog(
        title: const Text('未找到相同 Build hash 的另一变体'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '当前构建（hash：$buildGitHash）没有可直接切换的$targetName，'
                '请选择从最新渠道下载：',
              ),
              const SizedBox(height: 8),
              if (stable != null)
                buildOption(
                  title: '最新正式版',
                  release: stable,
                  asset: _pickTargetVariantAsset(stable),
                ),
              if (stable == null || latestRelease.id != stable.id)
                buildOption(
                  title: '最新 PreRelease',
                  release: latestRelease,
                  asset: _pickTargetVariantAsset(latestRelease),
                ),
              if (_switchPlatformTip() != null) ...[
                const SizedBox(height: 8),
                Text(
                  _switchPlatformTip()!,
                  style: TextStyle(
                    fontSize: 12,
                    color: Get.theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Get.back(), child: const Text('取消')),
        ],
      ),
    );

    if (selected == null) return;
    await _downloadVariantWithProgress(selected, targetName);
  }

  /// 处理 Release 更新
  Future<void> _processReleaseUpdate(String filePath, String tempPath) async {
    try {
      showSuccessSnackbar('下载完成，准备更新', null);

      if (isWindows) {
        await _performWindowsExtractAndUpdate(tempPath, filePath);
      } else if (isMacOS) {
        await _performMacosExtractAndUpdate(tempPath, filePath);
      } else if (isAndroid) {
        await _extractAndInstallApk(tempPath, filePath);
      } else {
        showWarningSnackbar('当前平台暂不支持自动更新', null);
      }
    } catch (e) {
      debugPrint('处理 Release 更新失败: $e');
      showErrorSnackbar('更新处理失败', e.toString());
    }
  }

  /// 处理 Release 更新
  Future<void> processFileUpdate(List<String> filePaths) async {
    try {
      if (filePaths.isEmpty) return;
      if (filePaths.length == 1 && isWindows) {
        String filePath = filePaths.first;
        final basename = p.basename(filePath);
        if (basename.endsWith('.zip') &&
            basename.startsWith('windows-build-artifact')) {
          showInfoSnackbar('正在安装更新...', null);
          final downDir = (await xuanGetdownloadDirectory()).path;
          // 移动文件到下载目录
          final newFilePath = p.join(downDir, 'canary.zip');
          if (filePath != newFilePath) {
            await File(filePath).copy(newFilePath);
            File(filePath).delete().catchError((e) {
              showDebugSnackbar('删除原文件失败', '请手动删除 $filePath');
            });
            filePath = newFilePath;
          }
          await _performWindowsExtractAndUpdate(downDir, filePath);
          return;
        }
      }
      Get.find<PasteController>().onFilesPasted(filePaths);
    } catch (e) {
      debugPrint('处理文件更新失败: $e');
      showErrorSnackbar('处理文件更新失败', e.toString());
    }
  }
}

/// 发布文件缺少（或格式无效的）SHA-256 校验值。
class _MissingChecksumException implements Exception {
  const _MissingChecksumException(this.pageUrl);

  final String pageUrl;

  @override
  String toString() => '发布文件缺少 SHA-256 校验值';
}
