import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:mama_fufood/services/auth_service.dart';
import 'package:mama_fufood/services/drive_store.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _SignedIn implements AuthStorage {
  @override
  Future<String?> read(String key) async =>
      key == 'auth_user' ? jsonEncode({'sub': 'u1', 'email': 'u1@example.com', 'name': null, 'photo': null}) : null;

  @override
  Future<void> write(String key, String? value) async {}
}

/// 數要了幾次存取權杖;一張被清掉之後,系統給下一張。
class _CountingGoogle extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  int asked = 0;
  final cleared = <String>[];

  @override
  Future<void> init(InitParameters params) async {}

  @override
  Future<AuthenticationResults?>? attemptLightweightAuthentication(AttemptLightweightAuthenticationParameters p) =>
      Future.value(null);

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) => throw UnimplementedError();

  @override
  bool authorizationRequiresUserInteraction() => false;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
      ClientAuthorizationTokensForScopesParameters params) async {
    asked++;
    return ClientAuthorizationTokenData(accessToken: cleared.isEmpty ? 'drive' : 'drive-${cleared.length + 1}');
  }

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
          ServerAuthorizationTokensForScopesParameters params) async =>
      null;

  @override
  Future<void> clearAuthorizationToken(ClearAuthorizationTokenParams params) async => cleared.add(params.accessToken);

  @override
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}

/// 所有連線都連到這個測試自己的伺服器,不連 Google。
class _ToLocal extends HttpOverrides {
  _ToLocal(this.port);

  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) => super.createHttpClient(context)
    ..connectionFactory = (uri, _, _) => Socket.startConnect(InternetAddress.loopbackIPv4, port);
}

/// 一個 GoogleDriveStore(一輪同步、一次上傳)共用連線與存取權杖;放棄的請求要真的停下來。
/// 用真的本機伺服器測:假物件測不出連線有沒有共用、有沒有被關掉。
void main() {
  late HttpServer server;
  late GoogleDriveStore drive;
  late _CountingGoogle google;

  /// 每個請求是從手機的哪個連接埠來的(同一個連接埠 = 同一條連線)。
  final ports = <int>[];
  final tokens = <String?>[];

  /// 手機掛斷那個一直等不到回應的請求時完成。
  var hungUp = Completer<void>();

  const file = {'id': 'kept', 'name': 'a.jpg', 'size': '3', 'md5Checksum': 'abc', 'trashed': false};

  setUp(() async {
    google = _CountingGoogle();
    GoogleSignInPlatform.instance = google;
    final auth = AuthService(_SignedIn());
    await auth.init();
    drive = GoogleDriveStore(auth, interactive: false);
    ports.clear();
    tokens.clear();
    hungUp = Completer<void>();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      ports.add(request.connectionInfo!.remotePort);
      final token = request.headers.value(HttpHeaders.authorizationHeader);
      tokens.add(token);
      final id = request.uri.pathSegments.last;
      if (id == 'hang') {
        // 永遠不回應;手機掛斷時通知。
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.listen(null, onError: (Object _) {}, onDone: () {
          if (!hungUp.isCompleted) hungUp.complete();
          socket.destroy();
        });
        return;
      }
      final response = request.response..headers.contentType = ContentType.json;
      if (id == 'needs-new-token' && token == 'Bearer drive') {
        // 第一張權杖過期了。
        response
          ..statusCode = 401
          ..write(jsonEncode({
            'error': {
              'code': 401,
              'message': 'x',
              'errors': [
                {'reason': 'authError'}
              ]
            }
          }));
        return response.close();
      }
      final wanted = request.uri.queryParameters['fields']!.split(',');
      response.write(jsonEncode({
        for (final e in file.entries)
          if (wanted.contains(e.key)) e.key: e.value
      }));
      await response.close();
    });
  });

  tearDown(() => server.close(force: true));

  Future<T> local<T>(Future<T> Function() body) => HttpOverrides.runWithHttpOverrides(body, _ToLocal(server.port));

  test('同一個物件只要一次權杖、沿用同一條連線；權杖過期時換一次，新的也沿用', () async {
    for (var i = 0; i < 3; i++) {
      expect((await local(() => drive.metadata('kept')))!.md5, 'abc');
    }
    expect(google.asked, 1);
    expect(ports.toSet(), hasLength(1), reason: '不是每個請求都重新握手');

    expect((await local(() => drive.metadata('needs-new-token')))!.id, 'kept');
    expect(google.cleared, ['drive']);
    expect(google.asked, 2);
    await local(() => drive.metadata('kept'));
    expect(google.asked, 2, reason: '新的權杖也沿用');
    expect(tokens.last, 'Bearer drive-2');
  });

  test('同時送出的請求共用連線與權杖', () async {
    final found = await local(() => Future.wait([for (var i = 0; i < 4; i++) drive.metadata('kept')]));
    expect([for (final f in found) f!.id], ['kept', 'kept', 'kept', 'kept']);
    expect(google.asked, 1);
  });

  test('放棄的請求會真的停下來，不會之後才送到；下一個請求開新的連線', () async {
    drive.requestTimeout = const Duration(milliseconds: 300);
    await local(() => drive.metadata('kept'));
    await expectLater(local(() => drive.metadata('hang')), throwsA(isA<CloudError>()));
    await hungUp.future.timeout(const Duration(seconds: 5));
    await local(() => drive.metadata('kept'));
    expect(ports.last, isNot(ports.first));
  });
}
