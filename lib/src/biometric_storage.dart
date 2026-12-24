import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

// Not `dart:io` directly: importing it here unconditionally is what made the
// whole package report as WebAssembly-incompatible, since this library is
// reachable from the web implementation. The io branch still uses `dart:io`.
import 'platform_os_io.dart'
    if (dart.library.js_interop) 'platform_os_web.dart';

final _logger = Logger('biometric_storage');

/// Reason for not supporting authentication.
/// **As long as this is NOT [unsupported] you can still use the secure
/// storage without biometric storage** (By setting
/// [StorageFileInitOptions.authenticationRequired] to `false`).
enum CanAuthenticateResponse {
  success,
  errorHwUnavailable,
  errorNoBiometricEnrolled,
  errorNoHardware,

  /// Passcode is not set (iOS/MacOS) or no user credentials (on macos).
  errorPasscodeNotSet,

  /// Used on android if the status is unknown.
  /// https://developer.android.com/reference/androidx/biometric/BiometricManager#BIOMETRIC_STATUS_UNKNOWN
  statusUnknown,

  /// Plugin does not support platform. This should no longer be the case.
  unsupported,
}

const _canAuthenticateMapping = {
  'Success': CanAuthenticateResponse.success,
  'ErrorHwUnavailable': CanAuthenticateResponse.errorHwUnavailable,
  'ErrorNoBiometricEnrolled': CanAuthenticateResponse.errorNoBiometricEnrolled,
  'ErrorNoHardware': CanAuthenticateResponse.errorNoHardware,
  'ErrorPasscodeNotSet': CanAuthenticateResponse.errorPasscodeNotSet,
  'ErrorUnknown': CanAuthenticateResponse.unsupported,
  'ErrorStatusUnknown': CanAuthenticateResponse.statusUnknown,
};

/// Why an [AuthException] was raised.
///
/// New members may be added in a minor release, so a `switch` over this should
/// carry a `default` rather than being exhaustive. Several platform conditions
/// still arrive as [unknown] — Android reports every `BiometricPrompt` error
/// beyond cancel, timeout and the two lockouts that way — and narrowing them is
/// only a minor-version change while this contract holds.
enum AuthExceptionCode {
  /// User taps the cancel/negative button or presses `back`.
  userCanceled,

  /// Authentication prompt is canceled due to another reason
  /// (like when biometric sensor becamse unavailable like when
  /// user switches between apps, logsout, etc).
  canceled,
  unknown,
  timeout,
  linuxAppArmorDenied,

  /// Too many failed attempts, and biometry is locked until it recovers on
  /// its own. Retrying shortly is the correct response; nothing is lost.
  ///
  /// Android only, from `BiometricPrompt.ERROR_LOCKOUT`. iOS and macOS never
  /// report this value — see [lockoutPermanent].
  lockout,

  /// Locked out until the user enters their device credential (PIN, pattern
  /// or password on Android, the passcode on iOS and macOS). Waiting does not
  /// clear it. Nothing is lost: the data is readable again once the user has
  /// entered their credential.
  ///
  /// On Android this follows continued failures after [lockout]. iOS and macOS
  /// have no separate temporary state — `LAError.biometryLockout` always wants
  /// the passcode — so they report this value for every biometric lockout, and
  /// only for a store with `darwinBiometricOnly: true`. Without that flag the
  /// item's access control is `.userPresence`, which falls back to the passcode
  /// by itself, so a biometric lockout is not an error the caller ever sees.
  lockoutPermanent,

  /// The key backing this storage was destroyed because the device's enrolled
  /// biometrics changed since it was created — a fingerprint or face added or
  /// removed. **The stored value is gone**, and the plugin has already removed
  /// the unreadable remains, so the next write starts clean.
  ///
  /// Android only, and certain when reported: `KeyPermanentlyInvalidatedException`
  /// is a documented, unambiguous signal from the Keystore. It reaches a caller
  /// from `read()`; `write()` recovers from it silently, since the value it is
  /// about to store replaces the one that was lost anyway.
  ///
  /// It is certain only for a store that authenticates per use — one left with
  /// `androidAuthenticationValidityDuration` unset. A store with a validity
  /// duration holds a key bound to the device credential as well, which an
  /// enrollment change does not invalidate, so the condition is not expected
  /// there; were the Keystore to raise it anyway, it would arrive as a
  /// `PlatformException` rather than as this code.
  ///
  /// iOS and macOS have no equivalent signal and never report this value. The
  /// Keychain collapses an item whose access control can no longer be satisfied
  /// into the same `errSecAuthFailed` it uses for an ordinary failed attempt,
  /// which arrives as [authFailed].
  keyInvalidated,

