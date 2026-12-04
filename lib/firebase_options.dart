import 'package:firebase_core/firebase_core.dart' show FirebaseOptions;
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;

class DefaultFirebaseOptions {
  static FirebaseOptions get currentPlatform {
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return android;
      case TargetPlatform.iOS:
        return ios;
      default:
        throw UnsupportedError(
          'DefaultFirebaseOptions are not supported for this platform yet.',
        );
    }
  }

  static const FirebaseOptions android = FirebaseOptions(
    apiKey: 'AIzaSyDzDvKDl0yPOaghRIWEBq7Lab0ZNR2KoUU',
    appId: '1:924071318406:android:7fcaa628a83bc4103b9207',
    messagingSenderId: '924071318406',
    projectId: 'hobbylab-adae9',
    storageBucket: 'hobbylab-adae9.firebasestorage.app',
  );

  static const FirebaseOptions ios = FirebaseOptions(
    apiKey: 'AIzaSyB1zt4pSxHqdKUVsu4YEOIkwjWYRy4oIvw',
    appId: '1:924071318406:ios:fe54d9ce9834f96f3b9207',
    messagingSenderId: '924071318406',
    projectId: 'hobbylab-adae9',
    storageBucket: 'hobbylab-adae9.firebasestorage.app',
    iosClientId: '924071318406-s0ckan3tpp89meuj4h2phoj9oitro9r9.apps.googleusercontent.com',
    iosBundleId: 'il.co.hobbylab.app',
  );
}
