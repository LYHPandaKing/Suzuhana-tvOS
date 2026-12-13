import 'dart:io';
import 'package:flutter/material.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi_tvos_webview/kazumi_tvos_webview.dart';

/// An external player app on Apple TV that accepts a stream URL
/// through its public URL scheme.
///
/// Note: none of these schemes can carry HTTP headers, so streams
/// that require a specific Referer/User-Agent may fail externally
/// even though they play in Kazumi's built-in player. Danmaku is
/// also only available in the built-in player.
class TvosExternalPlayer {
  const TvosExternalPlayer({
    required this.id,
    required this.name,
    required this.probeScheme,
    required this.buildUrl,
  });

  final String id;
  final String name;

  /// Scheme probed with canLaunchUrl; must also be listed in
  /// LSApplicationQueriesSchemes in the tvOS Info.plist.
  final String probeScheme;
  final Uri Function(String mediaUrl, String? title) buildUrl;

  Future<bool> get isInstalled =>
      KazumiTvosWebView.canOpenUrl('$probeScheme://x-callback-url');

  Future<bool> launch(String mediaUrl, {String? title}) =>
      KazumiTvosWebView.openUrl(buildUrl(mediaUrl, title).toString());
}

String _encode(String value) => Uri.encodeComponent(value);

final tvosExternalPlayers = <TvosExternalPlayer>[
  TvosExternalPlayer(
    id: 'infuse',
    name: 'Infuse',
    probeScheme: 'infuse',
    buildUrl: (mediaUrl, title) => Uri.parse(
      'infuse://x-callback-url/play?url=${_encode(mediaUrl)}'
      '${title == null ? '' : '&filename=${_encode(title)}'}',
    ),
  ),
  TvosExternalPlayer(
    id: 'vlc',
    name: 'VLC',
    probeScheme: 'vlc-x-callback',
    buildUrl: (mediaUrl, title) => Uri.parse(
      'vlc-x-callback://x-callback-url/stream?url=${_encode(mediaUrl)}',
    ),
  ),
  TvosExternalPlayer(
    id: 'vidhub',
    name: 'VidHub',
    probeScheme: 'open-vidhub',
    // /open is the form verified to play on current tvOS builds;
    // the newer /play is documented but not yet honoured there.
    buildUrl: (mediaUrl, title) =>
        Uri.parse('open-vidhub://x-callback-url/open?url=${_encode(mediaUrl)}'),
  ),
  TvosExternalPlayer(
    id: 'senplayer',
    name: 'SenPlayer',
    probeScheme: 'senplayer',
    buildUrl: (mediaUrl, title) =>
        Uri.parse('senplayer://x-callback-url/play?url=${_encode(mediaUrl)}'),
  ),
  TvosExternalPlayer(
    id: 'nplayer',
    name: 'nPlayer',
    probeScheme: 'nplayer-http',
    buildUrl: (mediaUrl, title) =>
        Uri.parse('nplayer-${mediaUrl.replaceFirst('://', '://')}'),
  ),
  TvosExternalPlayer(
    id: 'outplayer',
    name: 'OutPlayer',
    probeScheme: 'outplayer',
    buildUrl: (mediaUrl, title) =>
        Uri.parse('outplayer://x-callback-url/play?url=${_encode(mediaUrl)}'),
  ),
  TvosExternalPlayer(
    id: 'fileball',
    name: 'Fileball',
    probeScheme: 'fileball',
    buildUrl: (mediaUrl, title) =>
        Uri.parse('fileball://x-callback-url/play?url=${_encode(mediaUrl)}'),
  ),
  TvosExternalPlayer(
    id: 'hamhub',
    name: 'HamHub',
    probeScheme: 'hamhub',
    buildUrl: (mediaUrl, title) =>
        Uri.parse('hamhub://x-callback-url/play?url=${_encode(mediaUrl)}'),
  ),
];

/// Set by a long press on the play button / source result: the next
/// resolved episode shows the player picker instead of playing
/// straight away in the internal player.
bool tvPreferPlayerPicker = false;

Future<List<TvosExternalPlayer>> installedTvosExternalPlayers() async {
  final installed = <TvosExternalPlayer>[];
  for (final player in tvosExternalPlayers) {
    if (await player.isInstalled) installed.add(player);
  }
  return installed;
}

/// On tvOS, after a media URL is resolved, offer to hand playback to
/// an installed external player. Returns true when an external
/// player was launched (the caller should skip internal playback).
/// When no external player is installed, returns false immediately
/// without showing anything.
Future<bool> offerTvosExternalPlayback(String mediaUrl,
    {String? title, Future<String?>? danmakuJson}) async {
  if (!mediaUrl.startsWith('http')) return false;
  tvPreferPlayerPicker = false;
  // Siri Remote long-press does not reach InkWell reliably, so the
  // picker always shows; internal AVPlayer is the autofocus default
  // and one press plays.
  final installed = await installedTvosExternalPlayers();
  String? danmaku;
  if (danmakuJson != null) {
    try {
      danmaku = await danmakuJson.timeout(const Duration(seconds: 8));
    } catch (_) {}
  }
  final danmakuCount = danmaku == null
      ? 0
      : '"m":'.allMatches(danmaku).length;

  final choice = await KazumiDialog.show<String>(
    builder: (context) => AlertDialog(
      title: const Text('選擇播放器'),
      content: Text(
        'Kazumi 內置播放器支援彈幕（本集已載入 $danmakuCount 條）；'
        '跳去外部播放器就冇彈幕，部分需要 Referer 嘅來源亦可能播唔到。\n\n'
        '串流地址：$mediaUrl',
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop('internal'),
          child: const Text('Kazumi 內置 (AVPlayer)'),
        ),
        for (final player in installed)
          TextButton(
            onPressed: () => Navigator.of(context).pop(player.id),
            child: Text(player.name),
          ),
      ],
    ),
  );
  if (choice == null) return true;
  if (choice == 'internal') {
    return KazumiTvosWebView.playNative(mediaUrl,
        title: title, danmakuJson: danmaku);
  }

  final player = installed.firstWhere((p) => p.id == choice);
  final launched = await player.launch(mediaUrl, title: title);
  KazumiLogger().i(
    'External player ${player.name} launch '
    '${launched ? 'succeeded' : 'failed'} for $mediaUrl',
  );
  return launched;
}
