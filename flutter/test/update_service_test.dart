import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cliphist/update/update_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('UpdateService.compareVersions', () {
    test('compares numeric segments instead of lexically', () {
      expect(UpdateService.compareVersions('2.10.0', '2.9.9'), greaterThan(0));
      expect(UpdateService.compareVersions('2.0.7', '2.0.7'), 0);
      expect(UpdateService.compareVersions('2.0', '2.0.0'), 0);
    });

    test('normalizes tags and build metadata', () {
      expect(
        UpdateService.compareVersions('v2.0.8', '2.0.7+42'),
        greaterThan(0),
      );
      expect(UpdateService.normalizeVersion(' V2.0.7+18 '), '2.0.7');
    });

    test('orders prereleases below stable releases', () {
      expect(
        UpdateService.compareVersions('2.1.0-beta.2', '2.1.0'),
        lessThan(0),
      );
      expect(
        UpdateService.compareVersions('2.1.0-beta.10', '2.1.0-beta.2'),
        greaterThan(0),
      );
    });
  });

  group('UpdateService HTTP behavior', () {
    test('sends required headers and parses a valid release', () async {
      String? accept;
      String? userAgent;
      final endpoint = await _TestEndpoint.bind((request) {
        accept = request.headers.value(HttpHeaders.acceptHeader);
        userAgent = request.headers.value(HttpHeaders.userAgentHeader);
        unawaited(
          _respond(
            request,
            HttpStatus.ok,
            jsonEncode({
              'tag_name': 'v2.1.0',
              'html_url':
                  'https://github.com/Wind134/cliphist/releases/tag/v2.1.0',
            }),
          ),
        );
      });
      addTearDown(endpoint.close);

      final result = await UpdateService(
        latestReleaseApi: endpoint.uri,
      ).check(currentVersion: '2.0.7');

      expect(result.phase, UpdatePhase.available);
      expect(result.latestVersion, '2.1.0');
      expect(accept, 'application/vnd.github+json');
      expect(userAgent, 'MyClipHist/2.0.7');
    });

    test('turns a non-success response into a failed state', () async {
      final endpoint = await _TestEndpoint.bind((request) {
        unawaited(
          _respond(request, HttpStatus.tooManyRequests, 'rate limited'),
        );
      });
      addTearDown(endpoint.close);

      final result = await UpdateService(
        latestReleaseApi: endpoint.uri,
      ).check(currentVersion: '2.0.7');

      expect(result.phase, UpdatePhase.failed);
      expect(result.errorMessage, contains('429'));
    });

    test('rejects oversized responses', () async {
      final endpoint = await _TestEndpoint.bind((request) {
        unawaited(_respond(request, HttpStatus.ok, 'x' * (1024 * 1024 + 1)));
      });
      addTearDown(endpoint.close);

      final result = await UpdateService(
        latestReleaseApi: endpoint.uri,
      ).check(currentVersion: '2.0.7');

      expect(result.phase, UpdatePhase.failed);
      expect(result.errorMessage, contains('大小限制'));
    });

    test('parses installer assets for Windows and macOS', () async {
      final endpoint = await _TestEndpoint.bind((request) {
        unawaited(
          _respond(
            request,
            HttpStatus.ok,
            jsonEncode({
              'tag_name': 'v2.1.0',
              'html_url':
                  'https://github.com/Wind134/cliphist/releases/tag/v2.1.0',
              'assets': [
                {
                  'name': 'cliphist-2.1.0.msix',
                  'browser_download_url':
                      'https://github.com/Wind134/cliphist/releases/download/v2.1.0/cliphist-2.1.0.msix',
                },
                {
                  'name': 'my-cliphist-2.1.0-windows-setup.exe',
                  'browser_download_url':
                      'https://github.com/Wind134/cliphist/releases/download/v2.1.0/my-cliphist-2.1.0-windows-setup.exe',
                },
                {
                  'name': 'my-cliphist-2.1.0.dmg',
                  'browser_download_url':
                      'https://github.com/Wind134/cliphist/releases/download/v2.1.0/my-cliphist-2.1.0.dmg',
                },
                {
                  'name': 'checksums.sha256',
                  'browser_download_url':
                      'https://github.com/Wind134/cliphist/releases/download/v2.1.0/checksums.sha256',
                },
              ],
            }),
          ),
        );
      });
      addTearDown(endpoint.close);

      final windows = await UpdateService(
        latestReleaseApi: endpoint.uri,
      ).check(currentVersion: '2.0.10', operatingSystem: 'windows');
      expect(windows.installer?.name, 'my-cliphist-2.1.0-windows-setup.exe');
      expect(
        windows.installer?.checksumUrl?.toString(),
        'https://github.com/Wind134/cliphist/releases/download/v2.1.0/checksums.sha256',
      );
      expect(windows.canInstallInApp, isTrue);

      final mac = await UpdateService(
        latestReleaseApi: endpoint.uri,
      ).check(currentVersion: '2.0.10', operatingSystem: 'macos');
      expect(mac.installer?.name, 'my-cliphist-2.1.0.dmg');
      expect(mac.canInstallInApp, isTrue);

      final linux = await UpdateService(
        latestReleaseApi: endpoint.uri,
      ).check(currentVersion: '2.0.10', operatingSystem: 'linux');
      expect(linux.installer, isNull);
    });

    test('reports a response timeout', () async {
      final endpoint = await _TestEndpoint.bind((request) {
        unawaited(_respondAfterDelay(request));
      });
      addTearDown(endpoint.close);

      final result = await UpdateService(
        latestReleaseApi: endpoint.uri,
        timeout: const Duration(milliseconds: 20),
      ).check(currentVersion: '2.0.7');

      expect(result.phase, UpdatePhase.failed);
      expect(result.errorMessage, contains('超时'));
    });

    test('applies one total deadline to a trickle response', () async {
      final endpoint = await _TestEndpoint.bind((request) {
        unawaited(_respondAsTrickle(request));
      });
      addTearDown(endpoint.close);

      final result = await UpdateService(
        latestReleaseApi: endpoint.uri,
        timeout: const Duration(milliseconds: 40),
      ).check(currentVersion: '2.0.7');

      expect(result.phase, UpdatePhase.failed);
      expect(result.errorMessage, contains('超时'));
    });
  });

  group('UpdateService.pickInstaller', () {
    const github = 'https://github.com/Wind134/cliphist/releases/download/v2.1.0';
    final assets = [
      {
        'name': 'notes.txt',
        'browser_download_url': '$github/notes.txt',
      },
      {
        'name': 'app.msix',
        'browser_download_url': '$github/app.msix',
      },
      {
        'name': 'my-cliphist-2.1.0-windows-setup.exe',
        'browser_download_url':
            '$github/my-cliphist-2.1.0-windows-setup.exe',
      },
      {
        'name': 'My ClipHist.dmg',
        'browser_download_url': '$github/My%20ClipHist.dmg',
      },
    ];

    test('prefers a Windows setup exe over msix', () {
      final picked = UpdateService.pickInstaller(assets, 'windows');
      expect(picked?.name, 'my-cliphist-2.1.0-windows-setup.exe');
    });

    test('picks a dmg on macOS', () {
      final picked = UpdateService.pickInstaller(assets, 'macos');
      expect(picked?.name, 'My ClipHist.dmg');
    });

    test('returns null on Linux', () {
      expect(UpdateService.pickInstaller(assets, 'linux'), isNull);
    });

    test('rejects non-GitHub download URLs', () {
      final picked = UpdateService.pickInstaller([
        {
          'name': 'setup.exe',
          'browser_download_url': 'https://evil.example/setup.exe',
        },
      ], 'windows');
      expect(picked, isNull);
    });

    test('rejects another GitHub repo', () {
      final picked = UpdateService.pickInstaller([
        {
          'name': 'setup.exe',
          'browser_download_url':
              'https://github.com/other/repo/releases/download/v1/setup.exe',
        },
      ], 'windows');
      expect(picked, isNull);
    });

    test('ignores a Windows exe that is not a setup installer', () {
      final picked = UpdateService.pickInstaller([
        {
          'name': 'helper.exe',
          'browser_download_url': '$github/helper.exe',
        },
      ], 'windows');
      expect(picked, isNull);
    });
  });

  group('UpdateService SHA256 verification', () {
    test('parses checksums.sha256 with subdirs, Windows paths, and comments', () {
      final sumA = 'a' * 64;
      final sumB = 'B' * 64;
      final parsed = UpdateService.parseSha256Sums(
        '\uFEFF# comment\n'
        '\n'
        '$sumA  ./my-cliphist-windows-x64-setup/2.6.0+111/cliphist-2.6.0+111-windows-setup.exe\n'
        '$sumB *dist\\macos\\ClipHist.dmg\n'
        'invalid line\n',
      );
      expect(parsed['cliphist-2.6.0+111-windows-setup.exe'], sumA);
      expect(parsed['cliphist.dmg'], sumB.toLowerCase());
    });

    test('downloads and keeps installer when SHA256 matches', () async {
      final payload = utf8.encode('installer-binary-content');
      final digest = sha256.convert(payload).toString();
      final tempDir = Directory.systemTemp.createTempSync('cliphist_upd_ok_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final endpoint = await _TestEndpoint.bind((request) {
        if (request.uri.path == '/checksums.sha256') {
          unawaited(
            _respondText(
              request,
              HttpStatus.ok,
              '$digest  ./win/setup.exe\n',
            ),
          );
          return;
        }
        request.response
          ..statusCode = HttpStatus.ok
          ..add(payload);
        unawaited(request.response.close());
      });
      addTearDown(endpoint.close);

      final base = Uri.parse('http://${endpoint.uri.host}:${endpoint.uri.port}');
      final file = await UpdateService(allowLoopbackDownloads: true)
          .downloadInstaller(
            installer: UpdateInstaller(
              name: 'setup.exe',
              url: base.resolve('/setup.exe'),
              checksumUrl: base.resolve('/checksums.sha256'),
            ),
            version: '2.6.1',
            directory: tempDir,
          );
      expect(file.existsSync(), isTrue);
      expect(file.readAsBytesSync(), payload);
    });

    test('deletes file and throws when SHA256 mismatches', () async {
      final payload = utf8.encode('tampered-installer');
      final wrongDigest = '0' * 64;
      final tempDir = Directory.systemTemp.createTempSync('cliphist_upd_bad_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final endpoint = await _TestEndpoint.bind((request) {
        if (request.uri.path == '/checksums.sha256') {
          unawaited(
            _respondText(request, HttpStatus.ok, '$wrongDigest  setup.exe\n'),
          );
          return;
        }
        request.response
          ..statusCode = HttpStatus.ok
          ..add(payload);
        unawaited(request.response.close());
      });
      addTearDown(endpoint.close);

      final base = Uri.parse('http://${endpoint.uri.host}:${endpoint.uri.port}');
      await expectLater(
        UpdateService(allowLoopbackDownloads: true).downloadInstaller(
          installer: UpdateInstaller(
            name: 'setup.exe',
            url: base.resolve('/setup.exe'),
            checksumUrl: base.resolve('/checksums.sha256'),
          ),
          version: '2.6.1',
          directory: tempDir,
        ),
        throwsA(isA<FormatException>()),
      );
      expect(tempDir.listSync(), isEmpty);
    });

    test('refuses download when checksumUrl is missing', () async {
      await expectLater(
        UpdateService().downloadInstaller(
          installer: UpdateInstaller(
            name: 'setup.exe',
            url: Uri.parse(
              'https://github.com/Wind134/cliphist/releases/download/v2.6.1/setup.exe',
            ),
          ),
          version: '2.6.1',
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('refuses before downloading installer when checksum entry is missing', () async {
      var installerRequested = false;
      final endpoint = await _TestEndpoint.bind((request) {
        if (request.uri.path == '/checksums.sha256') {
          unawaited(
            _respondText(
              request,
              HttpStatus.ok,
              '${'a' * 64}  other-file.dmg\n',
            ),
          );
          return;
        }
        installerRequested = true;
        unawaited(_respondText(request, HttpStatus.ok, 'should-not-download'));
      });
      addTearDown(endpoint.close);

      final base = Uri.parse('http://${endpoint.uri.host}:${endpoint.uri.port}');
      await expectLater(
        UpdateService(allowLoopbackDownloads: true).downloadInstaller(
          installer: UpdateInstaller(
            name: 'setup.exe',
            url: base.resolve('/setup.exe'),
            checksumUrl: base.resolve('/checksums.sha256'),
          ),
          version: '2.6.1',
        ),
        throwsA(isA<FormatException>()),
      );
      expect(installerRequested, isFalse);
    });
  });
}

Future<void> _respondText(HttpRequest request, int status, String body) async {
  request.response
    ..statusCode = status
    ..headers.contentType = ContentType.text
    ..write(body);
  await request.response.close();
}

Future<void> _respond(HttpRequest request, int status, String body) async {
  request.response
    ..statusCode = status
    ..headers.contentType = ContentType.json
    ..write(body);
  await request.response.close();
}

Future<void> _respondAfterDelay(HttpRequest request) async {
  await Future<void>.delayed(const Duration(milliseconds: 100));
  try {
    await _respond(request, HttpStatus.ok, '{}');
  } on HttpException {
    // The client intentionally timed out and closed first.
  }
}

Future<void> _respondAsTrickle(HttpRequest request) async {
  request.response
    ..statusCode = HttpStatus.ok
    ..headers.contentType = ContentType.json;
  try {
    for (var i = 0; i < 20; i++) {
      request.response.write(' ');
      await request.response.flush();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await request.response.close();
  } on HttpException {
    // The client intentionally cancels the body subscription at its deadline.
  }
}

class _TestEndpoint {
  _TestEndpoint(this._server, this._subscription);

  final HttpServer _server;
  final StreamSubscription<HttpRequest> _subscription;

  Uri get uri =>
      Uri.parse('http://${_server.address.host}:${_server.port}/latest');

  static Future<_TestEndpoint> bind(void Function(HttpRequest) handler) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _TestEndpoint(server, server.listen(handler));
  }

  Future<void> close() async {
    await _subscription.cancel();
    await _server.close(force: true);
  }
}