  /// Authentication failed, and the platform did not say why. The value is
  /// most likely still there and readable after a successful authentication,
  /// so **do not delete the store in response to this**.
  ///
  /// iOS and macOS only, from the Keychain's `errSecAuthFailed` once
  /// [lockoutPermanent] has been ruled out. That one status covers every
  /// outcome Apple does not distinguish, and the observed causes are a mix of
  /// the harmless and the terminal:
  ///
  /// * the user failed or abandoned the biometric check
  ///   (https://github.com/authpass/biometric_storage/issues/80),
  /// * biometry is unusable on the device — no enrollment, a sensor the system
  ///   will not use (https://github.com/authpass/biometric_storage/issues/101),
  /// * the item's access control can genuinely never be satisfied again,
  ///   because enrolled biometrics changed under `darwinBiometricOnly: true`
  ///   (https://github.com/authpass/biometric_storage/issues/128) — the
  ///   [keyInvalidated] case, which the platform does not let the plugin
  ///   identify.
  ///
  /// Prompting the user to try again is the one response that is right for all
  /// of them. Treat the value as lost only after a deliberate, successful
  /// re-authentication has failed to produce it.
  authFailed,
}

const _authErrorCodeMapping = {
  'AuthError:UserCanceled': AuthExceptionCode.userCanceled,
  'AuthError:Canceled': AuthExceptionCode.canceled,
  'AuthError:Timeout': AuthExceptionCode.timeout,
  'AuthError:Lockout': AuthExceptionCode.lockout,
  'AuthError:LockoutPermanent': AuthExceptionCode.lockoutPermanent,
  'AuthError:KeyInvalidated': AuthExceptionCode.keyInvalidated,
  'AuthError:AuthFailed': AuthExceptionCode.authFailed,
};

/// Why a [BiometricStorageException] was raised.
///
/// New members may be added in a minor release, so a `switch` over this should
/// carry a `default` rather than being exhaustive.
enum BiometricStorageExceptionCode {
  /// [BiometricStorage.getStorage] was called for a name already opened in this
  /// runtime, with `forceInit: true`. A caller's own mistake: pick a different
  /// name, or drop the flag.
  alreadyInitialized,

  /// The platform's credential store refused the operation — as opposed to
  /// simply not holding a value, which is reported as `null` from
  /// [BiometricStorageFile.read] and `false` from a delete. Worth surfacing to
  /// the user or retrying; not a programming error.
  storageFailure,

  /// Android only: [StorageFileInitOptions.androidStrongBoxPolicy] is
  /// [AndroidStrongBoxPolicy.required], and the store's key could not be
  /// created in StrongBox — the device has none, its StrongBox refused, or it
  /// created a key that then failed its first use.
  /// Raised by the write that would have created the key. Nothing was written,
  /// and no key was left behind.
  ///
  /// Retrying will usually fail the same way; it is a property of the device.
  androidStrongBoxUnavailable,

  /// Raised before this enum existed, or by a path that has not been
  /// classified. Treat as [storageFailure] for handling purposes.
  unknown,
}

class BiometricStorageException implements Exception {
  BiometricStorageException(
    this.message, {
    this.code = BiometricStorageExceptionCode.unknown,
  });

  final String message;

  /// Defaults to [BiometricStorageExceptionCode.unknown] so that constructing
  /// one positionally — as every caller did before 6.0.0-dev.4 — still works.
  final BiometricStorageExceptionCode code;

  @override
  String toString() {
    return 'BiometricStorageException{code: $code, message: $message}';
  }
}

/// Exceptions during authentication operations.
/// See [AuthExceptionCode] for details.
class AuthException implements Exception {
  AuthException(this.code, this.message);

  final AuthExceptionCode code;
  final String message;

  @override
  String toString() {
    return 'AuthException{code: $code, message: $message}';
  }
}

/// Whether a new Android key is placed in StrongBox, a separate tamper-resistant
/// security chip some devices have beside the TEE (the trusted execution
/// environment every certified device's keystore runs in).
///
/// Both keep the key material out of reach of Android itself, even of a rooted
/// device, and both enforce the authentication a key requires. StrongBox adds
/// resistance to physical attacks on the hardware and does not depend on the
/// TEE's software. It is also markedly slower: around 35 ms per keystore
/// operation has been measured, and every read or write takes several.
///
/// StrongBox is used from Android 10 (API 29). Android 9 introduced it, but its
/// keystore ignores a StrongBox request for the kind of key this plugin creates
/// and silently puts the key in the TEE, so the plugin treats Android 9 as
/// having no StrongBox.
///
/// Applies only when a key is created, which is the store's first write (or
/// the first after a [BiometricStorageFile.delete]). An existing key is never
/// moved, re-checked or deleted, so to apply a different policy to a store that
/// has a key, delete it and write again. Use
/// [BiometricStorageFile.androidKeySecurityLevel] to see where a key ended up.
///
/// Has no effect on other platforms.
enum AndroidStrongBoxPolicy {
  /// Never request StrongBox. The key goes to the TEE, or into software on a
  /// device without secure hardware (see [AndroidKeySecurityLevel.software]).
  never,

