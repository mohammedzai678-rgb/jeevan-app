/// Offline SMS dispatch service — uses a native Android MethodChannel.
///
/// Sends SOS alerts directly from the device SIM card using Android's
/// built-in SmsManager, with no third-party package required.
/// On iOS the native SMS compose screen is opened instead (iOS does not
/// allow background SMS).
library;

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';

/// Result of a direct SMS dispatch.
class OfflineSmsResult {
  const OfflineSmsResult({
    required this.sentCount,
    required this.failedCount,
    this.usedNativeApp = false,
  });

  /// Number of phone numbers where the SMS was sent successfully.
  final int sentCount;

  /// Number of phone numbers where delivery failed.
  final int failedCount;

  /// Whether the native SMS app was opened instead of background send.
  final bool usedNativeApp;

  bool get anySuccess => sentCount > 0;
  bool get allFailed => sentCount == 0 && failedCount > 0;
}

class OfflineSmsService {
  OfflineSmsService._();

  /// MethodChannel that calls into the native Kotlin SmsHelper.
  static const _channel = MethodChannel('jeevan/sms');

  // ── Public API ──────────────────────────────────────────────────────────────

  /// Sends [message] to every number in [phones] directly via the device SIM.
  ///
  /// - Android: uses SmsManager (no internet needed), after requesting
  ///   SEND_SMS permission.  Falls back to native compose app if permission
  ///   is denied.
  /// - iOS / Web: opens the native SMS compose screen for the first number.
  ///
  /// Phone numbers must be the profile-saved emergency contacts only.
  static Future<OfflineSmsResult> sendToAll({
    required List<String> phones,
    required String message,
  }) async {
    final numbers = phones
        .map((p) => p.replaceAll(RegExp(r'\s+'), ''))
        .where((p) => p.isNotEmpty)
        .toList();

    if (numbers.isEmpty) {
      return const OfflineSmsResult(sentCount: 0, failedCount: 0);
    }

    if (!kIsWeb && Platform.isAndroid) {
      return _sendAndroid(numbers, message);
    }
    // iOS / other — open native compose for first contact.
    return _openNativeApp(numbers.first, message);
  }

  // ── Android path (native MethodChannel → Kotlin SmsManager) ─────────────────

  static Future<OfflineSmsResult> _sendAndroid(
    List<String> phones,
    String message,
  ) async {
    // Request SEND_SMS permission.
    var status = await Permission.sms.status;
    if (!status.isGranted) {
      status = await Permission.sms.request();
    }
    if (!status.isGranted) {
      debugPrint('[Sms] SEND_SMS denied — opening native compose');
      return _openNativeApp(phones.first, message);
    }

    int sent = 0;
    int failed = 0;

    for (final phone in phones) {
      try {
        final ok = await _channel.invokeMethod<bool>('sendSms', {
          'to': phone,
          'body': _truncate(message, 1600),
        });
        if (ok == true) {
          sent++;
        } else {
          failed++;
        }
      } catch (e) {
        debugPrint('[Sms] Send to $phone failed: $e');
        failed++;
      }
    }

    debugPrint('[Sms] sent=$sent failed=$failed');
    return OfflineSmsResult(sentCount: sent, failedCount: failed);
  }

  // ── iOS / fallback: open native SMS compose ──────────────────────────────────

  static Future<OfflineSmsResult> _openNativeApp(
    String phone,
    String message,
  ) async {
    final uri = Uri.parse(
        'sms:$phone?body=${Uri.encodeComponent(_truncate(message, 1600))}');
    final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    return OfflineSmsResult(
      sentCount: launched ? 1 : 0,
      failedCount: launched ? 0 : 1,
      usedNativeApp: true,
    );
  }

  // ── Helpers ──────────────────────────────────────────────────────────────────

  static String _truncate(String s, int maxLen) =>
      s.length > maxLen ? '${s.substring(0, maxLen - 1)}…' : s;
}
