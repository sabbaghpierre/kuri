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
    this.prerelease = false,
  });

  /// Changes whenever the published file changes.
  final String id;
  final Uri url;
  final String? version;
  final String? digest;
  final String assetName;
  final bool prerelease;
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
    // Rolling tags such as "continuous" are followed; versioned ones are not.
    final rolling = !tag.contains(RegExp(r'\d'));
    return (release, _gitHubInfo(owner, repo, release, rolling ? tag : null));
  }

  final repoMatch = RegExp(
    r'^(?:https://github\.com/)?([A-Za-z\d][\w-]*)/([\w.-]+?)(?:\.git)?/?$',
  ).firstMatch(target);
  if (repoMatch == null) return null;
  final owner = repoMatch[1]!, repo = repoMatch[2]!;
  final hasStable = await _gitHub('$owner/$repo/releases/latest') != null;
  final release = await _resolveGitHub(
    owner,
    repo,
    hasStable ? 'latest' : 'latest-all',
    asset ?? '*',
  );
  return (release, _gitHubInfo(owner, repo, release, null, asset));
}

String _gitHubInfo(
  String owner,
  String repo,
  Release release,
  String? tag, [
  String? asset,
]) {
  final track = tag ?? (release.prerelease ? 'latest-all' : 'latest');
  final pattern =
      asset ??
      release.assetName
          .replaceAll(_versionPattern, '*')
          .replaceAll(RegExp(r'\d{6,}'), '*');
  return 'gh-releases-zsync|$owner|$repo|$track|$pattern';
}

Future<Release> _resolveGitHub(
  String owner,
  String repo,
  String tag,
  String assetPattern,
) async {
  final releases = '$owner/$repo/releases';
  final Object? release;
  if (tag == 'latest-pre' || tag == 'latest-all') {
    final all = await _gitHub(releases) as List? ?? [];
    release = all
        .where((r) => tag == 'latest-all' || r['prerelease'] == true)
        .firstOrNull;
  } else {
    release = await _gitHub(
      tag == 'latest'
          ? '$releases/latest'
          : '$releases/tags/${Uri.encodeComponent(tag)}',
    );
  }
  if (release is! Map) {
    throw KuriException('no "$tag" release found for $owner/$repo');
  }

  final asset = _pickAsset(
    (release['assets'] as List).cast<Map<String, dynamic>>(),
    assetPattern.replaceFirst(RegExp(r'\.zsync$'), ''),
  );
  final tagName = release['tag_name'] as String;
  final digest = asset['digest'] as String?;
  return Release(
    id: digest ?? 'asset:${asset['id']}',
    url: Uri.parse(asset['browser_download_url'] as String),
    version: findVersion(tagName) ?? tagName,
    digest: digest,
    assetName: asset['name'] as String,
    prerelease: release['prerelease'] == true,
  );
}

Map<String, dynamic> _pickAsset(
  List<Map<String, dynamic>> assets,
  String pattern,
) {
  final glob = RegExp(
    '^${pattern.split('*').map(RegExp.escape).join('.*')}\$',
    caseSensitive: false,
  );
  String nameOf(Map<String, dynamic> asset) => asset['name'] as String;
  final images = assets.where(
    (a) => nameOf(a).toLowerCase().endsWith('.appimage'),
  );
  final matches = images.where((a) => glob.hasMatch(nameOf(a)));
  final arch = Abi.current() == Abi.linuxArm64 ? 'arm64' : 'x64';
  final exact = matches.where((a) => _archOf(nameOf(a)) == arch).toList();
  final candidates = exact.isNotEmpty
      ? exact
      : matches.where((a) => _archOf(nameOf(a)) == null).toList();

  if (candidates.length == 1) return candidates.single;
  if (images.isEmpty) throw KuriException('the release has no AppImage');
  final names = (candidates.isEmpty ? images : candidates)
      .map((a) => '\n  ${nameOf(a)}')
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

/// Returns the decoded response, or null when GitHub answers 404.
Future<Object?> _gitHub(String path) async {
  final token = Platform.environment['GITHUB_TOKEN'];
  final response = await _get(Uri.parse('https://api.github.com/repos/$path'), {
    if (token != null) 'authorization': 'Bearer $token',
  });
  final body = await utf8.decodeStream(response);
  if (response.statusCode == 200) return jsonDecode(body);
  if (response.statusCode == 404) return null;
  if (response.headers.value('x-ratelimit-remaining') == '0') {
    throw KuriException(
      'GitHub rate limit reached; try again later or set GITHUB_TOKEN',
    );
  }
  throw KuriException('GitHub returned HTTP ${response.statusCode}');
}

Future<HttpClientResponse> _get(
  Uri uri, [
  Map<String, String> headers = const {},
]) async {
  if (uri.scheme != 'https') throw KuriException('refusing non-HTTPS URL $uri');
  final request = await _client.getUrl(uri);
  headers.forEach(request.headers.set);
  return request.close();
}