  /// Request StrongBox when the device has it; if StrongBox fails to create
  /// the key, or creates one that cannot start an encryption, create it in the
  /// TEE instead. The default.
  ///
  /// Some devices advertise StrongBox and then fail to create keys in it, so
  /// without the retry their stores could never be written. The key then
  /// silently lives in the TEE; check
  /// [BiometricStorageFile.androidKeySecurityLevel] if that matters.
  preferred,

  /// Request StrongBox, and fail rather than put the key anywhere else: the
  /// write that would create it throws a [BiometricStorageException] with
  /// [BiometricStorageExceptionCode.androidStrongBoxUnavailable].
  ///
  /// **That fails on every device without a working StrongBox**, which is most
  /// Android devices and every one before Android 10. Use it only when keeping
  /// the data out of StrongBox-less devices is the point.
  required,
}

/// Where an Android store's key lives, as reported by
/// [BiometricStorageFile.androidKeySecurityLevel].
///
/// New members may be added in a minor release, so a `switch` over this should
/// carry a `default` rather than being exhaustive.
enum AndroidKeySecurityLevel {
  /// In StrongBox. See [AndroidStrongBoxPolicy].
  strongBox,

  /// In the TEE: secure hardware, but not StrongBox.
  trustedEnvironment,

  /// In secure hardware, StrongBox or the TEE, without a way to tell which.
  ///
  /// Only on Android 9 to 11 (API 28-30), whose keystore reports whether a key
  /// is in secure hardware but not in which. The plugin records the answer when
  /// it creates a key, so this is only reported for a key without that record:
  /// one created by a version before 6.0.0-dev.12, one created before the
  /// device was upgraded to Android 9, or one whose record could not be
  /// written. The answer is cautious rather than wrong; some of those keys are
  /// certainly in the TEE.
  secureHardware,

  /// Not in secure hardware at all: the key material is held by Android's
  /// keystore service in ordinary memory and storage. It can be copied off a
  /// rooted or compromised device, and the authentication the key requires is
  /// enforced only by software that root can bypass.
  ///
  /// **This should not happen on any modern Android phone.** Android's
  /// compatibility requirements (CDD section 9.11) require a keystore backed by
  /// secure hardware on every device with a secure lock screen since Android
  /// 7.0, and Android 15 requires it of every phone, tablet, TV and car. The
  /// exemption is a device that launched on an older version and was upgraded,
  /// unless it has a fingerprint sensor. What remains are emulators, uncertified
  /// devices, and devices that launched on Android 6 or earlier.
  software,

  /// The platform reported a level this version of the plugin does not know.
  unknown,
}

class StorageFileInitOptions {
  StorageFileInitOptions({
    Duration? androidAuthenticationValidityDuration,
    Duration? darwinTouchIDAuthenticationAllowableReuseDuration,
    this.darwinTouchIDAuthenticationForceReuseContextDuration,
    @Deprecated(
      'use use androidAuthenticationValidityDuration, iosTouchIDAuthenticationAllowableReuseDuration or iosTouchIDAuthenticationForceReuseContextDuration instead',
    )
    int authenticationValidityDurationSeconds = -1,
    this.authenticationRequired = true,
    this.androidBiometricOnly = true,
    this.darwinBiometricOnly = true,
    this.darwinKeychainAccessGroup,
    this.androidStrongBoxPolicy = AndroidStrongBoxPolicy.preferred,
  }) : androidAuthenticationValidityDuration =
           androidAuthenticationValidityDuration ??
           (authenticationValidityDurationSeconds <= 0
               ? null
               : Duration(seconds: authenticationValidityDurationSeconds)),
       darwinTouchIDAuthenticationAllowableReuseDuration =
           darwinTouchIDAuthenticationAllowableReuseDuration ??
           (authenticationValidityDurationSeconds <= 0
               ? null
               : Duration(seconds: authenticationValidityDurationSeconds));

  /// see https://developer.android.com/reference/android/security/keystore/KeyGenParameterSpec.Builder#setUserAuthenticationParameters(int,%20int)
  final Duration? androidAuthenticationValidityDuration;

