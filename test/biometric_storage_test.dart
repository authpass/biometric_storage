// Deliberately the public barrel rather than `src/`: it re-exports the Windows
// implementation on every `dart.library.io` platform, so importing it here is
// what makes `flutter test` on macOS or Linux compile the win32 bindings. A
// breaking change in package:win32 shows up as a failing test run rather than
// as a broken iOS build in somebody else's app.
import 'dart:io' show Platform;

import 'package:biometric_storage/biometric_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const channel = MethodChannel('biometric_storage');

  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall methodCall) async {
          if (methodCall.method == 'canAuthenticate') {
            return 'ErrorUnknown';
          }
          throw PlatformException(code: 'NotImplemented');
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('canAuthenticate', () async {
    final result = await BiometricStorage().canAuthenticate();
    expect(result, CanAuthenticateResponse.unsupported);
  });

  test('the windows implementation is part of the compiled library', () {
    expect(Win32BiometricStoragePlugin, isNotNull);
  });

  group('AlreadyInitialized translation', () {
    /// Replaces the default handler with one that fails `init` the way the
    /// method-channel platforms do. This is the only coverage of the clause in
    /// `getStorage` that turns their `PlatformException` into the package's own
    /// type — the path every platform except Windows and web takes.
    void mockInitFailure(PlatformException e) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (methodCall) async {
            if (methodCall.method == 'init') {
              throw e;
            }
            throw PlatformException(code: 'NotImplemented');
          });
    }

    test('becomes a BiometricStorageException carrying the code', () async {
      mockInitFailure(
        PlatformException(
          code: 'AlreadyInitialized',
          message: "A storage file with the name 'x' was already initialized.",
        ),
      );

      await expectLater(
        BiometricStorage().getStorage('x', forceInit: true),
        throwsA(
          isA<BiometricStorageException>()
              .having(
                (e) => e.code,
                'code',
                BiometricStorageExceptionCode.alreadyInitialized,
              )
              .having((e) => e.message, 'message', contains('already')),
        ),
      );
    });

    test('any other platform error is passed through untranslated', () async {
      // The clause must be narrow: a storage failure from the native side is
      // still a PlatformException, which is the boundary the changelog names.
      mockInitFailure(
        PlatformException(code: 'SecurityError', message: 'keychain said no'),
      );

      await expectLater(
        BiometricStorage().getStorage('x'),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'SecurityError',
          ),
        ),
      );
    });

    test('the original stack trace survives the translation', () async {
      // Regression guard for the Error.throwWithStackTrace introduced alongside
      // this: a plain `throw` would restart the trace inside getStorage.
      mockInitFailure(PlatformException(code: 'AlreadyInitialized'));

      try {
        await BiometricStorage().getStorage('x', forceInit: true);
        fail('expected a BiometricStorageException');
      } on BiometricStorageException catch (_, stackTrace) {
        // Not `contains('biometric_storage')` — that passes either way, since a
        // plain `throw` also originates in this package. The channel frames are
        // what only a preserved trace has; a restarted one begins at
        // getStorage.
        // The file name rather than the private method: it has been stable far
        // longer, and is equally discriminating — a restarted trace carries no
        // platform-channel frames at all, since that await already completed.
        expect(
          stackTrace.toString(),
          contains('platform_channel.dart'),
          reason: 'the trace should still start at the failing channel call',
        );
      }
    });
  });

  group(
    'dispose',
    () {
      /// Records what reaches the native side, and replies with [reply].
      List<MethodCall> mockDispose(Object? reply) {
        final calls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (methodCall) async {
              calls.add(methodCall);
              if (methodCall.method == 'init') {
                return true;
              }
              if (methodCall.method == 'dispose') {
                return reply;
              }
              throw PlatformException(code: 'NotImplemented');
            });
        return calls;
      }

      test(
        'reaches the platform as a dispose call carrying the name',
        () async {
          final calls = mockDispose(true);

          final file = await BiometricStorage().getStorage('x');
          expect(await file.dispose(), isTrue);

          final dispose = calls.singleWhere((c) => c.method == 'dispose');
          expect((dispose.arguments as Map)['name'], 'x');
        },
      );

      // Deliberately no test that a null channel reply is reported as
      // `false`. It would be vacuous: no deployable combination replies null —
      // the handlers that predate 6.0.0-dev.9 answer true, or throw, or are
      // missing entirely, which surfaces as MissingPluginException — and the
      // `?? false` such a test would claim to guard is already enforced by the
      // compiler, since invokeMethod<bool> is typed Future<bool?> and the
      // method returns Future<bool>.
    },
    skip: Platform.isWindows
        ? 'MethodChannelBiometricStorage is unreachable on Windows: the plugin '
              'registrant installs Win32BiometricStoragePlugin, and the channel '
              'implementation of dispose asks _promptInfoForCurrentPlatform for '
              'a prompt it has no case for. biometric_storage_win32_test.dart '
              'covers dispose on this host.'
        : null,
  );

  group('BiometricStorageException', () {
    test('defaults to unknown, so the positional constructor still works', () {
      final e = BiometricStorageException('boom');
      expect(e.code, BiometricStorageExceptionCode.unknown);
      expect(e.message, 'boom');
    });

    test('carries the code it was given, and shows it', () {
      final e = BiometricStorageException(
        'boom',
        code: BiometricStorageExceptionCode.storageFailure,
      );
      expect(e.code, BiometricStorageExceptionCode.storageFailure);
      // Both halves: dropping either from toString() should fail this.
      expect(e.toString(), contains('storageFailure'));
      expect(e.toString(), contains('boom'));
    });
  });

  group('AuthError translation', () {
    /// A handler that lets `init` succeed and fails `read` with [code], the way
    /// the native platforms report an authentication error. `_transformErrors`
    /// turns an `AuthError:`-prefixed code into an [AuthException]; the mapping
    /// it looks the suffix up in is the only thing standing between a native
    /// code and [AuthExceptionCode.unknown], and a mismatch there is silent —
    /// hence a case per code rather than one for the mechanism.
    Future<BiometricStorageFile> storageFailingReadWith(String code) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (methodCall) async {
            if (methodCall.method == 'init') {
              return true;
            }
            if (methodCall.method == 'read') {
              throw PlatformException(code: code, message: 'nope');
            }
            throw PlatformException(code: 'NotImplemented');
          });
      return BiometricStorage().getStorage('x');
    }

    Future<void> expectReadCode(
      String nativeCode,
      AuthExceptionCode expected,
    ) async {
      final storage = await storageFailingReadWith(nativeCode);
      await expectLater(
        storage.read(),
        throwsA(isA<AuthException>().having((e) => e.code, 'code', expected)),
      );
    }

    test('Lockout becomes lockout', () async {
      await expectReadCode('AuthError:Lockout', AuthExceptionCode.lockout);
    });

    test('LockoutPermanent becomes lockoutPermanent', () async {
      await expectReadCode(
        'AuthError:LockoutPermanent',
        AuthExceptionCode.lockoutPermanent,
      );
    });

    test('KeyInvalidated becomes keyInvalidated', () async {
      await expectReadCode(
        'AuthError:KeyInvalidated',
        AuthExceptionCode.keyInvalidated,
      );
    });

    test('AuthFailed becomes authFailed', () async {
      await expectReadCode(
        'AuthError:AuthFailed',
        AuthExceptionCode.authFailed,
      );
    });

    test('an AuthError this version does not know becomes unknown', () async {
      // The fallback that makes every case above load-bearing: a native code
      // the mapping has no key for degrades quietly instead of failing, so a
      // typo on either side of the boundary looks exactly like a platform
      // condition nobody has classified yet.
      await expectReadCode(
        'AuthError:SomethingAddedLater',
        AuthExceptionCode.unknown,
      );
    });

    test('a non-AuthError platform failure is left alone', () async {
      // The prefix is the whole trigger: a keychain or credential-store
      // failure has to stay a PlatformException, which is the boundary
      // 6.0.0-dev.4 documented.
      final storage = await storageFailingReadWith('SecurityError');
      await expectLater(
        storage.read(),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'SecurityError',
          ),
        ),
      );
    });
    // Not on a Windows host. These drive MethodChannelBiometricStorage, whose
    // read/write/delete build their arguments through
    // `_promptInfoForCurrentPlatform` — and that throws
    // `StateError('Unsupported Platform windows')` by design, because Windows
    // has no method channel implementation: the registrant installs
    // Win32BiometricStoragePlugin instead, so this class is unreachable there.
    // A `flutter test` binary has no registrant, which is the only reason the
    // calls get that far at all. Skipping loses no coverage of the translation
    // itself, which is host-independent Dart asserted on every other job; what
    // the Windows job is here for is the win32 bindings, and
    // `biometric_storage_win32_test.dart` exercises those against the real
    // credential store.
    //
    // `getStorage` alone stays portable, which is why the AlreadyInitialized
    // group above needs no such guard.
  }, skip: Platform.isWindows ? 'no method channel on windows' : false);

  group('AndroidStrongBoxUnavailable translation', () {
    test('becomes a BiometricStorageException carrying the code', () async {
      // Raised by the write that would create a key under
      // AndroidStrongBoxPolicy.required. It is not an authentication outcome,
      // so it must not arrive as an AuthException, nor stay a bare
      // PlatformException a caller would have to match by string.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (methodCall) async {
            if (methodCall.method == 'init') {
              return true;
            }
            if (methodCall.method == 'write') {
              throw PlatformException(
                code: 'AndroidStrongBoxUnavailable',
                message: 'no StrongBox',
              );
            }
            throw PlatformException(code: 'NotImplemented');
          });
      final storage = await BiometricStorage().getStorage('x');
      await expectLater(
        storage.write('secret'),
        throwsA(
          isA<BiometricStorageException>()
              .having(
                (e) => e.code,
                'code',
                BiometricStorageExceptionCode.androidStrongBoxUnavailable,
              )
              .having((e) => e.message, 'message', 'no StrongBox'),
        ),
      );
    });
    // Not on a Windows host, for the reason given on the AuthError group.
  }, skip: Platform.isWindows ? 'no method channel on windows' : false);

  group('androidKeySecurityLevel', () {
    test('answers null off Android without asking the platform', () async {
      final asked = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (methodCall) async {
            asked.add(methodCall.method);
            if (methodCall.method == 'init') {
              return true;
            }
            throw PlatformException(code: 'NotImplemented');
          });
      final storage = await BiometricStorage().getStorage('x');
      expect(await storage.androidKeySecurityLevel(), isNull);
      expect(asked, ['init']);
    });

    test('a disposed file refuses it', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (methodCall) async {
            if (methodCall.method == 'init' || methodCall.method == 'dispose') {
              return true;
            }
            throw PlatformException(code: 'NotImplemented');
          });
      final storage = await BiometricStorage().getStorage('x');
      await storage.dispose();
      expect(storage.androidKeySecurityLevel, throwsStateError);
    });
  }, skip: Platform.isWindows ? 'no method channel on windows' : false);

  group('StorageFileInitOptions', () {
    test('asks for StrongBox where available by default', () {
      expect(
        StorageFileInitOptions().toJson()['androidStrongBoxPolicy'],
        'preferred',
      );
    });

    test('sends each StrongBox policy under the name Android parses', () {
      // StrongBoxPolicy.fromArgument on the Kotlin side refuses any other
      // value, so a rename here fails every getStorage on Android.
      expect(
        {
          for (final policy in AndroidStrongBoxPolicy.values) ...{
            policy: StorageFileInitOptions(
              androidStrongBoxPolicy: policy,
            ).toJson()['androidStrongBoxPolicy'],
          },
        },
        {
          AndroidStrongBoxPolicy.never: 'never',
          AndroidStrongBoxPolicy.preferred: 'preferred',
          AndroidStrongBoxPolicy.required: 'required',
        },
      );
    });

    test('omits the keychain access group by default', () {
      expect(
        StorageFileInitOptions().toJson()['darwinKeychainAccessGroup'],
        isNull,
      );
    });

    test('passes the keychain access group to the platform', () {
      final options = StorageFileInitOptions(
        darwinKeychainAccessGroup: 'ABCDE12345.com.example.app',
      );
      expect(
        options.toJson()['darwinKeychainAccessGroup'],
        'ABCDE12345.com.example.app',
      );
    });
  });
}
