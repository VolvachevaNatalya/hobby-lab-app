import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_facebook_auth/flutter_facebook_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';
import '../models/app_city.dart';
import '../models/app_class.dart';
import '../models/app_category.dart';
import '../models/app_event.dart';
import '../models/favorite.dart';
import '../models/conversation.dart';
import '../models/chat_message.dart';
import '../models/app_notification.dart';
import '../models/user_profile.dart';
import '../models/organization.dart';
import '../models/org_photo.dart';
import '../models/org_invite.dart';
import '../models/org_member.dart';
import '../models/event_recurrence.dart';

/// Thrown by [ApiService.deleteAccount] when the user is the sole owner of an
/// organisation and must transfer or delete it before the account can be removed.
class SoleOrganizationOwnerException implements Exception {
  const SoleOrganizationOwnerException();
}

String _generateNonce([int length = 32]) {
  const charset = '0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._';
  final random = Random.secure();
  return List.generate(length, (_) => charset[random.nextInt(charset.length)]).join();
}

String _sha256ofString(String input) {
  final bytes = utf8.encode(input);
  final digest = sha256.convert(bytes);
  return digest.toString();
}

const _baseUrl = String.fromEnvironment(
  'API_BASE_URL',
  defaultValue: 'https://hobbylab-api-production-84bd.up.railway.app',
);
const _tokenKey = 'auth_token';
const _refreshTokenKey = 'refresh_token';
const _userIdKey = 'current_user_id';

// Secure storage for auth tokens (uses Android Keystore / iOS Keychain).
// AndroidOptions encryptedSharedPreferences requires API 23+ (the Flutter default).
const _secureStorage = FlutterSecureStorage(
  aOptions: AndroidOptions(encryptedSharedPreferences: true),
);

class ApiService {
  static String? _sessionToken;
  static String? _cachedUserId;
  static bool _handlingUnauthorized = false;
  static Completer<bool>? _refreshCompleter;
  static bool sessionExpiredOnce = false;

  static final authNotifier = ValueNotifier<bool>(true);

  // Authenticated client — used by all API endpoints (intercepts 401 for refresh).
  static http.Client _client = _AuthenticatedClient(_TimeoutClient(http.Client()));

  // Raw client — used by auth-flow endpoints (login, refresh) that
  // must never go through the refresh interceptor.
  static http.Client _rawClient = _TimeoutClient(http.Client());

  @visibleForTesting
  static void setInnerClientForTesting(http.Client innerClient) {
    _client = _AuthenticatedClient(innerClient);
  }

  @visibleForTesting
  static void setRawClientForTesting(http.Client rawClient) {
    _rawClient = rawClient;
  }

  @visibleForTesting
  static void resetForTesting() {
    _sessionToken = null;
    _cachedUserId = null;
    _handlingUnauthorized = false;
    _refreshCompleter = null;
    sessionExpiredOnce = false;
    authNotifier.value = true;
    _client = _AuthenticatedClient(_TimeoutClient(http.Client()));
    _rawClient = _TimeoutClient(http.Client());
  }

  // ── Token ──────────────────────────────────────────────────────────────────

  static Future<String?> getSavedToken() async {
    if (_sessionToken != null) return _sessionToken;
    // Read from secure storage.
    _sessionToken = await _secureStorage.read(key: _tokenKey);
    if (_sessionToken != null) return _sessionToken;
    // One-time migration from SharedPreferences (users upgrading from older builds).
    final prefs = await SharedPreferences.getInstance();
    final legacy = prefs.getString(_tokenKey);
    if (legacy != null) {
      await _secureStorage.write(key: _tokenKey, value: legacy);
      await prefs.remove(_tokenKey);
      final legacyRefresh = prefs.getString(_refreshTokenKey);
      if (legacyRefresh != null) {
        await _secureStorage.write(key: _refreshTokenKey, value: legacyRefresh);
        await prefs.remove(_refreshTokenKey);
      }
      _sessionToken = legacy;
    }
    return _sessionToken;
  }

  static Future<Map<String, String>> _authHeaders() async {
    final token = await getSavedToken();
    return {
      'Authorization': 'Bearer $token',
      'Content-Type': 'application/json',
    };
  }

  // ── Auth ───────────────────────────────────────────────────────────────────

  static Future<void> loginWithGoogle() async {
    final googleSignIn = GoogleSignIn(scopes: ['email', 'profile']);
    final account = await googleSignIn.signIn();
    if (account == null) throw Exception('Google sign-in cancelled');

    final auth = await account.authentication;
    final idToken = auth.idToken;
    if (idToken == null) throw Exception('Failed to get Google ID token');

    final response = await _rawClient.post(
      Uri.parse('$_baseUrl/auth/google-login'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'id_token': idToken}),
    );