  /// see https://developer.apple.com/documentation/localauthentication/lacontext/1622329-touchidauthenticationallowablere
  /// > If the user unlocks the device using Touch ID within the specified time interval, then authentication for the receiver succeeds automatically, without prompting the user for Touch ID. This bypasses a scenario where the user unlocks the device and then is almost immediately prompted for another fingerprint.
  /// and https://developer.apple.com/documentation/localauthentication/accessing_keychain_items_with_face_id_or_touch_id
  /// > Note that this grace period applies specifically to device unlock with Touch ID, not keychain retrieval authentications
  ///
  /// If you want to avoid requiring authentication after a successful
  /// keychain retrieval see [darwinTouchIDAuthenticationForceReuseContextDuration]
  final Duration? darwinTouchIDAuthenticationAllowableReuseDuration;

  /// To prevent forcing the user to authenticate again after unlocking once
  /// we can reuse the `LAContext` object for the given amount of time.
  /// see https://github.com/authpass/biometric_storage/pull/73
  /// This is pretty much undocumented behavior, but works similar to
  /// `androidAuthenticationValidityDuration`.
  ///
  /// See also [darwinTouchIDAuthenticationAllowableReuseDuration]
  final Duration? darwinTouchIDAuthenticationForceReuseContextDuration;

  /// Whether an authentication is required. if this is
  /// false NO BIOMETRIC CHECK WILL BE PERFORMED! and the value
  /// will simply be save encrypted. (default: true)
  final bool authenticationRequired;

  /// Only makes difference on Android, where if set true, you can't use
  /// PIN/pattern/password to get the file.
  /// On Android < 30 this will always be ignored. (always `true`)
  /// https://github.com/authpass/biometric_storage/issues/12#issuecomment-900358154
  ///
  /// Also: this **must** be `true` if [androidAuthenticationValidityDuration]
  /// is null.
  /// https://github.com/authpass/biometric_storage/issues/12#issuecomment-902508609
  final bool androidBiometricOnly;

  /// Only for iOS and macOS:
  /// Uses `.biometryCurrentSet` if true, `.userPresence` otherwise.
  /// https://developer.apple.com/documentation/security/secaccesscontrolcreateflags/1392879-userpresence
  final bool darwinBiometricOnly;

  /// Only for iOS and macOS: the keychain access group to store the item in,
  /// so an app extension of the same app can read it
  /// (`kSecAttrAccessGroup`).
  ///
  /// Must be one of the `keychain-access-groups` entitlements of *both* the
  /// app and the extension, and is prefixed by the team id, so the usual value
  /// looks like `ABCDE12345.com.example.app`. On macOS the app also has to be
  /// signed for the entitlement to take effect.
  ///
  /// The access group is part of an item's identity: an item written without
  /// one cannot be read back with one, and vice versa. Changing this for an
  /// existing file makes its contents unreadable rather than raising an error,
  /// so treat a value here as a new, separate item — see
  /// https://developer.apple.com/documentation/security/sharing-access-to-keychain-items-among-a-collection-of-apps
  final String? darwinKeychainAccessGroup;

  /// Only for Android: whether a new key is placed in StrongBox. Like the other
  /// key parameters it applies only when the store's key is created. See
  /// [AndroidStrongBoxPolicy].
  final AndroidStrongBoxPolicy androidStrongBoxPolicy;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'androidAuthenticationValidityDurationSeconds':
        androidAuthenticationValidityDuration?.inSeconds,
    'darwinTouchIDAuthenticationAllowableReuseDurationSeconds':
        darwinTouchIDAuthenticationAllowableReuseDuration?.inSeconds,
    'darwinTouchIDAuthenticationForceReuseContextDurationSeconds':
        darwinTouchIDAuthenticationForceReuseContextDuration?.inSeconds,
    'authenticationRequired': authenticationRequired,
    'androidBiometricOnly': androidBiometricOnly,
    'darwinBiometricOnly': darwinBiometricOnly,
    'darwinKeychainAccessGroup': darwinKeychainAccessGroup,
    'androidStrongBoxPolicy': androidStrongBoxPolicy.name,
  };
}

/// Android specific configuration of the prompt displayed for biometry.
class AndroidPromptInfo {
  const AndroidPromptInfo({
    this.title = 'Authenticate to unlock data',
    this.subtitle,
    this.description,
    this.negativeButton = 'Cancel',
    this.confirmationRequired = true,
  });

  final String title;
  final String? subtitle;
  final String? description;
  final String negativeButton;
  final bool confirmationRequired;

  static const defaultValues = AndroidPromptInfo();

  Map<String, dynamic> _toJson() => <String, dynamic>{
    'title': title,
    'subtitle': subtitle,
    'description': description,
    'negativeButton': negativeButton,
    'confirmationRequired': confirmationRequired,
  };
}

