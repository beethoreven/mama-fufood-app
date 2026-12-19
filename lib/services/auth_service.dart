import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';

import '../core/env.dart';
import '../core/log.dart';
import '../core/time.dart';

/// 雲端硬碟的權限(用到才要求)。
abstract final class DriveScopes {
  /// 只能存取本 App 自己的雲端資料區:紀錄同步、匯出檔的金鑰。
  static const appData = 'https://www.googleapis.com/auth/drive.appdata';

  /// 只能存取本 App 建立或使用者選擇的檔案:匯出檔、雲端的照片。
  static const file = 'https://www.googleapis.com/auth/drive.file';

  static const all = [appData, file];
}

class SignedInUser {
  const SignedInUser({required this.sub, required this.email, this.name, this.photoUrl});

  final String sub;
  final String email;
  final String? name;
  final String? photoUrl;
}

class NotSignedIn implements Exception {
  const NotSignedIn();

  @override
  String toString() => '請先用 Google 帳號登入';
}

/// 後端不收拿去換通行證的 Google ID Token([AuthService.exchange] 收到 401)。[code] 是後端回的原因,
/// 例如 `signed_out_everywhere`:這個帳號在這張 ID Token 發出之後按了「登出所有裝置」。
/// 按登入時選的帳號不是這支手機上資料的主人([AuthService.checkAccount]):不讓登入。
/// [ownerEmail]:主人的 Email(記得的話)。
class AccountNotOwner implements Exception {
  const AccountNotOwner(this.ownerEmail);

  final String? ownerEmail;

  @override
  String toString() => '這支手機上的資料屬於${ownerEmail == null ? '另一個 Google 帳號' : ' $ownerEmail'}';
}

/// 正在登出、清除手機上的資料:這段時間不能登入(Services._checkAccount)。
class SignInBlocked implements Exception {
  const SignInBlocked();

  @override
  String toString() => '正在登出，請等它完成再登入';
}

class SessionRefused extends NotSignedIn {
  const SessionRefused([this.code]);

  final String? code;

  static const signedOutEverywhere = 'signed_out_everywhere';
}

class DriveNotAuthorized implements Exception {
  const DriveNotAuthorized();

  @override
  String toString() => '需要雲端硬碟的權限';
}

/// 登入狀態。
///
/// - signedOut:沒有記住任何帳號。
/// - signedIn:記住了帳號,而且能拿到後端的通行證(手上的還有效,或這次登入的 ID Token 還能換一張)。
/// - sessionExpired:記住了帳號(雲端硬碟照常能用),但通行證已經失效、也沒有能換新的 ID Token,
///   要使用者重新按一次登入,後端的功能(每日檢查、意見回饋)才能用。
///   例如很久沒開 App 讓通行證過期,或後端拒絕了這張通行證。
enum AuthState { signedOut, signedIn, sessionExpired }

/// 換通行證:拿 Google 的 ID Token 跟後端換 App 的通行證(見 ApiClient.createSession)。
/// 後端不收這張 ID Token(401)時丟 [SessionRefused]。
typedef SessionExchange = Future<({String token, int expiresAt})> Function(String idToken);

/// 存登入狀態的地方(App 用 StoreAuthStorage:帳號在 Store 的設定、通行證在 Android 不備份的資料夾;
/// 測試可以給記憶體版)。
abstract class AuthStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String? value);
}

/// 能一次寫好幾個值的儲存:通行證和到期日不能只存一半(兩次寫入之間 App 被關掉)。
abstract interface class AuthStorageAllAtOnce {
  Future<void> writeAll(Map<String, String?> values);
}

/// Google 登入。
///
/// - **登入一次就記住**:使用者按「登入」後,記住是哪個帳號,並用 Google 的 ID Token 跟後端換一張
///   App 的通行證(後端的 /api/v1/session)存在手機上。之後開 App 直接是登入狀態,
///   後端請求都帶通行證;只有按「登出」才登出。
///   ★ 不在開 App 時請系統「自動登入」:系統不肯時,Google 的登入外掛會自己改跳選帳號畫面,
///     使用者按掉就變成沒登入,重開 App 時常跳出選帳號畫面、登入不見。
/// - 登入時只要求基本資料(Email、名稱、頭像);雲端硬碟權限在開啟雲端功能或第一次匯出、
///   匯入時才要求,用 Google 的授權 API 拿,不需要先「自動登入」。
/// - Android 上用系統的帳號選擇畫面(Credential Manager),不開瀏覽器(google_sign_in 7)。
class AuthService extends ChangeNotifier {
  /// [googleConfigured] 只給測試用;App 一律看建置時有沒有帶 Google 的用戶端 ID。
  AuthService(this._storage, {GoogleSignIn? signIn, bool? googleConfigured})
      : _signIn = signIn ?? GoogleSignIn.instance,
        _googleConfigured = googleConfigured ?? Env.googleConfigured;

