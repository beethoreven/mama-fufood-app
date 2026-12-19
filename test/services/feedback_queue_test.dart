import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/api_client.dart';
import 'package:mama_fufood/services/diagnostics.dart';
import 'package:mama_fufood/services/feedback_service.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _QuietGoogle extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  @override
  Future<void> init(InitParameters params) async {}

  @override
  Future<AuthenticationResults?>? attemptLightweightAuthentication(AttemptLightweightAuthenticationParameters params) =>
      Future.value(null);

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) => throw UnimplementedError();

  @override
  bool authorizationRequiresUserInteraction() => false;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
          ClientAuthorizationTokensForScopesParameters params) async =>
      null;

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
          ServerAuthorizationTokensForScopesParameters params) async =>
      null;

  @override
  Future<void> clearAuthorizationToken(ClearAuthorizationTokenParams params) async {}

  @override
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}

void main() {
  setUp(() => GoogleSignInPlatform.instance = _QuietGoogle());

  test('待送的意見回饋只用寫它的帳號送出;登出時整個清單丟掉', () async {
    final dir = Directory.systemTemp.createTempSync('mff_feedback_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);
    final queue = Directory('${dir.path}/feedback_queue');
    List<String> queued() => queue.existsSync() ? [for (final f in queue.listSync()) f.path.split('/').last] : [];

    var online = false;
    final sent = <(String?, String)>[];
    final client = MockClient((req) async {
      if (!online) throw const SocketException('offline');
      final id = (jsonDecode(req.body) as Map)['id'] as String;
      sent.add((req.headers['Authorization'], id));
      return http.Response(jsonEncode({'id': id}), 200);
    });

    /// 用 [sub] 登入著開 App(手機記得的帳號與通行證)。
    Future<Services> startAs(String sub) async {
      final storage = StoreAuthStorage(store, passDir: dir.path);
      await storage.write('auth_user', jsonEncode({'sub': sub, 'email': '$sub@example.com', 'name': null, 'photo': null}));
      await storage.writeAll({
        'auth_app_token': 'mff1.$sub',
        'auth_app_token_exp': '${DateTime.now().toUtc().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}',
      });
      final services = Services.forTest(
        store: store,
        diagnostics: Diagnostics(store)..noBackupDir = dir.path,
        package: PackageInfo(appName: 'x', packageName: 'x', version: '3.6.0', buildNumber: '3060'),
        passDir: dir.path,
        api: (auth) => ApiClient(auth, baseUrl: 'https://backend.test/mama-fufood', client: client),
      );
      await services.auth.init();
      return services;
    }

    /// [sub] 寫的(prepare() 記下寫的時候登入的是誰)。
    FeedbackDraft draft(String id, String sub) => FeedbackDraft(
        kind: FeedbackKind.suggestion, description: id, body: {'id': id, 'kind': 'suggestion'}, items: const [], sub: sub);

    // A 沒網路時寫了一則,接著 B 登入(中間沒登出:重新登入時選了別的帳號)。
    var a = await startAs('a');
    expect((await a.feedback.submit(draft('from-a', 'a'))).sent, isFalse);
    expect(queued(), ['from-a.json']);
    online = true;
    final b = await startAs('b');
    await b.feedback.retryQueued();
    expect(sent, isEmpty, reason: 'A 的意見回饋不能用 B 的 Email 送出');
    expect(queued(), isEmpty);

    // B 自己的照樣用 B 送出。
    online = false;
    expect((await b.feedback.submit(draft('from-b', 'b'))).sent, isFalse);
    online = true;
    await b.feedback.retryQueued();
    expect(sent, [('Bearer mff1.b', 'from-b')]);

    // 登出時留著的,跟著帳號一起丟掉。
    online = false;
    expect((await b.feedback.submit(draft('left-by-b', 'b'))).sent, isFalse);
    expect(queued(), ['left-by-b.json']);
    await b.auth.signOut();
    expect(queued(), isEmpty);

    // 3.6.0 以前放進來、沒記帳號的:不知道是誰的,不送。
    queue.createSync(recursive: true);
    File('${queue.path}/old.json').writeAsStringSync(
        jsonEncode({'queued_at': DateTime.now().millisecondsSinceEpoch, 'body': {'id': 'old', 'kind': 'suggestion'}}));
    online = true;
    a = await startAs('a');
    await a.feedback.retryQueued();
    expect(sent, hasLength(1));
    expect(queued(), isEmpty);
  });
}