/// iOS **and MacOS** specific configuration of the prompt displayed for biometry.
///
/// **These strings are not shown on a Face ID device.** They are passed to the
/// system as `LAContext.localizedReason`, and Face ID authenticates against a
/// HUD that has no room for a reason: the panel shows the Face ID glyph and the
/// words "Face ID", and the "not recognized" alert that follows a failure offers
/// only retry and cancel. Verified on an iPhone Xr running iOS 18.7.9, against
/// both `localizedReason` and the deprecated `kSecUseOperationPrompt` set at the
/// same time — neither was rendered.
///
/// They are still worth setting: Touch ID devices draw the reason in the
/// authentication alert, and macOS shows it too.
class IosPromptInfo {
  const IosPromptInfo({
    this.saveTitle = 'Unlock to save data',
    this.accessTitle = 'Unlock to access data',
  });

  final String saveTitle;
  final String accessTitle;

  static const defaultValues = IosPromptInfo();

  Map<String, dynamic> _toJson() => <String, dynamic>{
    'saveTitle': saveTitle,
    'accessTitle': accessTitle,
  };
}

/// Wrapper for platform specific prompt infos.
class PromptInfo {
  const PromptInfo({
    this.androidPromptInfo = AndroidPromptInfo.defaultValues,
    this.iosPromptInfo = IosPromptInfo.defaultValues,
    this.macOsPromptInfo = IosPromptInfo.defaultValues,
  });
  static const defaultValues = PromptInfo();

  final AndroidPromptInfo androidPromptInfo;
  final IosPromptInfo iosPromptInfo;
  final IosPromptInfo macOsPromptInfo;
}

/// Main plugin class to interact with. Is always a singleton right now,
/// factory constructor will always return the same instance.
///
/// * call [canAuthenticate] to check support on the platform/device.
/// * call [getStorage] to initialize a storage.
abstract class BiometricStorage extends PlatformInterface {
  // Returns singleton instance.
  factory BiometricStorage() => _instance;

  BiometricStorage.create() : super(token: _token);

  static BiometricStorage _instance = MethodChannelBiometricStorage();

  /// Platform-specific plugins should set this with their own platform-specific
  /// class that extends [BiometricStorage] when they register themselves.
  static set instance(BiometricStorage instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  static const Object _token = Object();

  /// Returns whether this device supports biometric/secure storage or
  /// the reason [CanAuthenticateResponse] why it is not supported.
  Future<CanAuthenticateResponse> canAuthenticate({
    StorageFileInitOptions? options,
  });

  /// Returns true when there is an AppArmor error when trying to read a value.
  ///
  /// When used inside a snap, there might be app armor limitations
  /// which lead to an error like:
  /// org.freedesktop.DBus.Error.AccessDenied: An AppArmor policy prevents
  /// this sender from sending this message to this recipient;
  /// type="method_call", sender=":1.140" (uid=1000 pid=94358
  /// comm="/snap/biometric-storage-example/x1/biometric_stora"
  /// label="snap.biometric-storage-example.biometric (enforce)")
  /// interface="org.freedesktop.Secret.Service" member="OpenSession"
  /// error name="(unset)" requested_reply="0" destination=":1.30"
  /// (uid=1000 pid=1153 comm="/usr/bin/gnome-keyring-daemon
  /// --daemonize --login " label="unconfined")
  Future<bool> linuxCheckAppArmorError();

  /// Retrieves the given biometric storage file.
  /// Each store is completely separated, and has it's own encryption and
  /// biometric lock.
  /// if [forceInit] is true, will throw an exception if the store was already
  /// created in this runtime.
  Future<BiometricStorageFile> getStorage(
    String name, {
    StorageFileInitOptions? options,
    bool forceInit = false,
    PromptInfo promptInfo = PromptInfo.defaultValues,
  });

  @protected
  Future<String?> read(String name, PromptInfo promptInfo);

  @protected
  Future<bool?> delete(String name, PromptInfo promptInfo);

  @protected
  Future<void> write(String name, String content, PromptInfo promptInfo);

  /// Forgets the initialization of [name], leaving its stored content alone.
  ///
  /// Returns `true` when there was an initialization to forget, and `false`
  /// when there was not — disposing twice is not an error on any platform.
  @protected
  Future<bool> dispose(String name, PromptInfo promptInfo);

  /// Where the key of [name] lives on Android; `null` on every other platform,
  /// which is what this default answers. Has a body so that implementations
  /// written before it existed keep compiling.
  @protected
  Future<AndroidKeySecurityLevel?> androidKeySecurityLevel(String name) async =>
      null;
}

class MethodChannelBiometricStorage extends BiometricStorage {
  MethodChannelBiometricStorage() : super.create();

  static const MethodChannel _channel = MethodChannel('biometric_storage');

