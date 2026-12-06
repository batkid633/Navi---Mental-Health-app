// Test doubles implement the platform contract of the pinned FlutterFire SDK.
// ignore_for_file: depend_on_referenced_packages
import 'package:firebase_auth_platform_interface/firebase_auth_platform_interface.dart';
import 'package:firebase_core/firebase_core.dart';

class SyntheticAuth extends FirebaseAuthPlatform {
  UserPlatform? user;
  @override
  UserPlatform? get currentUser => user;
  @override
  FirebaseAuthPlatform delegateFor({required FirebaseApp app}) => this;
  @override
  FirebaseAuthPlatform setInitialValues({
    InternalUserDetails? currentUser,
    String? languageCode,
  }) => this;
  @override
  Stream<UserPlatform?> authStateChanges() => Stream.value(user);
  @override
  Stream<UserPlatform?> idTokenChanges() => Stream.value(user);
}

class _SyntheticMultiFactor extends MultiFactorPlatform {
  _SyntheticMultiFactor(super.auth);
}

class SyntheticUser extends UserPlatform {
  Future<void> Function()? duringToken;
  SyntheticUser(SyntheticAuth auth, String uid)
    : super(
        auth,
        _SyntheticMultiFactor(auth),
        InternalUserDetails(
          userInfo: InternalUserInfo(
            uid: uid,
            isAnonymous: false,
            isEmailVerified: true,
          ),
          providerData: [],
        ),
      );
  @override
  Future<String?> getIdToken(bool forceRefresh) async {
    await duringToken?.call();
    return 'synthetic-test-token';
  }
}
