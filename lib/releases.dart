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

  Release.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      url = Uri.parse(json['url'] as String),
      version = json['version'] as String?,
      digest = json['digest'] as String?,
      size = json['size'] as int?,
      assetName = json['assetName'] as String;

  /// Changes whenever the published file changes.
  final String id;
  final Uri url;
  final String? version;
  final String? digest;
  final int? size;
  final String assetName;

  /// Whether newer releases were passed over because they have no AppImage.
  bool isLookedBack = false;

  Map<String, dynamic> toJson() => {
    'id': id,
    'url': '$url',
    'version': version,
    'digest': digest,
    'size': size,
    'assetName': assetName,
  };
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

final _preRelease = RegExp(
  'alpha|beta|rc|pre|nightly|canary',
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
  final type = (await _head(uri)).response.headers.contentType?.mimeType ?? '';
  // Some servers label AppImages as text.
  final isAppImage = link.assetName.toLowerCase().endsWith('.appimage');
  if (!isAppImage && (type.startsWith('text/') || type.endsWith('json'))) {
    final release = await _resolvePage(uri, asset ?? '*');
    return (release, 'page|$target|${asset ?? _patternFor(release.assetName)}');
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
    } else if (tag.contains(_preRelease)) {
      track = 'latest-all';
    } else {
      track = await _defaultTrack(owner, repo);
    }
    return (
      release,
      _gitHubInfo(owner, repo, track, _patternFor(release.assetName)),
    );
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
    _gitHubInfo(owner, repo, track, asset ?? _patternFor(release.assetName)),
  );
}

String _gitHubInfo(String owner, String repo, String track, String pattern) =>
    'gh-releases-zsync|$owner|$repo|$track|$pattern';

/// Turns `App-1.2.3.AppImage` into `App-*.AppImage`. Dates, build numbers and
/// commit hashes change with every release too.
String _patternFor(String assetName) => assetName
    .replaceAll(
      RegExp(r'(?<![a-z\d])(?=[a-f]*\d)(?=\d*[a-f])[a-f\d]{7,40}(?![a-z\d])'),
      '*',
    )
    .replaceAll(RegExp(r'\d{4}-\d{2}-\d{2}'), '*')
    .replaceAll(_versionPattern, '*')
    .replaceAll(RegExp(r'\d{6,}|(?<=[-_.]v)(?<!64[-_.]v)\d+'), '*');

/// What is left of a file name when a project changes only how it writes the
/// version, CPU or separators, such as `App_v1.AppImage` to `app-x64.AppImage`.
String _bareName(String assetName) => _patternFor(assetName)
    .toLowerCase()
    .replaceAll(
      RegExp(r'\.appimage$|v?\*|x86[_-]64|amd64|x64|aarch64|arm64|linux'),
      '',
    )
    .replaceAll(RegExp('[^a-z0-9]'), '');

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
  var assets = tag == null ? null : await _gitHubAssets(owner, repo, tag);
  var lookedBack = false;
  if (assets != null &&
      track.startsWith('latest') &&
      !assets.any(_isAppImage)) {
    // Some releases are only for other systems, so look a little further back.
    var older = (await _feedTags(
      owner,
      repo,
    )).skipWhile((other) => other != tag).skip(1);
    if (track == 'latest') {
      // The feed does not mark test builds, so trust only plain versions.
      older =
          older
              .where(RegExp(r'^\D*\d+(\.\d+)*(-\d+)?$').hasMatch)
              .where((other) => !other.contains(_preRelease))
              .toList()
            ..sort((a, b) => compareVersions(b, a));
    }
    for (final other in older.take(5)) {
      final found = await _gitHubAssets(owner, repo, other);
      if (found != null && found.any(_isAppImage)) {
        assets = found;
        lookedBack = true;
        break;
      }
    }
  }
  if (assets == null) {
    final wanted = track.startsWith('latest') ? '' : '"$track" ';
    throw KuriException('no ${wanted}release found for $owner/$repo');
  }
  return _pickAsset(assets, assetPattern.replaceFirst(RegExp(r'\.zsync$'), ''))
    ..isLookedBack = lookedBack;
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
  final page = await gitHubPage(
    '$owner/$repo/releases/expanded_assets/${Uri.encodeComponent(tag)}',
  );
  if (page == null) return null;
  final assets = <Release>[];
  for (final row in page.split('<li').skip(1)) {
    final path = RegExp('href="(/[^"]+/releases/download/[^"]+)"')
        .firstMatch(row)?[1];
    if (path == null) continue;
    final url = Uri.parse('https://github.com$path');
    final digest = RegExp('sha256:[0-9a-f]{64}').stringMatch(row);
    final date = RegExp('datetime="([^"]+)"').firstMatch(row)?[1];
    final name = url.pathSegments.last;
    assets.add(
      Release(
        id: digest ?? '$url $date',
        url: url,
        version: findVersion(tag) ?? findVersion(name) ?? tag,
        digest: digest,
        size: _parseSize(row),
        assetName: name,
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
      _failGitHub(response.statusCode);
    }
    if (location == null) return null;
    final tag = tagIn(location);
    if (tag != null) return tag;
    uri = uri.resolve(location);
  }
  return null;
}

Future<String?> _newestTag(String owner, String repo) async =>
    (await _feedTags(owner, repo)).firstOrNull;

/// Lists the tags of recent releases, newest first.
Future<Iterable<String>> _feedTags(String owner, String repo) async {
  final feed = await gitHubPage('$owner/$repo/releases.atom') ?? '';
  return RegExp('<link rel="alternate"[^>]*/releases/tag/([^"]+)"')
      .allMatches(feed)
      .map((match) => Uri.decodeComponent(match[1]!));
}