  @override
  Future<CanAuthenticateResponse> canAuthenticate({
    StorageFileInitOptions? options,
  }) async {
    if (kIsWeb) {
      return CanAuthenticateResponse.unsupported;
    }
    if (const {'android', 'ios', 'macos', 'linux'}.contains(operatingSystem)) {
      final response = await _channel.invokeMethod<String>('canAuthenticate', {
        'options': options?.toJson() ?? StorageFileInitOptions().toJson(),
      });
      final ret = _canAuthenticateMapping[response];
      if (ret == null) {
        throw StateError('Invalid response from native platform. {$response}');
      }
      return ret;
    }
    return CanAuthenticateResponse.unsupported;
  }

  /// Returns true when there is an AppArmor error when trying to read a value.
  ///
  /// When used inside a snap, there might be app armor limitations
  /// which lead to an error like:
  /// org.freedesktop.DBus.Error.AccessDenied: An AppArmor policy prevents
  /// this sender from sending this message to this recipient;
  /// type="method_call", sender=":1.140" (uid=1000 pid=94358
  /// comm="/snap/biometric-storage-example/x1/biometric_stora"
  /// label="snap.biometric-storage-example.biometric (enforce)")
  /// interface="org.freedesktop.Secret.Service" member="OpenSession"
  /// error name="(unset)" requested_reply="0" destination=":1.30"
  /// (uid=1000 pid=1153 comm="/usr/bin/gnome-keyring-daemon
  /// --daemonize --login " label="unconfined")
  @override
  Future<bool> linuxCheckAppArmorError() async {
    if (operatingSystem != 'linux') {
      return false;
    }
    final tmpStorage = await getStorage(
      'appArmorCheck',
      options: StorageFileInitOptions(authenticationRequired: false),
    );
    _logger.finer('Checking app armor');
    try {
      await tmpStorage.read();
      _logger.finer('Everything okay.');
      return false;
    } on AuthException catch (e, stackTrace) {
      if (e.code == AuthExceptionCode.linuxAppArmorDenied) {
        return true;
      }
      _logger.warning(
        'Unknown error while checking for app armor.',
        e,
        stackTrace,
      );
      // some other weird error?
      rethrow;
    }
  }

