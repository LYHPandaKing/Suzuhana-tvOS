import 'package:flutter/services.dart';

/// Result of a native WebKit sniffing pass on tvOS.
class TvosWebViewSniffResult {
  const TvosWebViewSniffResult({
    required this.url,
    this.kind = 'video',
    this.method,
    this.body,
  });

  final String url;

  /// 'video' for a media URL, 'iframe' for a legacy-parser iframe URL.
  final String kind;

  /// HTTP method that produced [body] (playlists fetched by non-GET
  /// requests cannot be replayed by URL alone).
  final String? method;
  final String? body;
}

/// Talks to the tvOS native side, which dlopens the system WebKit
/// (private on tvOS) and runs the same sniffing scripts Kazumi uses
/// on iOS. Returns null when WebKit cannot be loaded or nothing is
/// found, so callers can fall back to HTTP-only resolution.
class KazumiTvosWebView {
  KazumiTvosWebView._();

  static const _channel = MethodChannel('kazumi_tvos_webview');

  static Future<bool> canOpenUrl(String url) async {
    try {
      return await _channel
              .invokeMethod<bool>('canOpenUrl', {'url': url}) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> playNative(String url, {String? title, String? danmakuJson}) async {
    try {
      final ok = await _channel.invokeMethod<bool>(
          'playNative', {'url': url, 'title': title, 'danmaku': danmakuJson});
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> openUrl(String url) async {
    try {
      return await _channel.invokeMethod<bool>('openUrl', {'url': url}) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> isAvailable() async {
    try {
      return await _channel.invokeMethod<bool>('isAvailable') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<TvosWebViewSniffResult?> resolve(
    String pageUrl, {
    required bool useLegacyParser,
    required String userAgent,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'resolve',
        {
          'url': pageUrl,
          'useLegacyParser': useLegacyParser,
          'userAgent': userAgent,
          'timeoutMs': timeout.inMilliseconds,
        },
      );
      final url = result?['url'] as String?;
      if (url == null || url.isEmpty) return null;
      return TvosWebViewSniffResult(
        url: url,
        kind: result?['kind'] as String? ?? 'video',
        method: result?['method'] as String?,
        body: result?['body'] as String?,
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