/// Reads a rounded size such as `58.9 MB` from a release page.
int? _parseSize(String row) {
  final match = RegExp(r'>([\d.]+) (Bytes|KB|MB|GB)<').firstMatch(row);
  if (match == null) return null;
  const units = {'Bytes': 1, 'KB': 1 << 10, 'MB': 1 << 20, 'GB': 1 << 30};
  return (double.parse(match[1]!) * units[match[2]]!).round();
}

String? tagIn(String text) {
  final tag = RegExp('/releases/tag/([^"?#]+)').firstMatch(text)?[1];
  return tag == null ? null : Uri.decodeComponent(tag);
}

Never _failGitHub(int status) => throw KuriException(
  status == 429
      ? 'GitHub is limiting requests; try again in a few minutes'
      : 'GitHub returned HTTP $status',
);

bool _isAppImage(Release asset) =>
    asset.assetName.toLowerCase().endsWith('.appimage');

/// Returns the page, or null when it does not exist.
Future<String?> gitHubPage(String path) async {
  final response = await httpGet(Uri.parse('https://github.com/$path'));
  if (response.statusCode == 404) return null;
  if (response.statusCode != 200) {
    _failGitHub(response.statusCode);
  }
  return utf8.decodeStream(response);
}

Release _pickAsset(List<Release> assets, String pattern) {
  final glob = RegExp(
    '^${pattern.split('*').map(RegExp.escape).join('.*')}\$',
    caseSensitive: false,
  );
  final images = assets.where(_isAppImage);
  List<Release> forThisCpu(Iterable<Release> found) {
    final exact = found.where((a) => _archOf(a.assetName) == _arch).toList();
    return exact.isNotEmpty
        ? exact
        : found.where((a) => _archOf(a.assetName) == null).toList();
  }

  final matches = images.where((a) => glob.hasMatch(a.assetName));
  // Some projects upload their packaging tools by accident.
  final own = matches.where(
    (a) => !a.assetName.startsWith(RegExp('linuxdeploy|appimagetool')),
  );
  var candidates = forThisCpu(own.isEmpty ? matches : own);
  if (candidates.isEmpty) {
    final name = _bareName(pattern);
    candidates = forThisCpu(
      images.where((a) => _bareName(a.assetName) == name),
    );
    // A file that names no CPU is nearly always for x64.
    if (_arch != 'x64') {
      candidates.removeWhere((a) => _archOf(a.assetName) == null);
    }
  }

  // Some projects publish the same file under two names.
  final digests = {for (final asset in candidates) asset.digest};
  if (candidates.length == 1 || digests.length == 1 && digests.single != null) {
    return candidates.first;
  }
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
  final (:response, :hops) = await _head(uri);
  final url = hops.last;
  final headers = response.headers;
  final tag = headers.value('etag') ?? headers.value('last-modified');
  // File servers often use a meaningless name at the end of the redirects.
  final names = hops.map((hop) => hop.pathSegments.lastOrNull ?? '');
  final name = names.lastWhere(
    (name) => name.toLowerCase().endsWith('.appimage'),
    orElse: () => names.last,
  );
  return Release(
    // The query may hold a signature that changes with every request and
    // expires, so it is left out here and downloads start from [uri].
    id: '${'$url'.split('?').first} ${response.contentLength} $tag',
    url: uri,
    version: findVersion(name),
    size: response.contentLength < 0 ? null : response.contentLength,
    assetName: name,
  );
}

/// Finds the newest AppImage linked from a download page or JSON release list.
Future<Release> _resolvePage(Uri uri, String assetPattern) async {
  final response = await httpGet(uri);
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
        compareVersions(asset.version, best) > 0 ? asset.version : best,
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

int compareVersions(String? a, String? b) {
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
  final response = await httpGet(uri);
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

/// A response, and every address on the way to it.
typedef _Answer = ({HttpClientResponse response, List<Uri> hops});

Future<_Answer> _head(Uri uri) async {
  var answer = await _send('HEAD', uri);
  await answer.response.drain<void>();
  if (answer.response.statusCode != 200) {
    // Some servers reject HEAD, so ask normally and skip the body.
    answer = await _send('GET', uri);
    await answer.response.listen(null).cancel();
  }
  if (answer.response.statusCode != 200) {
    throw KuriException('$uri returned HTTP ${answer.response.statusCode}');
  }
  return answer;
}

/// With [from], asks for only the part of the file after that many bytes.
Future<HttpClientResponse> httpGet(Uri uri, {int from = 0}) async =>
    (await _send('GET', uri, from: from)).response;

/// Follows redirects itself, because Dart would also follow them to plain
/// HTTP, where anyone on the network can replace the answer.
Future<_Answer> _send(String method, Uri uri, {int from = 0}) async {
  final hops = [uri];
  while (hops.length <= 10) {
    final url = hops.last;
    if (url.scheme != 'https') {
      throw KuriException('refusing non-HTTPS URL $url');
    }
    final request = await _client.openUrl(method, url);
    request.followRedirects = false;
    if (from > 0) {
      request.headers
        ..set('range', 'bytes=$from-')
        ..set('accept-encoding', 'identity');
    }
    final response = await request.close();
    final location = response.headers.value('location');
    if (!response.isRedirect || location == null) {
      return (response: response, hops: hops);
    }
    await response.drain<void>();
    hops.add(url.resolve(location));
  }
  throw KuriException('$uri redirects too many times');
}