  /// Retrieves the given biometric storage file.
  /// Each store is completely separated, and has it's own encryption and
  /// biometric lock.
  /// if [forceInit] is true, will throw an exception if the store was already
  /// created in this runtime.
  @override
  Future<BiometricStorageFile> getStorage(
    String name, {
    StorageFileInitOptions? options,
    bool forceInit = false,
    PromptInfo promptInfo = PromptInfo.defaultValues,
  }) async {
    try {
      final result = await _channel.invokeMethod<bool>('init', {
        'name': name,
        'options': options?.toJson() ?? StorageFileInitOptions().toJson(),
        'forceInit': forceInit,
      });
      _logger.finest('getting storage. was created: $result');
      return BiometricStorageFile(this, name, promptInfo);
    } on PlatformException catch (e, stackTrace) {
      // The platforms implemented in Dart — Windows and web — raise this
      // themselves, so without translating here the same failure would reach
      // callers as two different types and need two catch clauses.
      if (e.code == 'AlreadyInitialized') {
        _logger.warning(
          'Storage $name was already initialized.',
          e,
          stackTrace,
        );
        // Not a plain `throw`: that would restart the trace here and lose the
        // frames showing which call re-initialized the store.
        Error.throwWithStackTrace(
          BiometricStorageException(
            e.message ?? e.code,
            code: BiometricStorageExceptionCode.alreadyInitialized,
          ),
          stackTrace,
        );
      }
      _logger.warning(
        'Error while initializing biometric storage.',
        e,
        stackTrace,
      );
      rethrow;
    } catch (e, stackTrace) {
      _logger.warning(
        'Error while initializing biometric storage.',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  @override
  Future<String?> read(String name, PromptInfo promptInfo) => _transformErrors(
    _channel.invokeMethod<String>('read', <String, dynamic>{
      'name': name,
      ..._promptInfoForCurrentPlatform(promptInfo),
    }),
  );

  @override
  Future<bool?> delete(String name, PromptInfo promptInfo) => _transformErrors(
    _channel.invokeMethod<bool>('delete', <String, dynamic>{
      'name': name,
      ..._promptInfoForCurrentPlatform(promptInfo),
    }),
  );

  @override
  Future<void> write(String name, String content, PromptInfo promptInfo) =>
      _transformErrors(
        _channel.invokeMethod('write', <String, dynamic>{
          'name': name,
          'content': content,
          ..._promptInfoForCurrentPlatform(promptInfo),
        }),
      );

  @override
  Future<bool> dispose(String name, PromptInfo promptInfo) async {
    // The type argument is explicit because the `Future<bool>` return type
    // would otherwise infer it as non-nullable, while `invokeMethod<bool>` is
    // typed `Future<bool?>` whatever the handler on the other side replies.
    // The `?? false` below is what reconciles the two; no deployable handler
    // actually answers null.
    final disposed = await _transformErrors<bool?>(
      _channel.invokeMethod<bool>('dispose', <String, dynamic>{
        'name': name,
        ..._promptInfoForCurrentPlatform(promptInfo),
      }),
    );
    return disposed ?? false;
  }

  @override
  Future<AndroidKeySecurityLevel?> androidKeySecurityLevel(String name) async {
    if (kIsWeb || operatingSystem != 'android') {
      return null;
    }
    final level = await _transformErrors(
      _channel.invokeMethod<String>('androidKeySecurityLevel', {'name': name}),
    );
    if (level == null) {
      return null;
    }
    return AndroidKeySecurityLevel.values.asNameMap()[level] ??
        AndroidKeySecurityLevel.unknown;
  }

  Map<String, dynamic> _promptInfoForCurrentPlatform(PromptInfo promptInfo) =>
      switch (operatingSystem) {
        // Don't expose Android configurations to other platforms.
        'android' => <String, dynamic>{
          'androidPromptInfo': promptInfo.androidPromptInfo._toJson(),
        },
        'ios' => <String, dynamic>{
          'iosPromptInfo': promptInfo.iosPromptInfo._toJson(),
        },
        // This is no typo, we use the same implementation on iOS and MacOS,
        // so we use the same parameter.
        'macos' => <String, dynamic>{
          'iosPromptInfo': promptInfo.macOsPromptInfo._toJson(),
        },
        'linux' => <String, dynamic>{},
        // Windows has no method channel implementation
        // Web has a Noop implementation.
        final os => throw StateError('Unsupported Platform $os'),
      };

  Future<T> _transformErrors<T>(Future<T> future) =>
      future.catchError((Object error, StackTrace stackTrace) {
        if (error is PlatformException) {
          _logger.finest(
            'Error during plugin operation (details: ${error.details})',
            error,
            stackTrace,
          );
          if (error.code == 'AndroidStrongBoxUnavailable') {
            return Future<T>.error(
              BiometricStorageException(
                error.message ?? error.code,
                code: BiometricStorageExceptionCode.androidStrongBoxUnavailable,
              ),
              stackTrace,
            );
          }
          if (error.code.startsWith('AuthError:')) {
            return Future<T>.error(
              AuthException(
                _authErrorCodeMapping[error.code] ?? AuthExceptionCode.unknown,
                error.message ?? 'Unknown error',
              ),
              stackTrace,
            );
          }
          if (error.details is Map) {
            final message = error.details['message'] as String;
            if (message.contains('org.freedesktop.DBus.Error.AccessDenied') ||
                message.contains('AppArmor')) {
              _logger.fine('Got app armor error.');
              return Future<T>.error(
                AuthException(
                  AuthExceptionCode.linuxAppArmorDenied,
                  error.message!,
                ),
                stackTrace,
              );
            }
          }
        }
        return Future<T>.error(error, stackTrace);
      });
}

class BiometricStorageFile {
  BiometricStorageFile(this._plugin, this.name, this.defaultPromptInfo);

  final BiometricStorage _plugin;
  final String name;
  final PromptInfo defaultPromptInfo;

  bool _disposed = false;

  /// Enforces the one rule [dispose] documents, which the platforms disagree
  /// about on their own: Android and darwin resolve these calls against a
  /// registry and fail once the entry is gone, while Linux, Windows and web
  /// keep working from the name alone. Left to the backends, the same mistake
  /// would throw for some users and silently succeed for others — the shape of
  /// bug that gets written on one platform and found on another.
  void _checkNotDisposed(String operation) {
    if (_disposed) {
      throw StateError(
        'Tried to $operation a disposed storage file ($name). Fetch a new one '
        'from BiometricStorage.getStorage.',
      );
    }
  }

  /// read from the secure file and returns the content.
  /// Will return `null` if file does not exist.
  Future<String?> read({PromptInfo? promptInfo}) {
    _checkNotDisposed('read');
    return _plugin.read(name, promptInfo ?? defaultPromptInfo);
  }

  /// Write content of this file. Previous value will be overwritten.
  Future<void> write(String content, {PromptInfo? promptInfo}) {
    _checkNotDisposed('write');
    return _plugin.write(name, content, promptInfo ?? defaultPromptInfo);
  }

  /// Delete the content of this storage.
  Future<void> delete({PromptInfo? promptInfo}) {
    _checkNotDisposed('delete');
    return _plugin.delete(name, promptInfo ?? defaultPromptInfo);
  }

  /// Where this store's key lives, on Android. Never prompts.
  ///
  /// `null` on every other platform, and on Android while the store has no key:
  /// a key is created by the first write, and removed again by [delete]. So
  /// call this after a write to learn where
  /// [StorageFileInitOptions.androidStrongBoxPolicy] put the key.
  ///
  /// It reports the key that exists, whatever options the store was opened
  /// with now, including keys created by earlier versions of the plugin.
  Future<AndroidKeySecurityLevel?> androidKeySecurityLevel() {
    _checkNotDisposed('query');
    return _plugin.androidKeySecurityLevel(name);
  }

  /// Forgets this storage's initialization, **without touching its content**.
  ///
  /// [BiometricStorage.getStorage] resolves the options for a name once and
  /// then ignores them, so a store keeps the options it was initialized with
  /// for the lifetime of the process however it is fetched again. Disposing is
  /// what makes the next `getStorage` apply a fresh
  /// [StorageFileInitOptions] — reconfiguring, not erasing. Use [delete] to
  /// remove the content, or call it first if you want both.
  ///
  /// **On Android this does not change an existing store's authentication.**
  /// A keystore key's authentication parameters are fixed when the key is
  /// created, and nothing recreates a key that already exists, so neither
  /// [StorageFileInitOptions.androidAuthenticationValidityDuration] nor
  /// [StorageFileInitOptions.authenticationRequired] in the options the next
  /// `getStorage` receives has any effect on a store whose key has been
  /// created. Note that minting the key happens before the prompt, so a first
  /// write the user cancelled has created one.
  ///
  /// Changing the validity duration between a value and `null` is worse than
  /// ineffective, because the plugin then takes the path the key was not
  /// minted for. Both failing directions raise
  /// `PlatformException('Unexpected Error')` — observed on an emulator for
  /// `read`, and following from the same code path for `write`. Going from
  /// `null` to a value fails outright; going the other way fails once the
  /// key's window has closed while succeeding whenever it happens to be open,
  /// so that store misbehaves intermittently, which is harder to recognize
  /// than failing outright. Neither direction answers `null`, so a stored
  /// value is reported as unreachable rather than quietly discarded.
  /// Turning [StorageFileInitOptions.authenticationRequired] from `false` to
  /// `true` is its own version of this: the prompt appears, over a key that
  /// requires no authentication, and so gates nothing.
  ///
  /// Call [delete] before disposing if you need to change any of them,
  /// accepting that the content goes with it.
  ///
  /// On iOS and macOS the two reuse durations do take effect on a fresh
  /// initialization, because they are only ever in-memory state: disposing
  /// drops the cached `LAContext`, so a
  /// [StorageFileInitOptions.darwinTouchIDAuthenticationForceReuseContextDuration]
  /// in progress ends and the next read authenticates again.
  ///
  /// The other darwin options are not reconfigured either, though they fail
  /// less tidily. [StorageFileInitOptions.darwinKeychainAccessGroup] is part
  /// of a keychain item's primary key, so changing it makes the existing item
  /// unfindable and the store reads as empty.
  /// [StorageFileInitOptions.authenticationRequired] and
  /// [StorageFileInitOptions.darwinBiometricOnly] travel in every query too —
  /// the first also selects the data protection keychain, the second sets the
  /// access control — so changing either is expected to surface as a failed
  /// read or write rather than as a reconfiguration. That expectation comes
  /// from reading the query construction, not from a device run; what is
  /// certain is that none of the three is reconfigured by disposing.
  ///
  /// If what you want is an authentication the OS cannot carry over from a
  /// previous one, do not reach for a validity duration at all — see the
  /// envelope pattern in the README, and
  /// https://github.com/authpass/biometric_storage/issues/129.
  ///
  /// Returns `true` when there was an initialization to forget, and `false`
  /// when there was not, so calling it twice is safe.
  ///
  /// **Scoped to the name, not to this object.** Every handle for a name is a
  /// view onto one initialization, so disposing through any of them forgets it
  /// — including an initialization created after this handle was disposed. Two
  /// handles for the same name are not two stores.
  ///
  /// This instance must not be used afterwards; fetch a new one from
  /// [BiometricStorage.getStorage]. [read], [write] and [delete] throw a
  /// [StateError] once it has been disposed. Deliberately not this method
  /// itself, so that disposing twice stays legal. The handle is spent as soon
  /// as this is called, whether or not the call goes on to succeed — recovering
  /// from a failed dispose means fetching a new one, not reusing this.
  Future<bool> dispose({PromptInfo? promptInfo}) {
    _disposed = true;
    return _plugin.dispose(name, promptInfo ?? defaultPromptInfo);
  }
}
