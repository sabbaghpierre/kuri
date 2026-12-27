import 'releases.dart';

/// Finds what changed in [version], as plain text. Only GitHub offers this, and
/// only for recent releases. [download] is the link to that build, if known.
Future<String?> findChangelog(
  String updateInfo,
  String version,
  Uri? download,
) async {
  final [type, owner, repo, ...] = [...updateInfo.split('|'), '', ''];
  if (type != 'gh-releases-zsync') return null;
  final feed = await gitHubPage('$owner/$repo/releases.atom') ?? '';
  final entries = {
    for (final entry in feed.split('<entry>').skip(1)) ?tagIn(entry): entry,
  };
  // The path is /owner/repo/releases/download/tag/file.
  final path = download?.pathSegments ?? [];
  final tag = path.length > 5
      ? path.sublist(4, path.length - 1).join('/')
      : null;
  // Projects with several products can use one version number for all of them.
  final sameVersion = entries.keys.where(
    (tag) => (findVersion(tag) ?? tag) == version,
  );
  final entry =
      entries[tag] ??
      (sameVersion.length == 1 ? entries[sameVersion.single] : null);
  if (entry == null) return null;

  final html = RegExp(
    '<content type="html">(.*?)</content>',
    dotAll: true,
  ).firstMatch(entry)?[1];
  final text = _plainText(_unescape(html ?? ''));
  return text.isEmpty || text == 'No content.' ? null : text;
}

String _plainText(String html) {
  final text = html
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(RegExp('<li[^>]*>'), '\n• ')
      .replaceAll(RegExp(r'<(h[1-6]|p|pre|table)\b[^>]*>'), '\n\n')
      .replaceAll(RegExp('<(br|tr|ul|ol|div)[^>]*>|</ul>|</ol>'), '\n')
      .replaceAll(RegExp('<[^>]*>'), '');
  return _unescape(text)
      // Control characters could change the terminal's behaviour.
      .replaceAll(RegExp(r'[\x00-\x09\x0b-\x1f\x7f-\x9f]'), '')
      .replaceAll(RegExp(' *\n *'), '\n')
      .replaceAll(RegExp('•\\s+'), '• ')
      .replaceAll(RegExp('\n{3,}'), '\n\n')
      .trim();
}

String _unescape(String text) {
  const names = {
    'lt': '<',
    'gt': '>',
    'amp': '&',
    'quot': '"',
    'apos': "'",
    'nbsp': ' ',
  };
  return text.replaceAllMapped(
    RegExp(r'&(?:#(\d{1,6})|#x([\da-fA-F]{1,5})|(\w+));'),
    (match) {
      final code =
          int.tryParse(match[1] ?? '') ??
          int.tryParse(match[2] ?? '', radix: 16);
      return code == null
          ? names[match[3]] ?? match[0]!
          : String.fromCharCode(code);
    },
  );
}
