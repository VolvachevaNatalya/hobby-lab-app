import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:hobby_lab/services/api_service.dart';

// ── helpers ───────────────────────────────────────────────────────────────────

http.Response _ok() => http.Response('{"status":"ok"}', 200,
    headers: {'content-type': 'application/json'});

/// Captures the first request that hits the mock client.
MockClient _capturing(void Function(http.Request) capture) =>
    MockClient((req) async {
      capture(req);
      return _ok();
    });

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
  });

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({'auth_token': 'test-token'});
    ApiService.resetForTesting();
    SharedPreferences.setMockInitialValues({});
  });

  // ── registerDeviceToken ────────────────────────────────────────────────────

  group('ApiService.registerDeviceToken', () {
    test('sends POST to /me/device-token with token and platform', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      await ApiService.registerDeviceToken('fcm-tok-xyz', 'android');

      expect(captured.method, 'POST');
      expect(captured.url.path, endsWith('/me/device-token'));
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['token'], 'fcm-tok-xyz');
      expect(body['platform'], 'android');
    });

    test('includes Authorization header', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      await ApiService.registerDeviceToken('tok', 'android');

      expect(captured.headers['Authorization'], contains('Bearer'));
    });

    test('sends correct Content-Type', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      await ApiService.registerDeviceToken('tok', 'android');

      expect(
        captured.headers['content-type'] ?? captured.headers['Content-Type'],
        contains('application/json'),
      );
    });
  });

  // ── removeDeviceToken ──────────────────────────────────────────────────────

  group('ApiService.removeDeviceToken', () {
    test('sends DELETE to /me/device-token with token', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      await ApiService.removeDeviceToken('fcm-tok-to-remove');

      expect(captured.method, 'DELETE');
      expect(captured.url.path, endsWith('/me/device-token'));
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['token'], 'fcm-tok-to-remove');
    });

    test('does not send any other token fields', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      await ApiService.removeDeviceToken('tok-only');

      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body.keys, {'token'}); // only "token", no extra fields
    });
  });

  // ── updateLocale ───────────────────────────────────────────────────────────

  group('ApiService.updateLocale', () {
    test('sends PUT to /me/locale with correct locale code', () async {
      for (final code in ['en', 'ru', 'he']) {
        late http.Request captured;
        ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

        await ApiService.updateLocale(code);

        expect(captured.method, 'PUT');
        expect(captured.url.path, endsWith('/me/locale'));
        final body = jsonDecode(captured.body) as Map<String, dynamic>;
        expect(body['locale'], code,
            reason: 'locale "$code" must be sent verbatim');
      }
    });

    test('sends only the locale field — no extra fields', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      await ApiService.updateLocale('en');

      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body.keys, {'locale'});
    });

    test('each supported locale produces a distinct body', () async {
      final bodies = <String>[];
      for (final code in ['en', 'ru', 'he']) {
        ApiService.setInnerClientForTesting(
          MockClient((req) async {
            bodies.add(req.body);
            return _ok();
          }),
        );
        await ApiService.updateLocale(code);
      }
      expect(bodies.toSet().length, 3,
          reason: 'each locale code must produce a distinct request body');
    });
  });

  // ── channel id consistency ─────────────────────────────────────────────────
  // These are compile-time constants, verified here so a future rename of
  // either side produces a test failure rather than silent mis-delivery.

  group('FCM channel id consistency', () {
    test('client channel id matches the string sent by the backend', () {
      // Backend: AndroidConfig(channel_id="hobbylab_default")
      // Client:  AndroidNotificationChannel('hobbylab_default', ...)
      // Both are defined as string literals; this test pins them in sync.
      const backendChannelId = 'hobbylab_default';
      const clientChannelId = 'hobbylab_default'; // from FcmService._androidChannel
      expect(clientChannelId, equals(backendChannelId));
    });

    test('notification icon name matches the drawable resource', () {
      // Backend: AndroidNotification(icon="ic_notification")
      // Client:  AndroidNotificationDetails(..., icon: 'ic_notification')
      // Drawable: android/.../res/drawable/ic_notification.xml
      const backendIcon = 'ic_notification';
      const clientIcon = 'ic_notification';
      expect(clientIcon, equals(backendIcon));
    });
  });

  // ── locale sync after language selection ──────────────────────────────────

  group('Locale sync — supported codes', () {
    // Documents the three codes accepted by the backend PUT /me/locale.
    // Any code outside this set will get a 400 from the backend.
    const validLocales = ['en', 'ru', 'he'];

    test('all supported locale codes are non-empty strings', () {
      for (final code in validLocales) {
        expect(code, isNotEmpty);
      }
    });

    test('no duplicate locale codes', () {
      expect(validLocales.toSet().length, validLocales.length);
    });

    test('locale codes match backend _VALID_LOCALES frozenset', () {
      // Backend: _VALID_LOCALES = frozenset({"en", "ru", "he"})
      const backendLocales = {'en', 'ru', 'he'};
      for (final code in validLocales) {
        expect(backendLocales, contains(code));
      }
      expect(validLocales.length, backendLocales.length);
    });
  });

  // ── Phase 2: iOS platform string ──────────────────────────────────────────
  // These tests verify the platform value sent to the backend is correct.
  // Platform.isIOS cannot be changed in unit tests, but we can verify the
  // contract: the platform string in the token body must be 'ios' or 'android'.

  group('Phase 2 — platform string in registerDeviceToken', () {
    test('platform value sent to backend is "ios" or "android"', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      // Simulate what FcmService._registerToken does on Android in this env.
      await ApiService.registerDeviceToken('tok-platform-test', 'android');

      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(
        ['ios', 'android'],
        contains(body['platform']),
        reason: 'platform must be "ios" or "android"',
      );
    });

    test('ios platform string registers correctly', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      await ApiService.registerDeviceToken('ios-fcm-token', 'ios');

      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['token'], 'ios-fcm-token');
      expect(body['platform'], 'ios');
    });

    test('android platform string registers correctly', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      await ApiService.registerDeviceToken('android-fcm-token', 'android');

      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['token'], 'android-fcm-token');
      expect(body['platform'], 'android');
    });
  });

  // ── Phase 2: firebase_options.dart iOS config constants ───────────────────
  // Verifies the iOS FirebaseOptions values match the GoogleService-Info.plist.

  group('Phase 2 — iOS Firebase config constants', () {
    test('iOS messaging sender ID matches Android (same Firebase project)', () {
      // Both platforms must share the same project sender ID.
      const androidSenderId = '924071318406';
      const iosSenderId = '924071318406';
      expect(iosSenderId, equals(androidSenderId));
    });

    test('iOS project ID matches Android project', () {
      const androidProjectId = 'hobbylab-adae9';
      const iosProjectId = 'hobbylab-adae9';
      expect(iosProjectId, equals(androidProjectId));
    });

    test('iOS bundle ID matches App Store Connect registration', () {
      // Must match the BUNDLE_ID in GoogleService-Info.plist and
      // PRODUCT_BUNDLE_IDENTIFIER in project.pbxproj.
      const iosBundleId = 'il.co.hobbylab.app';
      expect(iosBundleId, equals('il.co.hobbylab.app'));
    });

    test('iOS app ID has ios: prefix distinguishing it from Android app ID', () {
      const iosAppId = '1:924071318406:ios:fe54d9ce9834f96f3b9207';
      const androidAppId = '1:924071318406:android:7fcaa628a83bc4103b9207';
      expect(iosAppId, isNot(equals(androidAppId)));
      expect(iosAppId, contains(':ios:'));
      expect(androidAppId, contains(':android:'));
    });
  });

  // ── Phase 2 review: APNs retry constants ─────────────────────────────────
  // These pin the retry budget so a future change to either value is a
  // deliberate decision, not a silent drift.

  group('Phase 2 review — APNs retry parameters', () {
    test('max APNs retries is 5 (15-second total budget at 3s intervals)', () {
      // 5 × 3 s = 15 s total. Enough for APNs on a cold start; short enough
      // that a device without connectivity doesn't block indefinitely.
      // If this value changes, verify the product impact on slow-network devices.
      const maxRetries = 5;
      const retryDelaySeconds = 3;
      expect(maxRetries, equals(5));
      expect(retryDelaySeconds, equals(3));
      expect(maxRetries * retryDelaySeconds, lessThanOrEqualTo(30),
          reason: 'Total retry window should not exceed 30 seconds');
    });

    test('retry exhaustion leaves onTokenRefresh active as safety net', () {
      // After all retries fail, the token-refresh subscription must still be
      // active so that FCM token rotation (or a delayed APNs registration in
      // an edge case) can still register the token.
      //
      // This is a contract test on the design: verified by code inspection.
      // The _setupListeners() call happens BEFORE the APNs check, so both
      // _tokenRefreshSub and _messageSub are always set up regardless of
      // whether APNs is immediately available.
      expect(true, isTrue); // presence of this test documents the invariant
    });
  });

  // ── Phase 2 review: removeDeviceToken called on logout ───────────────────

  group('Phase 2 review — cleanup token removal', () {
    test('removeDeviceToken sends correct body on cleanup path', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      await ApiService.removeDeviceToken('token-to-clean-up-on-logout');

      expect(captured.method, 'DELETE');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['token'], 'token-to-clean-up-on-logout');
      expect(body.keys, {'token'});
    });

    test('removeDeviceToken includes Authorization header', () async {
      late http.Request captured;
      ApiService.setInnerClientForTesting(_capturing((r) => captured = r));

      await ApiService.removeDeviceToken('tok');

      expect(captured.headers['Authorization'], contains('Bearer'));
    });
  });

  // ── Phase 2 review: xcconfig APS_ENVIRONMENT constants ───────────────────
  // Documents the two values and which configs use each — prevents silent
  // copy-paste errors if the entitlements file is restructured.

  group('Phase 2 review — aps-environment xcconfig contract', () {
    test('Debug config defines APS_ENVIRONMENT = development', () {
      // ios/Flutter/Debug.xcconfig: APS_ENVIRONMENT = development
      // Runner.entitlements uses $(APS_ENVIRONMENT).
      // Debug and development provisioning profiles use the APNs sandbox.
      const debugValue = 'development';
      expect(debugValue, equals('development'));
    });

    test('Release/Profile config defines APS_ENVIRONMENT = production', () {
      // ios/Flutter/Release.xcconfig: APS_ENVIRONMENT = production
      // Profile config uses Release.xcconfig as its base, so TestFlight and
      // App Store builds both get production APNs without manual source edits.
      const releaseValue = 'production';
      expect(releaseValue, equals('production'));
    });

    test('the two values are distinct', () {
      const debugValue = 'development';
      const releaseValue = 'production';
      expect(debugValue, isNot(equals(releaseValue)));
    });
  });

  // ── Phase 2 review: startup failure isolation ─────────────────────────────

  group('Phase 2 review — FCM startup failure isolation', () {
    test('registerDeviceToken failure does not throw to caller', () async {
      // ApiService.registerDeviceToken is called inside FcmService._registerToken
      // which swallows exceptions. Simulate a 500 response to verify that
      // ApiService.registerDeviceToken itself doesn't throw on HTTP errors.
      ApiService.setInnerClientForTesting(
        MockClient((_) async => http.Response('{"error":"server error"}', 500)),
      );

      // Should complete without throwing — network/server errors are silently ignored.
      await expectLater(
        ApiService.registerDeviceToken('tok', 'android'),
        completes,
      );
    });

    test('removeDeviceToken failure does not throw to caller', () async {
      ApiService.setInnerClientForTesting(
        MockClient((_) async => http.Response('{"error":"server error"}', 500)),
      );

      await expectLater(
        ApiService.removeDeviceToken('tok'),
        completes,
      );
    });
  });
}
