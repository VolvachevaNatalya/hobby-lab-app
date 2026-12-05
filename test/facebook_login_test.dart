/// Flutter unit tests for Facebook login and account-linking flows.
///
/// Covers the Android/Classic path only. The iOS Limited Login path
/// (LoginTracking.limited → OIDC JWT) cannot be unit-tested on Linux because
/// Platform.isIOS == false — loginWithFacebook() and linkFacebookProvider()
/// branch on Platform.isIOS at runtime, so the Limited Login branch is
/// unreachable in the test harness. Device tests are required for iOS coverage.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:hobby_lab/services/api_service.dart';

http.Response _json(int status, Map<String, dynamic> body) => http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json'},
    );

// Classic (Android) mock token returned by the Facebook SDK method channel.
const _classicTokenMock = {
  'userId': '136742241592917',
  'token': 'classic-fb-access-token-string',
  'expires': 9999999999999,
  'lastRefresh': 1610051315980,
  'applicationId': '1329834907365798',
  'graphDomain': 'facebook',
  'isExpired': false,
  'grantedPermissions': ['email', 'public_profile'],
  'declinedPermissions': <String>[],
  'dataAccessExpirationTime': 9999999999999,
};

const MethodChannel _fbChannel = MethodChannel('app.meedu/flutter_facebook_auth');

void _setFbChannelMock(Future<dynamic> Function(MethodCall) handler) {
  TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_fbChannel, handler);
}

void _clearFbChannelMock() {
  TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_fbChannel, null);
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
  });

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    ApiService.resetForTesting();
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(_clearFbChannelMock);

  // ── loginWithFacebook (Android/Classic path) ─────────────────────────────

  group('loginWithFacebook — Android Classic path', () {
    test('success: stores token and returns normally', () async {
      _setFbChannelMock((call) async {
        if (call.method == 'login') return _classicTokenMock;
        return null;
      });
      ApiService.setRawClientForTesting(
        MockClient((_) async => _json(200, {
              'access_token': 'jwt-access-123',
              'refresh_token': 'jwt-refresh-456',
            })),
      );

      await expectLater(ApiService.loginWithFacebook(), completes);

      // Stored token should be readable from secure storage.
      final stored = await ApiService.getSavedToken();
      expect(stored, 'jwt-access-123');
    });

    test('cancellation: throws "Facebook sign-in cancelled"', () async {
      _setFbChannelMock((call) async {
        if (call.method == 'login') {
          throw PlatformException(code: 'CANCELLED', message: 'User cancelled');
        }
        return null;
      });

      await expectLater(
        ApiService.loginWithFacebook(),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('cancelled'),
        )),
      );
    });

    test('SDK failure: throws exception with failure message', () async {
      _setFbChannelMock((call) async {
        if (call.method == 'login') {
          throw PlatformException(code: 'FAILED', message: 'SDK error');
        }
        return null;
      });

      await expectLater(
        ApiService.loginWithFacebook(),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('Facebook sign-in failed'),
        )),
      );
    });

    test('backend 401: throws exception with status code', () async {
      _setFbChannelMock((call) async {
        if (call.method == 'login') return _classicTokenMock;
        return null;
      });
      ApiService.setRawClientForTesting(
        MockClient(
            (_) async => http.Response('{"detail":"Unauthorized"}', 401,
                headers: {'content-type': 'application/json'})),
      );

      await expectLater(
        ApiService.loginWithFacebook(),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('401'),
        )),
      );
    });

    test('backend network failure: propagates exception', () async {
      _setFbChannelMock((call) async {
        if (call.method == 'login') return _classicTokenMock;
        return null;
      });
      ApiService.setRawClientForTesting(
        MockClient((_) async => throw http.ClientException('Network error')),
      );

      await expectLater(
        ApiService.loginWithFacebook(),
        throwsA(isA<Exception>()),
      );
    });
  });

  // ── linkFacebookProvider (Android/Classic path) ──────────────────────────

  group('linkFacebookProvider — Android Classic path', () {
    test('success: returns normally on 200', () async {
      _setFbChannelMock((call) async {
        if (call.method == 'login') return _classicTokenMock;
        return null;
      });
      ApiService.setInnerClientForTesting(
        MockClient((_) async => http.Response('{"status":"linked"}', 200,
            headers: {'content-type': 'application/json'})),
      );

      await expectLater(ApiService.linkFacebookProvider(), completes);
    });

    test('cancellation: throws "Facebook sign-in cancelled"', () async {
      _setFbChannelMock((call) async {
        if (call.method == 'login') {
          throw PlatformException(code: 'CANCELLED', message: 'User cancelled');
        }
        return null;
      });

      await expectLater(
        ApiService.linkFacebookProvider(),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('cancelled'),
        )),
      );
    });

    test('backend 409 conflict: throws exception with status code', () async {
      _setFbChannelMock((call) async {
        if (call.method == 'login') return _classicTokenMock;
        return null;
      });
      ApiService.setInnerClientForTesting(
        MockClient((_) async => http.Response(
            jsonEncode({'detail': 'Already linked to another account'}),
            409,
            headers: {'content-type': 'application/json'})),
      );

      await expectLater(
        ApiService.linkFacebookProvider(),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('409'),
        )),
      );
    });
  });
}