    if (response.statusCode == 200 || response.statusCode == 201) {
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final token = data['access_token'] as String;
      _sessionToken = token;
      _handlingUnauthorized = false;
      sessionExpiredOnce = false;
      await _secureStorage.write(key: _tokenKey, value: token);
      final refreshToken = data['refresh_token'] as String?;
      if (refreshToken != null) await _secureStorage.write(key: _refreshTokenKey, value: refreshToken);
      // User ID is fetched lazily on first demand via getCurrentUserId().
      return;
    }
    final detail = _extractDetail(response.body);
    throw Exception(
      'Google login failed (${response.statusCode})${detail != null ? ": $detail" : ""}',
    );
  }

  static Future<String> getFacebookNonce() async {
    final response = await _rawClient.get(
      Uri.parse('$_baseUrl/auth/facebook-nonce'),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as Map<String, dynamic>)['nonce'] as String;
    }
    throw Exception('facebookNonceFailed');
  }

  static Future<void> loginWithFacebook() async {
    final Map<String, dynamic> body;

    if (Platform.isIOS) {
      // iOS: Limited Login — OIDC JWT, no ATT permission required.
      final rawNonce = await getFacebookNonce();
      final result = await FacebookAuth.instance.login(
        permissions: ['email', 'public_profile'],
        loginTracking: LoginTracking.limited,
        nonce: rawNonce,
      );
      if (result.status == LoginStatus.cancelled) {
        throw Exception('Facebook sign-in cancelled');
      }
      if (result.status != LoginStatus.success || result.accessToken == null) {
        throw Exception('Facebook sign-in failed: ${result.message}');
      }
      if (result.accessToken!.type != AccessTokenType.limited) {
        throw Exception('facebookSignInFailed');
      }
      body = {
        'token_type': 'limited',
        'id_token': result.accessToken!.tokenString,
        'nonce': rawNonce,
      };
    } else {
      // Android: Classic Login (OAuth 2.0 access token).
      final result = await FacebookAuth.instance.login(
        permissions: ['email', 'public_profile'],
        loginTracking: LoginTracking.enabled,
      );
      if (result.status == LoginStatus.cancelled) {
        throw Exception('Facebook sign-in cancelled');
      }
      if (result.status != LoginStatus.success || result.accessToken == null) {
        throw Exception('Facebook sign-in failed: ${result.message}');
      }
      body = {'access_token': result.accessToken!.tokenString};
    }

    final response = await _rawClient.post(
      Uri.parse('$_baseUrl/auth/facebook-login'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode(body),
    );

    if (response.statusCode == 200 || response.statusCode == 201) {
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final token = data['access_token'] as String;
      _sessionToken = token;
      _handlingUnauthorized = false;
      sessionExpiredOnce = false;
      await _secureStorage.write(key: _tokenKey, value: token);
      final refreshToken = data['refresh_token'] as String?;
      if (refreshToken != null) await _secureStorage.write(key: _refreshTokenKey, value: refreshToken);
      return;
    }
    final detail = _extractDetail(response.body);
    throw Exception(
      'Facebook login failed (${response.statusCode})${detail != null ? ": $detail" : ""}',
    );
  }

  static Future<void> loginWithApple() async {
    if (!Platform.isIOS) {
      throw Exception('Sign in with Apple is only supported on iOS');
    }

    final rawNonce = _generateNonce();
    final nonce = _sha256ofString(rawNonce);

    final AuthorizationCredentialAppleID credential;
    try {
      credential = await SignInWithApple.getAppleIDCredential(
        scopes: [
          AppleIDAuthorizationScopes.email,
          AppleIDAuthorizationScopes.fullName,
        ],
        nonce: nonce,
      );
    } on SignInWithAppleAuthorizationException catch (e) {
      if (e.code == AuthorizationErrorCode.canceled) {
        throw Exception('Apple sign-in cancelled');
      }
      rethrow;
    }

    final identityToken = credential.identityToken;
    if (identityToken == null)
      throw Exception('Failed to get Apple identity token');

    final response = await _rawClient.post(
      Uri.parse('$_baseUrl/auth/apple-login'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'id_token': identityToken, 'nonce': rawNonce}),
    );

    if (response.statusCode == 200 || response.statusCode == 201) {
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final token = data['access_token'] as String;
      _sessionToken = token;
      _handlingUnauthorized = false;
      sessionExpiredOnce = false;
      await _secureStorage.write(key: _tokenKey, value: token);
      final refreshToken = data['refresh_token'] as String?;
      if (refreshToken != null) await _secureStorage.write(key: _refreshTokenKey, value: refreshToken);
      return;
    }
    final detail = _extractDetail(response.body);
    throw Exception(
      'Apple login failed (${response.statusCode})${detail != null ? ": $detail" : ""}',
    );
  }

  static Future<void> registerDeviceToken(String token, String platform) async {
    final headers = await _authHeaders();
    await _client.post(
      Uri.parse('$_baseUrl/me/device-token'),
      headers: {...headers, 'Content-Type': 'application/json'},
      body: jsonEncode({'token': token, 'platform': platform}),
    );
  }

  static Future<void> removeDeviceToken(String token) async {
    final headers = await _authHeaders();
    await _client.delete(
      Uri.parse('$_baseUrl/me/device-token'),
      headers: {...headers, 'Content-Type': 'application/json'},
      body: jsonEncode({'token': token}),
    );
  }

  static Future<void> updateLocale(String languageCode) async {
    final headers = await _authHeaders();
    await _client.put(
      Uri.parse('$_baseUrl/me/locale'),
      headers: {...headers, 'Content-Type': 'application/json'},
      body: jsonEncode({'locale': languageCode}),
    );
  }

  static Future<void> logout() async {
    _sessionToken = null;
    _cachedUserId = null;
    await _secureStorage.delete(key: _tokenKey);
    await _secureStorage.delete(key: _refreshTokenKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_userIdKey);
    // Also clear any legacy plaintext tokens (defensive cleanup).
    await prefs.remove(_tokenKey);
    await prefs.remove(_refreshTokenKey);
    // Clear notification preference cache so the next user does not briefly
    // see the previous user's settings before the API responds.
    for (final key in const [
      'notif_appointments',
      'notif_chat',
      'notif_activity',
      'notif_offers',
    ]) {
      await prefs.remove(key);
    }
  }

  static Future<void> _onUnauthorized() async {
    if (_handlingUnauthorized) return;
    _handlingUnauthorized = true;
    await logout();
    authNotifier.value = false;
  }

  static void _handleError(http.Response response) {
    if (response.statusCode == 401) _onUnauthorized();
  }

  // Serializes concurrent refresh attempts: only one real HTTP call at a time.
  static Future<bool> _tryRefresh() async {
    if (_refreshCompleter != null) return _refreshCompleter!.future;
    final completer = Completer<bool>();
    _refreshCompleter = completer;
    try {
      final refreshToken = await _secureStorage.read(key: _refreshTokenKey);
      if (refreshToken == null || refreshToken.isEmpty) {
        completer.complete(false);
        return false;
      }
      final response = await _rawClient.post(
        Uri.parse('$_baseUrl/auth/refresh'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'refresh_token': refreshToken}),
      );
      if (response.statusCode == 200 || response.statusCode == 201) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final newAccess = data['access_token'] as String?;
        final newRefresh = data['refresh_token'] as String?;
        if (newAccess == null || newAccess.isEmpty) {
          completer.complete(false);
          return false;
        }
        _sessionToken = newAccess;
        await _secureStorage.write(key: _tokenKey, value: newAccess);
        if (newRefresh != null && newRefresh.isNotEmpty) {
          await _secureStorage.write(key: _refreshTokenKey, value: newRefresh);
        }
        debugPrint('[Auth] Token refreshed successfully');
        completer.complete(true);
        return true;
      }
      debugPrint('[Auth] Refresh failed: ${response.statusCode}');
      completer.complete(false);
      return false;
    } catch (e) {
      debugPrint('[Auth] Refresh error: $e');
      if (!completer.isCompleted) completer.complete(false);
      return false;
    } finally {
      _refreshCompleter = null;
    }
  }

  // ── Upload ─────────────────────────────────────────────────────────────────

  static Future<String> uploadFile(String filePath) async {
    debugPrint('[Upload] uploading file: $filePath');
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('$_baseUrl/upload'),
    );
    request.files.add(await http.MultipartFile.fromPath('file', filePath));
    final streamed = await _client.send(request);
    final response = await http.Response.fromStream(streamed);
    debugPrint(
      '[Upload] status: ${response.statusCode}  body: ${response.body}',
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final url = data['url'] as String?;
      if (url == null || url.isEmpty) {
        throw Exception('Upload succeeded but returned empty URL');
      }
      debugPrint('[Upload] success → $url');
      return url;
    }
    final detail = _extractDetail(response.body);
    throw Exception(
      'Upload failed (${response.statusCode})${detail != null ? ": $detail" : ""}',
    );
  }

  static String? _extractDetail(String body) {
    try {
      final json = jsonDecode(body) as Map<String, dynamic>;
      return json['detail']?.toString();
    } catch (_) {
      return null;
    }
  }

  static Future<String> getCurrentUserId() async {
    if (_cachedUserId != null) {
      debugPrint('[Auth] getCurrentUserId from cache: "$_cachedUserId"');
      return _cachedUserId!;
    }
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_userIdKey);
    if (saved != null && saved.isNotEmpty) {
      _cachedUserId = saved;
      debugPrint('[Auth] getCurrentUserId from prefs: "$saved"');
      return saved;
    }
    debugPrint('[Auth] getCurrentUserId: fetching from /me');
    final profile = await getMe();
    _cachedUserId = profile.id;
    await prefs.setString(_userIdKey, profile.id);
    debugPrint('[Auth] getCurrentUserId from /me: "${profile.id}"');
    return profile.id;
  }

  // ── Classes ────────────────────────────────────────────────────────────────

  static Future<List<AppCity>> getCities({String? q}) async {
    final params = <String, String>{};
    if (q != null && q.isNotEmpty) params['q'] = q;
    final uri = Uri.parse(
      '$_baseUrl/cities/',
    ).replace(queryParameters: params.isEmpty ? null : params);
    final response = await _client.get(uri, headers: await _authHeaders());
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => AppCity.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    return [];
  }

  static Future<List<AppClass>> getClasses({
    int? categoryId,
    int? cityId,
    double? userLat,
    double? userLng,
  }) async {
    final params = <String, String>{};
    if (categoryId != null) params['category_id'] = categoryId.toString();
    if (cityId != null) params['city_id'] = cityId.toString();
    if (userLat != null && userLng != null) {
      params['user_latitude'] = userLat.toString();
      params['user_longitude'] = userLng.toString();
      params['radius_km'] = '25';
    }
    final uri = Uri.parse(
      '$_baseUrl/classes/',
    ).replace(queryParameters: params.isEmpty ? null : params);
    final response = await _client.get(uri, headers: await _authHeaders());
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => AppClass.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    _handleError(response);
    throw Exception('Failed to load classes');
  }

  static Future<List<AppClass>> searchClasses(
    String query, {
    int? categoryId,
    int? cityId,
    double? lat,
    double? lng,
    int? distanceKm,
    double? minPrice,
    double? maxPrice,
    int? dayOfWeek,
    int? minAge,
    int? maxAge,
    int limit = 100,
  }) async {
    final params = <String, String>{};
    if (query.isNotEmpty) params['search'] = query;
    if (categoryId != null) params['category_id'] = categoryId.toString();
    if (cityId != null) params['city_id'] = cityId.toString();
    if (lat != null) params['lat'] = lat.toString();
    if (lng != null) params['lng'] = lng.toString();
    if (distanceKm != null) params['distance_km'] = distanceKm.toString();
    if (minPrice != null) params['min_price'] = minPrice.toString();
    if (maxPrice != null) params['max_price'] = maxPrice.toString();
    if (dayOfWeek != null) params['day_of_week'] = dayOfWeek.toString();
    if (minAge != null) params['min_age'] = minAge.toString();
    if (maxAge != null) params['max_age'] = maxAge.toString();
    params['limit'] = limit.toString();
    final uri = Uri.parse(
      '$_baseUrl/classes/search',
    ).replace(queryParameters: params);
    final response = await _client.get(uri, headers: await _authHeaders());
    if (response.statusCode == 200) {
      final body = jsonDecode(response.body);
      final List<dynamic> items;
      if (body is Map && body.containsKey('items')) {
        items = body['items'] as List<dynamic>;
      } else if (body is List) {
        items = body;
      } else {
        return [];
      }
      return items.map((item) {
        if (item is Map<String, dynamic> && item.containsKey('class')) {
          final classData = item['class'] as Map<String, dynamic>;
          final rating = item['rating'];
          return AppClass.fromJson({
            ...classData,
            if (rating != null) 'average_rating': rating,
          });
        }
        return AppClass.fromJson(item as Map<String, dynamic>);
      }).toList();
    }
    throw Exception('Search failed');
  }

  static Future<Map<String, dynamic>> getClassDetails(String id) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/classes/$id/details'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to load class details');
  }

  // ── Categories ─────────────────────────────────────────────────────────────

  static Future<List<AppCategory>> getCategories() async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/categories/'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => AppCategory.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    throw Exception('Failed to load categories');
  }

  // ── Events ─────────────────────────────────────────────────────────────────

  static Future<List<AppEvent>> getEvents({
    int? cityId,
    int? categoryId,
    double? userLat,
    double? userLng,
  }) async {
    final params = <String, String>{};
    if (cityId != null) params['city_id'] = cityId.toString();
    if (categoryId != null) params['category_id'] = categoryId.toString();
    if (userLat != null && userLng != null) {
      params['user_latitude'] = userLat.toString();
      params['user_longitude'] = userLng.toString();
      params['radius_km'] = '25';
    }
    final uri = Uri.parse(
      '$_baseUrl/events/',
    ).replace(queryParameters: params.isEmpty ? null : params);
    final response = await _client.get(uri, headers: await _authHeaders());
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => AppEvent.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    throw Exception('Failed to load events');
  }

  static Future<List<Organization>> getOrganizations({
    int? cityId,
    double? userLat,
    double? userLng,
    int? categoryId,
  }) async {
    final params = <String, String>{};
    if (cityId != null) params['city_id'] = cityId.toString();
    if (userLat != null && userLng != null) {
      params['user_latitude'] = userLat.toString();
      params['user_longitude'] = userLng.toString();
      params['radius_km'] = '25';
    }
    if (categoryId != null) params['category_id'] = categoryId.toString();
    final uri = Uri.parse(
      '$_baseUrl/organizations/',
    ).replace(queryParameters: params.isEmpty ? null : params);
    final response = await _client.get(uri, headers: await _authHeaders());
    if (response.statusCode == 200) {
      final orgs = (jsonDecode(response.body) as List<dynamic>)
          .map((e) => Organization.fromJson(e as Map<String, dynamic>))
          .toList();
      // Sort: promoted first (top > featured > highlighted), then by rating.
      int promoRank(String? type) => switch (type) {
        'top' => 3,
        'featured' => 2,
        'highlighted' => 1,
        _ => 0,
      };
      orgs.sort((a, b) {
        final pd = promoRank(b.promotionType) - promoRank(a.promotionType);
        if (pd != 0) return pd;
        return b.averageRating.compareTo(a.averageRating);
      });
      return orgs;
    }
    _handleError(response);
    throw Exception('Failed to load organizations');
  }

  // ── Favorites ──────────────────────────────────────────────────────────────

  static Future<List<Favorite>> getFavorites() async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/favorites/'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => Favorite.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    throw Exception('Failed to load favorites');
  }

  static Future<Favorite> addFavorite(String classId) async {
    final entityId = int.tryParse(classId);
    if (entityId == null) throw ArgumentError.value(classId, 'classId', 'must be a numeric ID');
    final headers = await _authHeaders();
    final response = await _client.post(
      Uri.parse('$_baseUrl/favorites/'),
      headers: headers,
      body: jsonEncode({
        'entity_type': 'class',
        'entity_id': entityId,
      }),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return Favorite.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    throw Exception('Failed to add favorite');
  }

  static Future<Favorite> addOrgFavorite(String orgId) async {
    final entityId = int.tryParse(orgId);
    if (entityId == null) throw ArgumentError.value(orgId, 'orgId', 'must be a numeric ID');
    final headers = await _authHeaders();
    final response = await _client.post(
      Uri.parse('$_baseUrl/favorites/'),
      headers: headers,
      body: jsonEncode({
        'entity_type': 'organization',
        'entity_id': entityId,
      }),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return Favorite.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    throw Exception('Failed to add favorite');
  }

  static Future<Favorite> addEventFavorite(String eventId) async {
    final entityId = int.tryParse(eventId);
    if (entityId == null) throw ArgumentError.value(eventId, 'eventId', 'must be a numeric ID');
    final headers = await _authHeaders();
    final response = await _client.post(
      Uri.parse('$_baseUrl/favorites/'),
      headers: headers,
      body: jsonEncode({
        'entity_type': 'event',
        'entity_id': entityId,
      }),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return Favorite.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    throw Exception('Failed to add favorite');
  }

  static Future<void> removeFavorite(String favoriteId) async {
    final response = await _client.delete(
      Uri.parse('$_baseUrl/favorites/$favoriteId'),
      headers: await _authHeaders(),
    );
    if (response.statusCode != 200 && response.statusCode != 204) {
      throw Exception('Failed to remove favorite');
    }
  }

  // ── Conversations ──────────────────────────────────────────────────────────

  static Future<Map<String, dynamic>> createConversation(
    int organizationId,
  ) async {
    final headers = await _authHeaders();
    debugPrint('[API] createConversation → POST /conversations/ body: {organization_id: $organizationId}');
    final response = await _client.post(
      Uri.parse('$_baseUrl/conversations/'),
      headers: headers,
      body: jsonEncode({'organization_id': organizationId}),
    );
    debugPrint('[API] createConversation ← status: ${response.statusCode}');
    if (response.statusCode == 200 || response.statusCode == 201) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to create conversation');
  }

  static Future<List<Conversation>> getConversations() async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/conversations/'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => Conversation.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    _handleError(response);
    throw Exception('Failed to load conversations');
  }

  static Future<void> markConversationRead(String conversationId) async {
    final response = await _client.post(
      Uri.parse('$_baseUrl/conversations/$conversationId/read'),
      headers: await _authHeaders(),
    );
    if (response.statusCode != 200 && response.statusCode != 204) {
      throw Exception('Failed to mark conversation as read');
    }
  }

  // ── Messages ───────────────────────────────────────────────────────────────

  static Future<List<ChatMessage>> getMessages(String conversationId) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/messages/conversation/$conversationId'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => ChatMessage.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    throw Exception('Failed to load messages');
  }

  static Future<ChatMessage> sendMessage(
    String conversationId,
    String content,
  ) async {
    final headers = await _authHeaders();
    final payload = {
      'conversation_id': int.parse(conversationId),
      'message_text': content,
    };
    debugPrint('[API] sendMessage → POST /messages/ body: $payload');
    final response = await _client.post(
      Uri.parse('$_baseUrl/messages/'),
      headers: headers,
      body: jsonEncode(payload),
    );
    debugPrint('[API] sendMessage ← status: ${response.statusCode}');
    if (response.statusCode == 200 || response.statusCode == 201) {
      return ChatMessage.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    throw Exception('Failed to send message');
  }

  // ── Notifications ──────────────────────────────────────────────────────────

  /// Returns {"message_count": N, "alert_count": M}.
  static Future<Map<String, int>> getUnreadCounts() async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/notifications/unread-count'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      return {
        'message_count': (data['message_count'] as int?) ?? 0,
        'alert_count': (data['alert_count'] as int?) ?? 0,
      };
    }
    return {'message_count': 0, 'alert_count': 0};
  }

  static Future<List<AppNotification>> getNotifications() async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/notifications/'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => AppNotification.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    _handleError(response);
    throw Exception('Failed to load notifications');
  }

  static Future<void> markNotificationRead(String id) async {
    final response = await _client.post(
      Uri.parse('$_baseUrl/notifications/$id/read'),
      headers: await _authHeaders(),
    );
    if (response.statusCode != 200 && response.statusCode != 204) {
      throw Exception('Failed to mark notification as read');
    }
  }

  static Future<void> markAllNotificationsRead() async {
    final response = await _client.post(
      Uri.parse('$_baseUrl/notifications/read-all'),
      headers: await _authHeaders(),
    );
    if (response.statusCode != 200 && response.statusCode != 204) {
      throw Exception('Failed to mark all notifications as read');
    }
  }

  // ── Support ────────────────────────────────────────────────────────────────

  static Future<void> submitSupportRequest({
    required String subject,
    required String message,
  }) async {
    final response = await _client.post(
      Uri.parse('$_baseUrl/support/'),
      headers: await _authHeaders(),
      body: jsonEncode({'subject': subject, 'message': message}),
    );
    if (response.statusCode != 200 && response.statusCode != 201) {
      throw Exception('Failed to submit support request');
    }
  }

  // ── User ───────────────────────────────────────────────────────────────────

  static Future<UserProfile> getMe() async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/me'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return UserProfile.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    _handleError(response);
    throw Exception('Failed to load profile');
  }

  static Future<UserProfile> updateMe({
    String? name,
    String? phone,
    String? avatarUrl,
  }) async {
    final headers = await _authHeaders();
    final body = <String, dynamic>{};
    if (name != null) body['name'] = name;
    if (phone != null) body['phone'] = phone;
    if (avatarUrl != null) body['avatar_url'] = avatarUrl;
    final response = await _client.patch(
      Uri.parse('$_baseUrl/me'),
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode == 200) {
      return UserProfile.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    throw Exception('Failed to update profile');
  }

  static Future<void> deleteAccount() async {
    final response = await _client.delete(
      Uri.parse('$_baseUrl/me'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200 || response.statusCode == 204) return;
    if (response.statusCode == 409) throw const SoleOrganizationOwnerException();
    _handleError(response);
    throw Exception('Failed to delete account');
  }

  // ── Organizations ──────────────────────────────────────────────────────────

  static Future<Map<String, dynamic>> getOrganization(String id) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/organizations/$id'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to load organization');
  }

  static Future<List<Map<String, dynamic>>> getMyOrganizations() async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/organizations/my'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    }
    throw Exception('Failed to load organizations');
  }

  /// Probes the invite-codes endpoint to determine admin access.
  /// Returns true (owner/admin), false (member), or null (network/auth error).
  static Future<bool?> checkIsAdminOrOwner(String orgId) async {
    try {
      final response = await _client.get(
        Uri.parse('$_baseUrl/organizations/$orgId/invite-codes'),
        headers: await _authHeaders(),
      );
      if (response.statusCode == 200) return true;
      if (response.statusCode == 403) return false;
      _handleError(response);
      return null;
    } catch (_) {
      return null;
    }
  }

  // ── Organization members ──────────────────────────────────────────────────────

  static Future<List<OrgMember>> getOrgMembers(String orgId) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/organizations/$orgId/members'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => OrgMember.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    _handleError(response);
    throw Exception('Failed to load members');
  }

  static Future<void> updateMemberRole(
    String orgId,
    int userId,
    String role,
  ) async {
    final response = await _client.patch(
      Uri.parse('$_baseUrl/organizations/$orgId/members/$userId/role'),
      headers: await _authHeaders(),
      body: jsonEncode({'role': role}),
    );
    if (response.statusCode == 200) return;
    _handleError(response);
    final detail = _extractDetail(response.body);
    throw Exception(detail ?? 'Failed to update member role');
  }

  static Future<void> removeMember(String orgId, int userId) async {
    final response = await _client.delete(
      Uri.parse('$_baseUrl/organizations/$orgId/members/$userId'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200 || response.statusCode == 204) return;
    _handleError(response);
    final detail = _extractDetail(response.body);
    throw Exception(detail ?? 'Failed to remove member');
  }

  static Future<List<Map<String, dynamic>>> getOrgClasses(String orgId) async {
    final uri = Uri.parse(
      '$_baseUrl/classes/',
    ).replace(queryParameters: {'organization_id': orgId});
    final response = await _client.get(uri, headers: await _authHeaders());
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    }
    throw Exception('Failed to load org classes');
  }

  static Future<List<Map<String, dynamic>>> getOrgEvents(String orgId) async {
    final uri = Uri.parse(
      '$_baseUrl/events/',
    ).replace(queryParameters: {'organization_id': orgId, 'include_past': 'true'});
    final response = await _client.get(uri, headers: await _authHeaders());
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    }
    throw Exception('Failed to load org events');
  }

  static Future<List<Map<String, dynamic>>> getPublicOrgEvents(
    String orgId, {
    bool includePast = false,
  }) async {
    final params = <String, String>{'organization_id': orgId};
    if (includePast) params['include_past'] = 'true';
    final uri = Uri.parse('$_baseUrl/events/').replace(queryParameters: params);
    final response = await _client.get(uri, headers: await _authHeaders());
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    }
    throw Exception('Failed to load org events');
  }

  static Future<List<Map<String, dynamic>>> getSeriesOccurrences(
    int seriesId, {
    int? organizationId,
    bool includePast = false,
  }) async {
    final params = <String, String>{'series_id': seriesId.toString()};
    if (organizationId != null) params['organization_id'] = organizationId.toString();
    if (includePast) params['include_past'] = 'true';
    final uri = Uri.parse('$_baseUrl/events/').replace(queryParameters: params);
    final response = await _client.get(uri, headers: await _authHeaders());
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    }
    throw Exception('Failed to load series occurrences');
  }

  static Future<List<Map<String, dynamic>>> getAllGroups() async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/groups/'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    }
    throw Exception('Failed to load groups');
  }

  static Future<List<Map<String, dynamic>>> getGroupsByClass(
    String classId,
  ) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/groups/class/$classId'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    }
    throw Exception('Failed to load groups');
  }

  static Future<List<Map<String, dynamic>>> getGroupSchedules(
    String groupId,
  ) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/group-schedules/group/$groupId'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    }
    throw Exception('Failed to load schedules');
  }

  // ── Create class / group / schedule ────────────────────────────────────────

  static Future<Map<String, dynamic>> createClass({
    required int organizationId,
    List<int>? categoryIds,
    required String name,
    String? description,
    String? imageUrl,
  }) async {
    final headers = await _authHeaders();
    final body = <String, dynamic>{
      'organization_id': organizationId,
      'name': name,
    };
    if (categoryIds != null && categoryIds.isNotEmpty) {
      body['category_ids'] = categoryIds;
    }
    if (description != null && description.isNotEmpty) {
      body['description'] = description;
    }
    if (imageUrl != null && imageUrl.isNotEmpty) body['image_url'] = imageUrl;
    final response = await _client.post(
      Uri.parse('$_baseUrl/classes/'),
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to create class');
  }

  static Future<Map<String, dynamic>> createGroup({
    required int classId,
    required String name,
    int? ageFrom,
    int? ageTo,
    int? capacity,
  }) async {
    final headers = await _authHeaders();
    final body = <String, dynamic>{'class_id': classId, 'name': name};
    if (ageFrom != null) body['age_from'] = ageFrom;
    if (ageTo != null) body['age_to'] = ageTo;
    if (capacity != null) body['capacity'] = capacity;
    final response = await _client.post(
      Uri.parse('$_baseUrl/groups/'),
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to create group');
  }

  static Future<void> createGroupSchedule({
    required int groupId,
    required int dayOfWeek,
    required String startTime,
    required String endTime,
  }) async {
    final headers = await _authHeaders();
    final body = {
      'group_id': groupId,
      'day_of_week': dayOfWeek,
      'start_time': startTime,
      'end_time': endTime,
    };
    final response = await _client.post(
      Uri.parse('$_baseUrl/group-schedules/'),
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode != 200 && response.statusCode != 201) {
      throw Exception('Failed to create schedule');
    }
  }

  static Future<Map<String, dynamic>> createOrganization({
    required String name,
    String? description,
    String? phone,
    String? email,
    String? website,
    String? address,
    int? cityId,
    List<int>? categoryIds,
    String? instagramUrl,
    String? facebookUrl,
    String? telegramUrl,
    String? youtubeUrl,
    String? tiktokUrl,
    String? whatsappUrl,
  }) async {
    final headers = await _authHeaders();
    final body = <String, dynamic>{'name': name};
    if (categoryIds != null && categoryIds.isNotEmpty)
      body['category_ids'] = categoryIds;
    if (description != null && description.isNotEmpty)
      body['description'] = description;
    if (phone != null && phone.isNotEmpty) body['phone'] = phone;
    if (email != null && email.isNotEmpty) body['email'] = email;
    if (website != null && website.isNotEmpty) body['website'] = website;
    if (address != null && address.isNotEmpty) body['address'] = address;
    if (cityId != null) body['city_id'] = cityId;
    if (instagramUrl != null && instagramUrl.isNotEmpty)
      body['instagram_url'] = instagramUrl;
    if (facebookUrl != null && facebookUrl.isNotEmpty)
      body['facebook_url'] = facebookUrl;
    if (telegramUrl != null && telegramUrl.isNotEmpty)
      body['telegram_url'] = telegramUrl;
    if (youtubeUrl != null && youtubeUrl.isNotEmpty)
      body['youtube_url'] = youtubeUrl;
    if (tiktokUrl != null && tiktokUrl.isNotEmpty)
      body['tiktok_url'] = tiktokUrl;
    if (whatsappUrl != null && whatsappUrl.isNotEmpty)
      body['whatsapp_url'] = whatsappUrl;
    final response = await _client.post(
      Uri.parse('$_baseUrl/organizations/'),
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to create organization');
  }

  static Future<Map<String, dynamic>> updateClass({
    required int classId,
    String? name,
    String? description,
    List<int>? categoryIds,
    String? imageUrl,
  }) async {
    final headers = await _authHeaders();
    final body = <String, dynamic>{};
    if (name != null) body['name'] = name;
    if (description != null) body['description'] = description;
    if (categoryIds != null && categoryIds.isNotEmpty) {
      body['category_ids'] = categoryIds;
    }
    if (imageUrl != null && imageUrl.isNotEmpty) body['image_url'] = imageUrl;
    final response = await _client.put(
      Uri.parse('$_baseUrl/classes/$classId'),
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to update class');
  }

  static Future<void> deleteClass(int classId) async {
    final response = await _client.delete(
      Uri.parse('$_baseUrl/classes/$classId'),
      headers: await _authHeaders(),
    );
    if (response.statusCode != 200 && response.statusCode != 204) {
      throw Exception('Failed to delete class');
    }
  }

  static Future<Map<String, dynamic>> updateEvent(
    int eventId, {
    String? title,
    String? description,
    String? startDatetime,
    String? endDatetime,
    int? categoryId,
    List<int>? categoryIds,
    int? minAge,
    int? maxAge,
    int? capacity,
    String? address,
    int? cityId,
    bool? isNationwide,
    double? price,
    String? priceComment,
    String? imageUrl,
    String? scope,
    RecurrenceInput? recurrence,
    bool removeRecurrence = false,
    bool sendEndDatetime = false,
    List<String>? ageGroups,
    bool sendAgeGroups = false,
  }) async {
    final headers = await _authHeaders();
    final body = <String, dynamic>{};
    if (title != null) body['title'] = title;
    if (description != null) body['description'] = description;
    if (startDatetime != null) body['start_datetime'] = startDatetime;
    if (sendEndDatetime) body['end_datetime'] = endDatetime;
    if (categoryIds != null && categoryIds.isNotEmpty) {
      body['category_ids'] = categoryIds;
    } else if (categoryId != null) {
      body['category_id'] = categoryId;
    }
    if (minAge != null) body['min_age'] = minAge;
    if (maxAge != null) body['max_age'] = maxAge;
    if (sendAgeGroups) body['age_groups'] = ageGroups ?? [];
    if (capacity != null) body['capacity'] = capacity;
    if (address != null) body['address'] = address;
    if (cityId != null) body['city_id'] = cityId;
    if (isNationwide != null) body['is_nationwide'] = isNationwide;
    if (price != null) body['price'] = price;
    if (priceComment != null) body['price_comment'] = priceComment;
    if (imageUrl != null && imageUrl.isNotEmpty) body['image_url'] = imageUrl;
    if (recurrence != null) {
      body['recurrence'] = recurrence.toJson();
    } else if (removeRecurrence) {
      body['recurrence'] = null; // explicit null tells backend to remove recurrence
    }
    final uri = Uri.parse(
      '$_baseUrl/events/$eventId',
    ).replace(queryParameters: scope != null ? {'scope': scope} : null);
    final response = await _client.put(
      uri,
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to update event');
  }

  static Future<void> deleteEvent(int eventId, {String? scope}) async {
    final uri = Uri.parse(
      '$_baseUrl/events/$eventId',
    ).replace(queryParameters: scope != null ? {'scope': scope} : null);
    final response = await _client.delete(uri, headers: await _authHeaders());
    if (response.statusCode != 200 && response.statusCode != 204) {
      throw Exception('Failed to delete event');
    }
  }

  static Future<Map<String, dynamic>> createReview({
    required int organizationId,
    required int rating,
    String? comment,
    List<String>? photoUrls,
  }) async {
    final headers = await _authHeaders();
    final body = <String, dynamic>{
      'organization_id': organizationId,
      'rating': rating,
    };
    if (comment != null && comment.isNotEmpty) body['comment'] = comment;
    if (photoUrls != null && photoUrls.isNotEmpty)
      body['photo_urls'] = photoUrls;
    final response = await _client.post(
      Uri.parse('$_baseUrl/reviews/'),
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    if (response.statusCode == 400) {
      throw Exception('already_reviewed');
    }
    throw Exception('Failed to submit review');
  }

  static Future<AppEvent> getEvent(String id) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/events/$id'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return AppEvent.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    throw Exception('Failed to load event');
  }

  static Future<List<Map<String, dynamic>>> getReviews(
    int organizationId,
  ) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/reviews/organization/$organizationId'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    }
    throw Exception('Failed to load reviews');
  }

  static Future<Map<String, dynamic>> getReviewStats(
    int organizationId,
  ) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/reviews/organization/$organizationId/stats'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to load review stats');
  }

  static Future<Map<String, dynamic>> updateOrganization(
    int id, {
    String? name,
    String? description,
    String? email,
    String? phone,
    String? website,
    String? address,
    int? cityId,
    List<int>? categoryIds,
    String? instagramUrl,
    String? facebookUrl,
    String? telegramUrl,
    String? youtubeUrl,
    String? tiktokUrl,
    String? whatsappUrl,
    String? logoUrl,
    String? bannerUrl,
    bool? trialLessonAvailable,
    double? trialLessonPrice,
    String? trialLessonComment,
  }) async {
    final headers = await _authHeaders();
    final body = <String, dynamic>{};
    if (name != null) body['name'] = name;
    if (categoryIds != null && categoryIds.isNotEmpty)
      body['category_ids'] = categoryIds;
    if (description != null) body['description'] = description;
    if (email != null) body['email'] = email;
    if (phone != null) body['phone'] = phone;
    if (website != null) body['website'] = website;
    if (address != null) body['address'] = address;
    if (cityId != null) body['city_id'] = cityId;
    if (instagramUrl != null) body['instagram_url'] = instagramUrl;
    if (facebookUrl != null) body['facebook_url'] = facebookUrl;
    if (telegramUrl != null) body['telegram_url'] = telegramUrl;
    if (youtubeUrl != null) body['youtube_url'] = youtubeUrl;
    if (tiktokUrl != null) body['tiktok_url'] = tiktokUrl;
    if (whatsappUrl != null) body['whatsapp_url'] = whatsappUrl;
    if (logoUrl != null) body['logo_url'] = logoUrl;
    if (bannerUrl != null) body['banner_url'] = bannerUrl;
    if (trialLessonAvailable != null)
      body['trial_lesson_available'] = trialLessonAvailable;
    if (trialLessonPrice != null) body['trial_lesson_price'] = trialLessonPrice;
    if (trialLessonComment != null)
      body['trial_lesson_comment'] = trialLessonComment;
    final response = await _client.put(
      Uri.parse('$_baseUrl/organizations/$id'),
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to update organization');
  }

  // ── Notification preferences ───────────────────────────────────────────────

  static Future<Map<String, bool>> getNotificationPreferences() async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/me/notification-preferences'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      return {
        'notif_appointments': (data['notif_appointments'] as bool?) ?? true,
        'notif_chat': (data['notif_chat'] as bool?) ?? true,
        'notif_activity': (data['notif_activity'] as bool?) ?? false,
        'notif_offers': (data['notif_offers'] as bool?) ?? true,
      };
    }
    throw Exception('Failed to load notification preferences');
  }

  static Future<void> updateNotificationPreferences(Map<String, bool> prefs) async {
    final response = await _client.put(
      Uri.parse('$_baseUrl/me/notification-preferences'),
      headers: await _authHeaders(),
      body: jsonEncode(prefs),
    );
    if (response.statusCode != 200) {
      throw Exception('Failed to save notification preferences');
    }
  }

  // ── Organization photos ────────────────────────────────────────────────────

  static Future<List<OrgPhoto>> getOrgPhotos(String orgId) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/organizations/$orgId/photos'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => OrgPhoto.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    throw Exception('Failed to load photos');
  }

  static Future<OrgPhoto> addOrgPhoto(String orgId, String photoUrl) async {
    final headers = await _authHeaders();
    final response = await _client.post(
      Uri.parse('$_baseUrl/organizations/$orgId/photos'),
      headers: headers,
      body: jsonEncode({'photo_url': photoUrl}),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return OrgPhoto.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    throw Exception('Failed to add photo');
  }

  static Future<void> deleteOrgPhoto(String orgId, String photoId) async {
    final response = await _client.delete(
      Uri.parse('$_baseUrl/organizations/$orgId/photos/$photoId'),
      headers: await _authHeaders(),
    );
    if (response.statusCode != 200 && response.statusCode != 204) {
      throw Exception('Failed to delete photo');
    }
  }

  static Future<void> deleteOrganization(String orgId) async {
    final response = await _client.delete(
      Uri.parse('$_baseUrl/organizations/$orgId'),
      headers: await _authHeaders(),
    );
    if (response.statusCode != 200 && response.statusCode != 204) {
      throw Exception('Failed to delete organization');
    }
  }

  // ── Organization invites ──────────────────────────────────────────────────────

  static Future<InviteCodeResolveResult> resolveInviteCode(String code) async {
    final uri = Uri.parse(
      '$_baseUrl/invite-codes/resolve',
    ).replace(queryParameters: {'code': code});
    final response = await _client.get(uri, headers: await _authHeaders());
    if (response.statusCode == 200) {
      return InviteCodeResolveResult.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    _handleError(response);
    final detail = _extractDetail(response.body);
    throw Exception(detail ?? 'Invalid invite code');
  }

  static Future<List<OrgInviteCode>> getInviteCodes(String orgId) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/organizations/$orgId/invite-codes'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => OrgInviteCode.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    _handleError(response);
    throw Exception('Failed to load invite codes');
  }

  static Future<OrgInviteCode> createInviteCode(
    String orgId, {
    String defaultRole = 'member',
    bool requiresApproval = true,
    DateTime? expiresAt,
  }) async {
    final headers = await _authHeaders();
    final body = <String, dynamic>{
      'default_role': defaultRole,
      'requires_approval': requiresApproval,
    };
    if (expiresAt != null)
      body['expires_at'] = expiresAt.toUtc().toIso8601String();
    final response = await _client.post(
      Uri.parse('$_baseUrl/organizations/$orgId/invite-codes'),
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return OrgInviteCode.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    _handleError(response);
    throw Exception('Failed to create invite code');
  }

  static Future<OrgInviteCode> deactivateInviteCode(
    String orgId,
    int codeId,
  ) async {
    final response = await _client.patch(
      Uri.parse(
        '$_baseUrl/organizations/$orgId/invite-codes/$codeId/deactivate',
      ),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return OrgInviteCode.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    _handleError(response);
    throw Exception('Failed to deactivate invite code');
  }

  static Future<JoinResult> submitJoinRequest(String orgId, String code) async {
    final headers = await _authHeaders();
    final response = await _client.post(
      Uri.parse('$_baseUrl/organizations/$orgId/join-requests'),
      headers: headers,
      body: jsonEncode({'code': code}),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return JoinResult.fromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
    }
    _handleError(response);
    final detail = _extractDetail(response.body);
    throw Exception(detail ?? 'Failed to submit join request');
  }

  static Future<List<OrgJoinRequest>> getJoinRequests(String orgId) async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/organizations/$orgId/join-requests'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => OrgJoinRequest.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    _handleError(response);
    throw Exception('Failed to load join requests');
  }

  static Future<void> approveJoinRequest(String orgId, int requestId) async {
    final response = await _client.post(
      Uri.parse(
        '$_baseUrl/organizations/$orgId/join-requests/$requestId/approve',
      ),
      headers: await _authHeaders(),
    );
    if (response.statusCode != 200 && response.statusCode != 204) {
      _handleError(response);
      throw Exception('Failed to approve join request');
    }
  }

  static Future<void> rejectJoinRequest(String orgId, int requestId) async {
    final response = await _client.post(
      Uri.parse(
        '$_baseUrl/organizations/$orgId/join-requests/$requestId/reject',
      ),
      headers: await _authHeaders(),
    );
    if (response.statusCode != 200 && response.statusCode != 204) {
      _handleError(response);
      throw Exception('Failed to reject join request');
    }
  }

  // ── Auth providers ──────────────────────────────────────────────────────────

  static Future<List<Map<String, dynamic>>> getAuthProviders() async {
    final response = await _client.get(
      Uri.parse('$_baseUrl/me/auth-providers/'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200) {
      return (jsonDecode(response.body) as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    }
    _handleError(response);
    throw Exception('Failed to load auth providers');
  }

  static Future<void> linkGoogleProvider() async {
    final googleSignIn = GoogleSignIn(scopes: ['email', 'profile']);
    final account = await googleSignIn.signIn();
    if (account == null) throw Exception('Google sign-in cancelled');

    final auth = await account.authentication;
    final idToken = auth.idToken;
    if (idToken == null) throw Exception('Failed to get Google ID token');

    final response = await _client.post(
      Uri.parse('$_baseUrl/me/auth-providers/google'),
      headers: await _authHeaders(),
      body: jsonEncode({'id_token': idToken}),
    );
    if (response.statusCode == 200 || response.statusCode == 201) return;
    final detail = _extractDetail(response.body);
    throw Exception(
      'Failed to link Google (${response.statusCode})${detail != null ? ": $detail" : ""}',
    );
  }

  static Future<void> linkFacebookProvider() async {
    final Map<String, dynamic> body;

    if (Platform.isIOS) {
      // iOS: Limited Login — OIDC JWT, no ATT permission required.
      final rawNonce = await getFacebookNonce();
      final result = await FacebookAuth.instance.login(
        permissions: ['email', 'public_profile'],
        loginTracking: LoginTracking.limited,
        nonce: rawNonce,
      );
      if (result.status == LoginStatus.cancelled) {
        throw Exception('Facebook sign-in cancelled');
      }
      if (result.status != LoginStatus.success || result.accessToken == null) {
        throw Exception('Facebook sign-in failed: ${result.message}');
      }
      if (result.accessToken!.type != AccessTokenType.limited) {
        throw Exception('facebookSignInFailed');
      }
      body = {
        'token_type': 'limited',
        'id_token': result.accessToken!.tokenString,
        'nonce': rawNonce,
      };
    } else {
      // Android: Classic Login (OAuth 2.0 access token).
      final result = await FacebookAuth.instance.login(
        permissions: ['email', 'public_profile'],
        loginTracking: LoginTracking.enabled,
      );
      if (result.status == LoginStatus.cancelled) {
        throw Exception('Facebook sign-in cancelled');
      }
      if (result.status != LoginStatus.success || result.accessToken == null) {
        throw Exception('Facebook sign-in failed: ${result.message}');
      }
      body = {'access_token': result.accessToken!.tokenString};
    }

    final response = await _client.post(
      Uri.parse('$_baseUrl/me/auth-providers/facebook'),
      headers: await _authHeaders(),
      body: jsonEncode(body),
    );
    if (response.statusCode == 200 || response.statusCode == 201) return;
    final detail = _extractDetail(response.body);
    throw Exception(
      'Failed to link Facebook (${response.statusCode})${detail != null ? ": $detail" : ""}',
    );
  }

  static Future<void> linkAppleProvider() async {
    if (!Platform.isIOS) {
      throw Exception('Sign in with Apple is only supported on iOS');
    }

    final rawNonce = _generateNonce();
    final nonce = _sha256ofString(rawNonce);

    final AuthorizationCredentialAppleID credential;
    try {
      credential = await SignInWithApple.getAppleIDCredential(
        scopes: [
          AppleIDAuthorizationScopes.email,
          AppleIDAuthorizationScopes.fullName,
        ],
        nonce: nonce,
      );
    } on SignInWithAppleAuthorizationException catch (e) {
      if (e.code == AuthorizationErrorCode.canceled) {
        throw Exception('Apple sign-in cancelled');
      }
      rethrow;
    }

    final identityToken = credential.identityToken;
    if (identityToken == null) throw Exception('Failed to get Apple identity token');

    final response = await _client.post(
      Uri.parse('$_baseUrl/me/auth-providers/apple'),
      headers: await _authHeaders(),
      body: jsonEncode({'id_token': identityToken, 'nonce': rawNonce}),
    );
    if (response.statusCode == 200 || response.statusCode == 201) return;
    final detail = _extractDetail(response.body);
    throw Exception(
      'Failed to link Apple (${response.statusCode})${detail != null ? ": $detail" : ""}',
    );
  }

  static Future<void> unlinkAuthProvider(int providerId) async {
    final response = await _client.delete(
      Uri.parse('$_baseUrl/me/auth-providers/$providerId'),
      headers: await _authHeaders(),
    );
    if (response.statusCode == 200 || response.statusCode == 204) return;
    _handleError(response);
    final detail = _extractDetail(response.body);
    throw Exception(
      detail ?? 'Failed to unlink provider (${response.statusCode})',
    );
  }

  static Future<Map<String, dynamic>> createEvent({
    required int organizationId,
    required String title,
    required String startDatetime,
    String? endDatetime,
    int? categoryId,
    List<int>? categoryIds,
    String? description,
    int? minAge,
    int? maxAge,
    int? capacity,
    String? address,
    int? cityId,
    bool isNationwide = false,
    double? price,
    String? priceComment,
    String? imageUrl,
    RecurrenceInput? recurrence,
    List<String>? ageGroups,
  }) async {
    final headers = await _authHeaders();
    final body = <String, dynamic>{
      'organization_id': organizationId,
      'title': title,
      'start_datetime': startDatetime,
      'is_nationwide': isNationwide,
    };
    if (categoryIds != null && categoryIds.isNotEmpty) {
      body['category_ids'] = categoryIds;
    } else if (categoryId != null) {
      body['category_id'] = categoryId;
    }
    if (description != null && description.isNotEmpty)
      body['description'] = description;
    if (minAge != null && minAge > 0) body['min_age'] = minAge;
    if (maxAge != null && maxAge < 99) body['max_age'] = maxAge;
    if (ageGroups != null && ageGroups.isNotEmpty) body['age_groups'] = ageGroups;
    if (capacity != null) body['capacity'] = capacity;
    if (address != null && address.isNotEmpty) body['address'] = address;
    if (cityId != null) body['city_id'] = cityId;
    if (price != null) body['price'] = price;
    if (priceComment != null && priceComment.isNotEmpty)
      body['price_comment'] = priceComment;
    if (imageUrl != null && imageUrl.isNotEmpty) body['image_url'] = imageUrl;
    if (endDatetime != null) body['end_datetime'] = endDatetime;
    if (recurrence != null) body['recurrence'] = recurrence.toJson();
    final response = await _client.post(
      Uri.parse('$_baseUrl/events/'),
      headers: headers,
      body: jsonEncode(body),
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw Exception('Failed to create event');
  }
}

class _TimeoutClient extends http.BaseClient {
  final http.Client _inner;
  _TimeoutClient(this._inner);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request).timeout(const Duration(seconds: 30));

  @override
  void close() => _inner.close();
}

class _AuthenticatedClient extends http.BaseClient {
  final http.Client _inner;

  _AuthenticatedClient(this._inner);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // Inject the latest access token into the request.
    final token = await ApiService.getSavedToken();
    if (token != null) {
      request.headers['Authorization'] = 'Bearer $token';
    }

    final streamed = await _inner.send(request);
    final response = await http.Response.fromStream(streamed);

    if (response.statusCode != 401) return _toStreamed(response);

    // Attempt a silent token refresh (concurrent callers share one refresh).
    final refreshed = await ApiService._tryRefresh();
    if (!refreshed) {
      ApiService.sessionExpiredOnce = true;
      await ApiService._onUnauthorized();
      return _toStreamed(response);
    }

    // Retry the original request once with the new token.
    if (request is http.Request) {
      final retry = http.Request(request.method, request.url);
      retry.headers.addAll(request.headers);
      if (ApiService._sessionToken != null) {
        retry.headers['Authorization'] = 'Bearer ${ApiService._sessionToken}';
      }
      retry.bodyBytes = request.bodyBytes;
      return _inner.send(retry);
    }

    // Non-retryable request type (e.g. MultipartRequest): return the 401.
    return _toStreamed(response);
  }

  static http.StreamedResponse _toStreamed(http.Response r) =>
      http.StreamedResponse(
        Stream.value(r.bodyBytes),
        r.statusCode,
        headers: r.headers,
        contentLength: r.contentLength,
        reasonPhrase: r.reasonPhrase,
      );
}
