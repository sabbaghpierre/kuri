import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'common.dart';

/// A downloadable build found at an update source.
class Release {
  Release({
    required this.id,
    required this.url,
    this.version,
    this.digest,
    this.assetName = '',
  });

  /// Changes whenever the published file changes.
  final String id;
  final Uri url;
  final String? version;
  final String? digest;
  final String assetName;
}

final _client = HttpClient()
  ..userAgent = 'kuri'
  ..connectionTimeout = const Duration(seconds: 20);

void closeClient() => _client.close(force: true);

final _versionPattern = RegExp(
  r'\d+(?:\.\d+)+(?:[-.]?(?:alpha|beta|rc|pre)[.-]?\d*)?',
  caseSensitive: false,
);

String? findVersion(String text) => _versionPattern.stringMatch(text);

/// Finds the build described by an AppImage update information string.
Future<Release> resolve(String updateInfo) => switch (updateInfo.split('|')) {
  ['gh-releases-zsync', final owner, final repo, final tag, final asset] =>
    _resolveGitHub(owner, repo, tag, asset),
  ['zsync', final url] => _resolveZsync(Uri.parse(url)),
  _ => throw KuriException('unsupported update source: $updateInfo'),
};

/// Resolves a GitHub `owner/repo`, repository URL or release asset URL.
/// Returns null when [target] is none of these.
Future<(Release, String updateInfo)?> resolveGitHubTarget(
  String target, {
  String? asset,
}) async {
  final assetUrl = RegExp(
    r'^https://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/([^/]+)$',
  ).firstMatch(target);
  if (assetUrl != null) {
    final [owner, repo, tag, name] = assetUrl
        .groups([1, 2, 3, 4])
        .map((group) => Uri.decodeComponent(group!))
        .toList();
    final release = await _resolveGitHub(owner, repo, tag, name);
    final String track;
    if (!tag.contains(RegExp(r'\d'))) {
      track = tag; // A rolling tag such as "continuous".
    } else if (tag.contains(
      RegExp('alpha|beta|rc|pre', caseSensitive: false),
    )) {
      track = 'latest-all';
    } else {
      track = await _defaultTrack(owner, repo);
    }
    return (release, _gitHubInfo(owner, repo, track, _patternFor(release)));
  }

  final repoMatch = RegExp(
    r'^(?:https://github\.com/)?([A-Za-z\d][\w-]*)/([\w.-]+?)(?:\.git)?/?$',
  ).firstMatch(target);
  if (repoMatch == null) return null;
  final owner = repoMatch[1]!, repo = repoMatch[2]!;
  final track = await _defaultTrack(owner, repo);
  final release = await _resolveGitHub(owner, repo, track, asset ?? '*');
  return (
    release,
    _gitHubInfo(owner, repo, track, asset ?? _patternFor(release)),
  );
}

String _gitHubInfo(String owner, String repo, String track, String pattern) =>
    'gh-releases-zsync|$owner|$repo|$track|$pattern';

/// Turns `App-1.2.3.AppImage` into `App-*.AppImage`.
String _patternFor(Release release) => release.assetName
    .replaceAll(_versionPattern, '*')
    .replaceAll(RegExp(r'\d{6,}'), '*');

/// Follows stable releases, or all of them if the project has no stable one.
Future<String> _defaultTrack(String owner, String repo) async =>
    await _latestStableTag(owner, repo) == null ? 'latest-all' : 'latest';

// GitHub's API allows only 60 anonymous requests per hour and IP address, so
// releases are read from the public web pages instead.

Future<Release> _resolveGitHub(
  String owner,
  String repo,
  String track,
  String assetPattern,
) async {
  final tag = switch (track) {
    'latest' => await _latestStableTag(owner, repo),
    'latest-all' || 'latest-pre' => await _newestTag(owner, repo),
    _ => track,
  };
  final page = tag == null
      ? null
      : await _gitHubPage(
          '$owner/$repo/releases/expanded_assets/${Uri.encodeComponent(tag)}',
        );
  if (tag == null || page == null) {
    throw KuriException('no "$track" release found for $owner/$repo');
  }

  final version = findVersion(tag) ?? tag;
  final assets = <Release>[];
  for (final row in page.split('<li').skip(1)) {
    final path = RegExp('href="(/[^"]+/releases/download/[^"]+)"')
        .firstMatch(row)?[1];
    if (path == null) continue;
    final url = Uri.parse('https://github.com$path');
    final digest = RegExp('sha256:[0-9a-f]{64}').stringMatch(row);
    final date = RegExp('datetime="([^"]+)"').firstMatch(row)?[1];
    assets.add(
      Release(
        id: digest ?? '$url $date',
        url: url,
        version: version,
        digest: digest,
        assetName: url.pathSegments.last,
      ),
    );
  }
  return _pickAsset(assets, assetPattern.replaceFirst(RegExp(r'\.zsync$'), ''));
}

