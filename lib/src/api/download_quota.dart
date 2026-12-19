/* Copyright (C) OnePub IP Pty Ltd - All Rights Reserved */
import '../onepub_settings.dart';
import '../util/one_pub_token_store.dart';
import '../util/send_command.dart';

/// Download allowance for the organisation selected by the active credential.
class DownloadQuota {
  DownloadQuota._(this.usedBytes, this.limitBytes, this.resetDisplay);

  factory DownloadQuota.fromJson(Map<String, dynamic> json) {
    final used = json['usedBytes'];
    final limit = json['limitBytes'];
    final reset = json['resetDisplay'];
    if (used is! int ||
        used < 0 ||
        limit is! int ||
        limit < 0 ||
        reset is! String ||
        reset.trim().isEmpty) {
      throw const FormatException('Invalid download quota');
    }
    return DownloadQuota._(used, limit, reset);
  }

  final int usedBytes;
  final int limitBytes;
  final String resetDisplay;

  static Future<DownloadQuota?> fetch() async {
    final token = await OnePubTokenStore()
        .getToken(OnePubSettings.use().onepubApiUrl.toString());
    if (token == null) {
      return null;
    }
    final response = await sendCommand(
      command: 'organisation/download-quota',
      authorised: false,
      headers: {'authorization': token},
      commandType: CommandType.cli,
      timeout: const Duration(seconds: 5),
    );
    if (!response.success) {
      return null;
    }
    return response.requireCliBody<DownloadQuota>(DownloadQuota.fromJson);
  }

  Map<String, String> get details {
    final capped = limitBytes > 0;
    final remaining = limitBytes - usedBytes;
    return {
      'Quota': capped ? _size(limitBytes) : 'Uncapped',
      'Used': capped
          ? '${_size(usedBytes)} (${(usedBytes * 1000 ~/ limitBytes) / 10}%)'
          : _size(usedBytes),
      if (capped)
        'Remaining': remaining > 0 ? _size(remaining) : '0 B (quota exhausted)',
      capped ? 'Resets' : 'Next period': resetDisplay,
    };
  }

  static String _size(int bytes) {
    if (bytes < 1000) {
      return '$bytes B';
    }
    final (scale, unit) = switch (bytes) {
      >= 1000000000 => (1000000000, 'GB'),
      >= 1000000 => (1000000, 'MB'),
      _ => (1000, 'KB'),
    };
    final amount =
        (bytes / scale).toStringAsFixed(3).replaceFirst(RegExp(r'\.?0+$'), '');
    return '$amount $unit';
  }
}
