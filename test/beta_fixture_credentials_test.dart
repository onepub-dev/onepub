import 'dart:io';

import 'package:onepub/src/util/one_pub_token_store.dart';
import 'package:test/test.dart';

import '../tool/beta_fixture_credentials.dart';

void main() {
  test('issues an assessment pair without exposing credentials on failure',
      () async {
    const secret = 'synthetic-private-canary';
    const token = 'synthetic-cli-token';
    const refresh = 'synthetic-refresh-token';
    final calls = <String>[];
    final result = await issueBetaAssessmentCredentials(
      'https://beta.onepub.dev',
      'onepub_staging_test_rehearsal',
      readSecret: () async => secret,
      exchange: (path, fields) async {
        calls.add(path);
        if (path.endsWith('/token')) {
          expect(fields['client_secret'], secret);
          return {'access_token': 'synthetic-access', 'scope': 'test:fixtures'};
        }
        expect(fields['access_token'], 'synthetic-access');
        return {
          'organisationName': 'onepub_staging_test_rehearsal',
          'obfuscatedId': 'fixture_org',
          'onepubToken': token,
          'testFixtureRefreshToken': refresh,
          'testFixtureScopes': 'test:fixtures',
        };
      },
    );
    expect(calls, [
      '/api/provisioning/oauth/token',
      '/api/scim/v2/TestOrganisations',
    ]);
    expect(result['onepubToken'], token);
    expect(result['obfuscatedId'], 'fixture_org');
    expect(result['refreshToken'], refresh);
    final directory = Directory.systemTemp.createTempSync('beta-token-test-');
    addTearDown(() => directory.deleteSync(recursive: true));
    await storeAssessmentToken(
        directory.path, 'https://beta.onepub.dev', 'fixture_org', token);
    await OnePubTokenStore.withPathTo(directory.path, () async {
      final credential = (await OnePubTokenStore().credentials).single;
      expect(credential.url.path, '/api/fixture_org/');
      expect(credential.token, token);
    });
    await expectLater(
      issueBetaAssessmentCredentials(
        'https://beta.onepub.dev',
        'onepub_staging_test_rehearsal',
        readSecret: () async => secret,
        exchange: (_, __) async => throw StateError(secret),
      ),
      throwsA(isA<BetaFixtureCredentialFailure>()
          .having((failure) => failure.stage, 'stage', 'authentication')
          .having((failure) => failure.action, 'activation command',
              contains('sudo /opt/onepub/op-enable-test-endpoint'))
          .having((failure) => failure.action, 'registration command',
              contains('op-update-provisioning-oauth.dart gcp-beta'))
          .having((failure) => failure.action, 'safe action',
              isNot(contains(secret)))),
    );
  });

  test('distinguishes an organisation setup failure without leaking data',
      () async {
    const secret = 'synthetic-private-canary';
    await expectLater(
      issueBetaAssessmentCredentials(
        'https://beta.onepub.dev',
        'onepub_staging_test_rehearsal',
        readSecret: () async => secret,
        exchange: (path, _) async {
          if (path.endsWith('/token')) {
            return {
              'access_token': 'synthetic-access',
              'scope': 'test:fixtures'
            };
          }
          throw StateError(secret);
        },
      ),
      throwsA(isA<BetaFixtureCredentialFailure>()
          .having((failure) => failure.stage, 'stage', 'organisation')
          .having((failure) => failure.action, 'safe action',
              isNot(contains(secret)))),
    );
  });
}