Future<String?> _latestStableTag(String owner, String repo) async {
  final response = await _get(
    Uri.parse('https://github.com/$owner/$repo/releases/latest'),
  );
  await response.drain<void>();
  // Redirects to the release, or to the release list when there is no stable.
  return _tagIn(response.redirects.lastOrNull?.location.toString() ?? '');
}

Future<String?> _newestTag(String owner, String repo) async =>
    _tagIn(await _gitHubPage('$owner/$repo/releases.atom') ?? '');

String? _tagIn(String text) {
  final tag = RegExp('/releases/tag/([^"?#]+)').firstMatch(text)?[1];
  return tag == null ? null : Uri.decodeComponent(tag);
}

/// Returns the page, or null when it does not exist.
Future<String?> _gitHubPage(String path) async {
  final response = await _get(Uri.parse('https://github.com/$path'));
  if (response.statusCode == 404) return null;
  if (response.statusCode != 200) {
    throw KuriException('GitHub returned HTTP ${response.statusCode}');
  }
  return utf8.decodeStream(response);
}

Release _pickAsset(List<Release> assets, String pattern) {
  final glob = RegExp(
    '^${pattern.split('*').map(RegExp.escape).join('.*')}\$',
    caseSensitive: false,
  );
  final images = assets.where(
    (a) => a.assetName.toLowerCase().endsWith('.appimage'),
  );
  final matches = images.where((a) => glob.hasMatch(a.assetName));
  final arch = Abi.current() == Abi.linuxArm64 ? 'arm64' : 'x64';
  final exact = matches.where((a) => _archOf(a.assetName) == arch).toList();
  final candidates = exact.isNotEmpty
      ? exact
      : matches.where((a) => _archOf(a.assetName) == null).toList();

  if (candidates.length == 1) return candidates.single;
  if (images.isEmpty) throw KuriException('the release has no AppImage');
  final names = (candidates.isEmpty ? images : candidates)
      .map((a) => '\n  ${a.assetName}')
      .join();
  throw KuriException(
    candidates.isEmpty
        ? 'no AppImage matches "$pattern" on $arch; the release has:$names'
        : 'several AppImages match; choose one with --asset:$names',
  );
}

String? _archOf(String name) {
  final lower = name.toLowerCase();
  if (lower.contains(RegExp('x86[_-]64|amd64|x64'))) return 'x64';
  if (lower.contains(RegExp('aarch64|arm64|armv8'))) return 'arm64';
  if (lower.contains(RegExp(r'arm(v?[67]|hf)|i[3-6]86|ia32|x86|riscv|ppc64'))) {
    return 'other';
  }
  return null;
}

/// Reads the text header of a .zsync file, which describes the full build.
Future<Release> _resolveZsync(Uri uri) async {
  final response = await _get(uri);
  if (response.statusCode != 200) {
    throw KuriException('$uri returned HTTP ${response.statusCode}');
  }
  var text = '';
  await for (final chunk in response) {
    text += latin1.decode(chunk);
    if (text.contains('\n\n') || text.length > 65536) break;
  }
  final header = {
    for (final line in text.split('\n\n').first.split('\n'))
      if (line.contains(': '))
        line.substring(0, line.indexOf(': ')): line
            .substring(line.indexOf(': ') + 2)
            .trim(),
  };
  final url = header['URL'], sha1 = header['SHA-1'];
  if (url == null || sha1 == null) {
    throw KuriException('$uri is not a valid zsync file');
  }
  final digest = 'sha1:${sha1.toLowerCase()}';
  return Release(
    id: digest,
    url: uri.resolve(url),
    version: findVersion(header['Filename'] ?? url),
    digest: digest,
  );
}

Future<void> download(Release release, File destination) async {
  final response = await _get(release.url);
  if (response.statusCode != 200) {
    throw KuriException('${release.url} returned HTTP ${response.statusCode}');
  }
  final total = response.contentLength;
  var received = 0, shown = -1;
  await response
      .map((chunk) {
        received += chunk.length;
        final percent = total > 0 ? received * 100 ~/ total : 0;
        if (stdout.hasTerminal && percent != shown) {
          stdout.write('\rDownloading… $percent%');
          shown = percent;
        }
        return chunk;
      })
      .pipe(destination.openWrite());
  if (stdout.hasTerminal) stdout.write('\r\x1b[K');

  final expected = release.digest;
  if (expected != null &&
      await digestOf(destination, expected.split(':').first) != expected) {
    throw KuriException('checksum mismatch for ${release.url}');
  }
}

Future<HttpClientResponse> _get(Uri uri) async {
  if (uri.scheme != 'https') throw KuriException('refusing non-HTTPS URL $uri');
  final request = await _client.getUrl(uri);
  return request.close();
}
