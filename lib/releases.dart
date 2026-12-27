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
    this.size,
    this.assetName = '',
  });

  /// Changes whenever the published file changes.
  final String id;
  final Uri url;
  final String? version;
  final String? digest;
  final int? size;
  final String assetName;
}

final _client = HttpClient()
  ..userAgent = 'kuri'
  ..connectionTimeout = const Duration(seconds: 20);

void closeClient() => _client.close(force: true);

final _arch = Abi.current() == Abi.linuxArm64 ? 'arm64' : 'x64';

final _versionPattern = RegExp(
  r'\d+(?:\.\d+)+(?:[-.]?(?:alpha|beta|rc|pre)[.-]?\d*|-\d{1,2}(?!\w))?',
  caseSensitive: false,
);

String? findVersion(String text) => _versionPattern.stringMatch(text);

/// Finds the build described by an update source: AppImage update information,
/// or Kuri's own `link|<url>` and `page|<url>|<file pattern>`.
Future<Release> resolve(String updateInfo) => switch (updateInfo.split('|')) {
  ['gh-releases-zsync', final owner, final repo, final tag, final asset] =>
    _resolveGitHub(owner, repo, tag, asset),
  ['zsync', final url] => _resolveZsync(Uri.parse(url)),
  ['link', final url] => _resolveLink(Uri.parse(url)),
  ['page', final url, final asset] => _resolvePage(Uri.parse(url), asset),
  _ => throw KuriException('unsupported update source: $updateInfo'),
};

/// Finds the build that [target] points to, and the source of its updates.
/// The source is null for a link to one fixed version.
Future<(Release, String? updateInfo)> resolveTarget(
  String target, {
  String? asset,
}) async {
  final gitHub = await _resolveGitHubTarget(target, asset: asset);
  if (gitHub != null) return gitHub;
  if (!target.startsWith('https://')) {
    throw KuriException('"$target" is not a file, https URL or owner/repo');
  }

  final uri = Uri.parse(target);
  if (uri.path.endsWith('.zsync')) {
    return (await _resolveZsync(uri), 'zsync|$target');
  }
  final link = await _resolveLink(uri);
  final type = (await _head(uri)).headers.contentType?.mimeType ?? '';
  // Some servers label AppImages as text.
  final isAppImage = link.assetName.toLowerCase().endsWith('.appimage');
  if (!isAppImage && (type.startsWith('text/') || type.endsWith('json'))) {
    final release = await _resolvePage(uri, asset ?? '*');
    return (release, 'page|$target|${asset ?? _patternFor(release)}');
  }
  final fixed = findVersion(uri.path) != null;
  return (link, fixed ? null : 'link|$target');
}

/// Resolves a GitHub `owner/repo`, repository URL or release asset URL.
/// Returns null when [target] is none of these.
Future<(Release, String updateInfo)?> _resolveGitHubTarget(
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
  final assets = tag == null ? null : await _gitHubAssets(owner, repo, tag);
  if (assets == null) {
    final wanted = track.startsWith('latest') ? '' : '"$track" ';
    throw KuriException('no ${wanted}release found for $owner/$repo');
  }
  return _pickAsset(assets, assetPattern.replaceFirst(RegExp(r'\.zsync$'), ''));
}

/// Finds the latest build of Kuri itself.
Future<Release> resolveKuri() async {
  const owner = 'sabbaghpierre', repo = 'kuri';
  final tag = await _latestStableTag(owner, repo);
  final assets = tag == null ? null : await _gitHubAssets(owner, repo, tag);
  final build = assets
      ?.where((asset) => asset.assetName == 'kuri-linux-$_arch')
      .firstOrNull;
  if (build?.digest == null) {
    throw KuriException('no verifiable Kuri build found for $_arch');
  }
  return build!;
}

/// Lists every file in a release, or returns null when there is no release.
Future<List<Release>?> _gitHubAssets(
  String owner,
  String repo,
  String tag,
) async {
  final page = await _gitHubPage(
    '$owner/$repo/releases/expanded_assets/${Uri.encodeComponent(tag)}',
  );
  if (page == null) return null;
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
        size: _parseSize(row),
        assetName: url.pathSegments.last,
      ),
    );
  }
  return assets;
}

/// Reads only the redirect, because the release page itself is slow to load.
Future<String?> _latestStableTag(String owner, String repo) async {
  var uri = Uri.parse('https://github.com/$owner/$repo/releases/latest');
  // A renamed project redirects to its new name first.
  for (var hop = 0; hop < 3; hop++) {
    final request = await _client.headUrl(uri);
    request.followRedirects = false;
    final response = await request.close();
    await response.drain<void>();
    final location = response.headers.value('location');
    if (response.statusCode >= 400 && response.statusCode != 404) {
      throw KuriException('GitHub returned HTTP ${response.statusCode}');
    }
    if (location == null) return null;
    final tag = _tagIn(location);
    if (tag != null) return tag;
    uri = uri.resolve(location);
  }
  return null;
}

Future<String?> _newestTag(String owner, String repo) async =>
    _tagIn(await _gitHubPage('$owner/$repo/releases.atom') ?? '');