  final AuthStorage _storage;
  final GoogleSignIn _signIn;
  final bool _googleConfigured;

  /// 換通行證的方法,建立服務時接上(ApiClient 也要用 AuthService,所以不能在建構時給)。
  /// 沒有設定後端的版本是 null,這時不會有「登入已過期」。
  SessionExchange? exchange;

  /// 登出時要一起清掉、不能留給下一個帳號的東西(待送的意見回饋)。建立服務時接上。
  Future<void> Function()? onSignedOut;

  /// 按登入選好帳號、記住之後,換通行證之前(換不換得到都一樣):換了帳號就要關掉同步。建立服務時接上;
  /// 不靠畫面,畫面可能已經不在了。
  Future<void> Function()? onAccountChosen;

  /// 按登入選好帳號、還沒記住任何東西之前問一次:不是資料的主人就丟 [AccountNotOwner],這次登入不算
  /// (不記住這個帳號、不換通行證,Google 也登出,下次可以選別的)。建立服務時接上。
  Future<void> Function(SignedInUser chosen)? checkAccount;

  SignedInUser? _user;
  String? _appToken;
  DateTime? _appTokenExpiry;

  /// 這次開 App 之後按登入拿到的 Google ID Token(約一小時過期);只用來換通行證。
  String? _idToken;
  DateTime? _idTokenExpiry;
  bool _initialized = false;

  static const _keyUser = 'auth_user';
  static const _keyToken = tokenKey;
  static const _keyTokenExpiry = tokenExpiryKey;

  /// App 的通行證與到期日:是憑證,存在 Android 不備份的地方(StoreAuthStorage)。
  static const tokenKey = 'auth_app_token';
  static const tokenExpiryKey = 'auth_app_token_exp';

  SignedInUser? get user => _user;

  /// 記住了帳號(雲端硬碟用這個判斷)。後端的功能要看 [state]。
  bool get signedIn => _user != null;

  AuthState get state {
    if (_user == null) return AuthState.signedOut;
    if (exchange == null || _validAppToken != null || _usableIdToken != null) return AuthState.signedIn;
    return AuthState.sessionExpired;
  }

  /// 手上還沒過期的通行證。
  String? get _validAppToken {
    final token = _appToken, expiry = _appTokenExpiry;
    return token != null && expiry != null && expiry.isAfter(TimeRules.now().toUtc()) ? token : null;
  }

  /// 這次開 App 按登入拿到、還沒過期的 Google ID Token。
  String? get _usableIdToken {
    final token = _idToken, expiry = _idTokenExpiry;
    return token != null && (expiry == null || expiry.isAfter(TimeRules.now().toUtc())) ? token : null;
  }

