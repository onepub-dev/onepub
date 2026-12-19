import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:onepub/src/api/download_quota.dart';
import 'package:onepub/src/commands/doctor.dart';
import 'package:onepub/src/onepub_settings.dart';
import 'package:onepub/src/util/one_pub_token_store.dart';
import 'package:onepub/src/version/version.g.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../test_settings.dart';

void main() {
  const data = {
    'usedBytes': 800000000,
    'limitBytes': 1000000000,
    'resetAtUtc': '2026-12-17T13:00:00Z',
    'resetDisplay': '17 Dec 2026 08:00 America/New_York',
  };

  test('shows remaining bytes and distinguishes exhausted and uncapped', () {
    final quota = DownloadQuota.fromJson(data);
    expect(quota.details['Quota'], '1 GB');
    expect(quota.details['Used'], '800 MB (80.0%)');
    expect(quota.details['Remaining'], '200 MB');
    expect(quota.details['Resets'], data['resetDisplay']);
    expect(quota.details.containsKey('UTC'), isFalse);
    final full = DownloadQuota.fromJson({...data, 'usedBytes': 1000000000});
    expect(full.details['Remaining'], contains('quota exhausted'));
    final uncapped = DownloadQuota.fromJson({...data, 'limitBytes': 0});
    expect(uncapped.details['Quota'], 'Uncapped');
    expect(uncapped.details.containsKey('Remaining'), isFalse);
    expect(() => DownloadQuota.fromJson({...data, 'usedBytes': -1}),
        throwsFormatException);
  });

  for (final status in [200, 403, 404]) {
    test('doctor keeps reporting server health with quota HTTP $status',
        () async {
      final temp = Directory.systemTemp.createTempSync('doctor-quota-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final url = assertSafeOnePubTestUrl('http://127.0.0.1:${server.port}',
          source: 'doctor quota tests');
      final requests = <String>[];
      server.listen((request) async {
        requests.add(request.uri.path);
        final health = request.uri.path == '/api/status';
        expect(request.headers.value(HttpHeaders.authorizationHeader),
            health ? isNull : contains('synthetic-doctor-token'));
        request.response
          ..statusCode = health ? 200 : status
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(health
              ? {
                  'body': {
                    'message': 'Server healthy',
                    'version': packageVersion
                  }
                }
              : status == 200
                  ? {'body': data}
                  : {
                      'error': {'message': 'private server detail'}
                    }));
        await request.response.close();
      });
      final output = <String>[];
      await OnePubSettings.withPathTo(p.join(temp.path, 'settings'), () async {
        final settings = OnePubSettings.use()
          ..onepubUrl = url
          ..operatorEmail = 'doctor@example.test'
          ..organisationName = 'Example'
          ..obfuscatedOrganisationId = 'example';
        await settings.save();
        await OnePubTokenStore.withPathTo(p.join(temp.path, 'tokens'),
            () async {
          await OnePubTokenStore().addToken(
              onepubApiUrl: settings.onepubApiUrl.toString(),
              onepubToken: 'synthetic-doctor-token');
          final code = await runZoned(DoctorCommand().run,
              zoneSpecification: ZoneSpecification(
                  print: (_, __, ___, line) => output.add(line)));
          expect(code, 0);
        });
      });
      expect(requests, ['/api/organisation/download-quota', '/api/status']);
      final report = output.join('\n');
      expect(output, contains('Checking server status...'));
      expect(report, contains('Server healthy'));
      if (status == 200) {
        expect(report, contains(data['resetDisplay']));
        expect(report, isNot(contains('13:00 UTC')));
      }
      expect(report, contains(status == 200 ? '200 MB' : 'quota unavailable'));
      expect(report, isNot(contains('private server detail')));
      expect(report, isNot(contains('synthetic-doctor-token')));
    });
  }
}