/// Reads a rounded size such as `58.9 MB` from a release page.
int? _parseSize(String row) {
  final match = RegExp(r'>([\d.]+) (Bytes|KB|MB|GB)<').firstMatch(row);
  if (match == null) return null;
  const units = {'Bytes': 1, 'KB': 1 << 10, 'MB': 1 << 20, 'GB': 1 << 30};
  return (double.parse(match[1]!) * units[match[2]]!).round();
}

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
  final exact = matches.where((a) => _archOf(a.assetName) == _arch).toList();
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
        ? 'no AppImage matches "$pattern" on $_arch; the release has:$names'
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

/// Reads a link that always leads to the latest build.
Future<Release> _resolveLink(Uri uri) async {
  final response = await _head(uri);
  final url = response.redirects.fold(
    uri,
    (from, redirect) => from.resolveUri(redirect.location),
  );
  final headers = response.headers;
  final tag = headers.value('etag') ?? headers.value('last-modified');
  final name = url.pathSegments.lastOrNull ?? '';
  return Release(
    id: '$url ${response.contentLength} $tag',
    url: url,
    version: findVersion(name),
    size: response.contentLength < 0 ? null : response.contentLength,
    assetName: name,
  );
}

/// Finds the newest AppImage linked from a download page or JSON release list.
Future<Release> _resolvePage(Uri uri, String assetPattern) async {
  final response = await _get(uri);
  if (response.statusCode != 200) {
    throw KuriException('$uri returned HTTP ${response.statusCode}');
  }
  final assets = <String, Release>{};
  void addAsset(String link, [Object? sha256, Object? size]) {
    final url = uri.resolve(link);
    final name = url.pathSegments.last;
    assets['$url'] ??= Release(
      id: '$url',
      url: url,
      version: findVersion(name),
      digest: sha256 is String ? 'sha256:${sha256.toLowerCase()}' : null,
      size: size is int ? size : null,
      assetName: name,
    );
  }

  void searchJson(Object? node) {
    if (node is List) node.forEach(searchJson);
    if (node is! Map) return;
    for (final value in node.values) {
      if (value is String &&
          value.startsWith('https://') &&
          value.toLowerCase().endsWith('.appimage')) {
        addAsset(value, node['sha256'], node['size']);
      } else {
        searchJson(value);
      }
    }
  }

  final text = await lenientUtf8.decodeStream(response);
  if (response.headers.contentType?.mimeType.endsWith('json') ?? false) {
    searchJson(jsonDecode(text));
  } else {
    final links = RegExp(
      r'''(?:https://|/)[^\s"'<>()\\]+\.appimage(?=["'\s<?\\])''',
      caseSensitive: false,
    );
    links.allMatches(text).forEach((match) => addAsset(match[0]!));
  }

  final newest = assets.values.fold<String?>(
    null,
    (best, asset) =>
        _compareVersions(asset.version, best) > 0 ? asset.version : best,
  );
  final asset = _pickAsset(
    assets.values.where((asset) => asset.version == newest).toList(),
    assetPattern,
  );
  final digest = asset.digest;
  final link = digest == null ? await _resolveLink(asset.url) : null;
  return Release(
    id: digest ?? link!.id,
    url: asset.url,
    version: asset.version ?? link?.version,
    digest: digest,
    size: link?.size ?? asset.size,
    assetName: asset.assetName,
  );
}

int _compareVersions(String? a, String? b) {
  List<int> numbers(String? version) => [
    for (final match in RegExp(r'\d+').allMatches(version ?? ''))
      int.parse(match[0]!),
  ];
  final left = numbers(a), right = numbers(b);
  for (var i = 0; i < left.length && i < right.length; i++) {
    if (left[i] != right[i]) return left[i].compareTo(right[i]);
  }
  return left.length.compareTo(right.length);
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
    size: int.tryParse(header['Length'] ?? ''),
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
        if (percent != shown) {
          showProgress(percent);
          shown = percent;
        }
        return chunk;
      })
      .pipe(destination.openWrite());
  showProgress(null);

  final expected = release.digest;
  if (expected != null &&
      await digestOf(destination, expected.split(':').first) != expected) {
    throw KuriException('checksum mismatch for ${release.url}');
  }
}

Future<HttpClientResponse> _head(Uri uri) async {
  _requireHttps(uri);
  var response = await (await _client.headUrl(uri)).close();
  await response.drain<void>();
  if (response.statusCode != 200) {
    // Some servers reject HEAD, so ask normally and skip the body.
    response = await _get(uri);
    await response.listen(null).cancel();
  }
  if (response.statusCode != 200) {
    throw KuriException('$uri returned HTTP ${response.statusCode}');
  }
  return response;
}

void _requireHttps(Uri uri) {
  if (uri.scheme != 'https') throw KuriException('refusing non-HTTPS URL $uri');
}

Future<HttpClientResponse> _get(Uri uri) async {
  _requireHttps(uri);
  final request = await _client.getUrl(uri);
  return request.close();
}