  /// 開 App 時呼叫:讀回記住的帳號與通行證,並準備好 Google 登入(不跳任何畫面)。
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    try {
      final raw = await _storage.read(_keyUser);
      if (raw != null) {
        final m = (jsonDecode(raw) as Map).cast<String, Object?>();
        final user = SignedInUser(
            sub: m['sub']! as String,
            email: m['email']! as String,
            name: m['name'] as String?,
            photoUrl: m['photo'] as String?);
        // 通行證先讀回來再通知畫面:先通知的話,畫面會在讀到通行證前算出「登入已過期」。
        _appToken = await _storage.read(_keyToken);
        final exp = int.tryParse(await _storage.read(_keyTokenExpiry) ?? '');
        _appTokenExpiry = exp == null ? null : DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true);
        _setUser(user);
      }
      AppLog.info(_user != null ? 'auth.restored' : 'auth.restore_none', {'token': _appToken != null, 'state': state.name});
    } catch (e, st) {
      AppLog.error('auth.restore_failed', e, st);
    }
    await _initGoogle();
  }

  /// Google 登入套件準備好了沒有。開 App 時沒準備好(例如卡住超過時間),按登入時再試一次。
  bool _googleReady = false;

  /// 準備 Google 登入最多等多久:開 App 時在第一個畫面之前做,卡住的話 App 就停在啟動畫面。測試會改短。
  @visibleForTesting
  static Duration initTimeout = const Duration(seconds: 10);

  Future<void> _initGoogle() async {
    if (!_googleConfigured || _googleReady) return;
    try {
      await _signIn.initialize(serverClientId: Env.webClientId).timeout(initTimeout);
      _googleReady = true;
    } catch (e, st) {
      AppLog.error('auth.init_failed', e, st);
    }
  }

  void _setUser(SignedInUser? user) {
    _user = user;
    // 送出的診斷資料裡,出現帳號的顯示名稱(通常是本名)就遮蔽。
    AppLog.accountName = user?.name;
    notifyListeners();
  }

  static DateTime? _expiryOf(String jwt) {
    try {
      final body = jwt.split('.')[1];
      final json = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(body)))) as Map;
      return DateTime.fromMillisecondsSinceEpoch((json['exp'] as int) * 1000, isUtc: true);
    } catch (_) {
      return null;
    }
  }

  /// 使用者按下登入:選帳號 → 記住帳號 → 換通行證(連不上後端也算登入成功,之後要用時再換)。
  ///
  /// 後端不收這次拿到的 ID Token([SessionRefused]):Google 給的可能是登入前就存著的舊憑證(例如剛按了
  /// 「登出所有裝置」)。先讓 Google 登出、清掉它存著的憑證,下次按登入才會拿到新的;再往外丟,
  /// 不當成登入成功,畫面說明原因。
  Future<SignedInUser> signIn() async {
    if (!_googleConfigured) throw StateError('這個版本還沒設定 Google 登入');
    await init();
    await _initGoogle();
    final account = await _signIn.authenticate();
    final user = SignedInUser(sub: account.id, email: account.email, name: account.displayName, photoUrl: account.photoUrl);
    try {
      await checkAccount?.call(user);
    } on SignInBlocked {
      AppLog.warn('auth.blocked_while_signing_out');
      rethrow;
    } on AccountNotOwner {
      AppLog.warn('auth.not_owner');
      try {
        await _signIn.signOut();
      } catch (e) {
        AppLog.warn('auth.signout_failed', {'type': e.runtimeType.toString()});
      }
      rethrow;
    }
    await _storage.write(
        _keyUser, jsonEncode({'sub': user.sub, 'email': user.email, 'name': user.name, 'photo': user.photoUrl}));
    if (_user?.sub != user.sub) await _saveAppToken(null, null);
    _idToken = account.authentication.idToken;
    _idTokenExpiry = _idToken == null ? null : _expiryOf(_idToken!);
    _setUser(user);
    AppLog.info('auth.signed_in');
    try {
      await onAccountChosen?.call();
    } catch (e) {
      AppLog.warn('auth.account_check_failed', {'type': e.runtimeType.toString()});
    }
    try {
      await _exchange();
    } on SessionRefused {
      try {
        await _signIn.signOut();
      } catch (e) {
        AppLog.warn('auth.signout_failed', {'type': e.runtimeType.toString()});
      }
      rethrow;
    } catch (e) {
      AppLog.warn('auth.exchange_failed', {'type': e.runtimeType.toString()});
    }
    return user;
  }

  /// 讓 Google 登出最多等多久:它卡住的話,登出(與擋住畫面的清除、下次開 App 接著清)跟著卡住。
  /// 帳號與通行證是我們自己清的,等不到也照樣登出。測試會改短。
  @visibleForTesting
  static Duration signOutTimeout = const Duration(seconds: 10);

  Future<void> signOut() async {
    try {
      if (_googleConfigured) await _signIn.signOut().timeout(signOutTimeout);
    } catch (e) {
      AppLog.warn('auth.signout_failed', {'type': e.runtimeType.toString()});
    } finally {
      // 每一步各自保護:一步失敗(例如檔案寫不進去)不能讓其他步驟、尤其是「顯示成未登入」跟著沒做。
      for (final step in [() => _storage.write(_keyUser, null), () => _saveAppToken(null, null)]) {
        try {
          await step();
        } catch (e) {
          AppLog.warn('auth.signout_step_failed', {'type': e.runtimeType.toString()});
        }
      }
      _appToken = null;
      _appTokenExpiry = null;
      _idToken = null;
      _idTokenExpiry = null;
      _setUser(null);
      AppLog.info('auth.signed_out');
      try {
        await onSignedOut?.call();
      } catch (e) {
        AppLog.warn('auth.signout_cleanup_failed', {'type': e.runtimeType.toString()});
      }
    }
  }

  Future<void> _saveAppToken(String? token, int? expiresAt) async {
    _appToken = token;
    _appTokenExpiry = expiresAt == null ? null : DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000, isUtc: true);
    final values = {_keyToken: token, _keyTokenExpiry: expiresAt?.toString()};
    final storage = _storage;
    if (storage is AuthStorageAllAtOnce) {
      await (storage as AuthStorageAllAtOnce).writeAll(values);
    } else {
      for (final e in values.entries) {
        await storage.write(e.key, e.value);
      }
    }
  }

  /// 測試用:模擬「這次開 App 有按登入、手上有一張 ID Token」(真的登入要經過 Google 的畫面)。
  @visibleForTesting
  void debugSetIdToken(String idToken, DateTime expiry) {
    _idToken = idToken;
    _idTokenExpiry = expiry;
  }

  /// 用這次登入拿到的 ID Token 換通行證。ID Token 已經過期就沒辦法換,要使用者重新登入。
  Future<String> _exchange() async {
    final idToken = _usableIdToken;
    final fn = exchange;
    if (idToken == null || fn == null) throw const NotSignedIn();
    final ({String token, int expiresAt}) result;
    try {
      result = await fn(idToken);
    } on SessionRefused catch (e) {
      // 後端不收這張 ID Token(例如按了「登出所有裝置」,之前登入時拿到的都不算了):丟掉,
      // 畫面變成「登入已過期」,不要停在已登入、每個請求卻都失敗。
      if (identical(_idToken, idToken)) {
        _idToken = null;
        _idTokenExpiry = null;
      }
      AppLog.warn('auth.id_token_refused', {'code': e.code});
      notifyListeners();
      rethrow;
    }
    await _saveAppToken(result.token, result.expiresAt);
    AppLog.info('auth.session_created');
    return result.token;
  }

  /// 給後端的通行證。手上沒有(或快過期)就用這次登入的 ID Token 換一張;快過期但換不到時先用手上的。
  /// 完全拿不到就丟 NotSignedIn(這時 [state] 是 sessionExpired),呼叫端請使用者重新登入。
  /// **不會**自己跳任何畫面。
  Future<String> backendToken() async {
    if (_user == null) throw const NotSignedIn();
    final current = _validAppToken;
    final expiry = _appTokenExpiry;
    if (current != null && expiry!.isAfter(TimeRules.now().toUtc().add(const Duration(days: 1)))) return current;
    if (_usableIdToken == null) {
      if (current != null) return current;
      AppLog.warn('auth.session_expired');
      notifyListeners();
      throw const NotSignedIn();
    }
    try {
      return await _exchange();
    } catch (_) {
      // 換新的失敗(例如連不上後端),手上的還沒過期就先用。
      if (current != null) return current;
      rethrow;
    }
  }

  /// 後端在每日檢查的回應裡附了一張新的通行證(舊的發出一段時間了):換上新的。
  ///
  /// [forSub]:帶回這張通行證的那次檢查是替哪個帳號送的。檢查等伺服器醒來可能等很久,這段時間換了
  /// 別的帳號登入的話,這張不是現在這個帳號的,不換上。
  Future<void> renewBackendToken(String token, int expiresAt, {String? forSub}) async {
    if (_user == null || (forSub != null && _user!.sub != forSub)) return;
    await _saveAppToken(token, expiresAt);
    AppLog.info('auth.session_renewed');
  }

  /// 後端回 401(通行證無效或過期):丟掉,下次 backendToken() 會試著重換,換不到就要重新登入。
  ///
  /// [sent] 是被拒絕的那張。手上的已經不是它(請求送出後,每日檢查或重新登入換了新的)就不動:
  /// 晚回來的 401 只說舊的那張不能用,不能把新的也丟掉。
  Future<void> invalidateBackendToken([String? sent]) async {
    if (sent != null && sent != _appToken) {
      AppLog.info('auth.refusal_of_old_pass');
      return;
    }
    await _saveAppToken(null, null);
    notifyListeners();
  }

  AuthorizationRequestDetails _driveRequest(bool prompt) => AuthorizationRequestDetails(
      scopes: DriveScopes.all, userId: _user?.sub, email: _user?.email, promptIfUnauthorized: prompt);

  /// 雲端硬碟的存取權杖。interactive = true 時,沒有權限會跳出 Google 的授權畫面
  /// (只能在使用者按下按鈕時用);false 時沒有權限就丟 DriveNotAuthorized。
  /// 用記住的帳號(編號與 Email)指定要哪個帳號的授權,不需要先「自動登入」。
  Future<String> driveAccessToken({required bool interactive}) async {
    if (_user == null) throw const NotSignedIn();
    await init();
    final platform = GoogleSignInPlatform.instance;
    var tokens = await platform.clientAuthorizationTokensForScopes(
        ClientAuthorizationTokensForScopesParameters(request: _driveRequest(false)));
    if (tokens == null) {
      if (!interactive) throw const DriveNotAuthorized();
      tokens = await platform.clientAuthorizationTokensForScopes(
          ClientAuthorizationTokensForScopesParameters(request: _driveRequest(true)));
      if (tokens == null) throw const DriveNotAuthorized();
      AppLog.info('auth.drive_authorized');
    }
    return tokens.accessToken;
  }

  /// 雲端硬碟回 401 時呼叫:這張存取權杖已經失效,讓系統下次給新的。
  Future<void> dropDriveToken(String accessToken) async {
    await GoogleSignInPlatform.instance.clearAuthorizationToken(ClearAuthorizationTokenParams(accessToken: accessToken));
  }
}
