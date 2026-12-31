import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:nocterm/nocterm.dart' hide App;
import 'package:path/path.dart' as p;

import 'actions.dart';
import 'app.dart';
import 'app_icon.dart';
import 'changelog.dart';
import 'common.dart' as common;

Future<void> runTui(String version) async {
  App.all(); // Reports unreadable app data before the screen is taken over.
  // nocterm's own runApp also serves its log, pasted text included, to any
  // program on this computer, so start without it.
  await runZoned(
    () async {
      detectImages();
      _stty(
        'susp undef',
      ); // Ctrl+Z would leave the shell with a garbled screen.
      final terminal = Terminal(StdioBackend());
      final binding = TerminalBinding(terminal)..initialize();
      // nocterm misreads arrow keys in Kitty's keyboard mode with Num Lock on.
      terminal.write('\x1b[=0u');
      binding.attachRootComponent(KuriTui(version: version));
      await binding.runEventLoop();
    },
    // Stray output would garble the screen.
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, _) {},
      handleUncaughtError: (_, _, _, _, _) {},
    ),
  );
}

void _stty(String arguments) =>
    Process.runSync('sh', ['-c', 'stty $arguments </dev/tty']);

// Mid-tones, so they stay readable on dark and light terminals.
const _accent = Color.fromRGB(205, 127, 60);
const _good = Color.fromRGB(80, 160, 95);
const _bad = Color.fromRGB(205, 80, 80);
const _muted = Color.fromRGB(135, 135, 145);
const _selection = Color.fromRGB(74, 44, 32);
const _selectedMuted = Color.fromRGB(215, 195, 180);

const _bold = TextStyle(fontWeight: FontWeight.bold);
const _mutedText = TextStyle(color: _muted);

/// A running or finished task, shown in place of the app details.
class _Activity {
  _Activity(this.title);

  final String title;
  final lines = <String>[];
  final scroll = AutoScrollController(); // Keeps the newest line in view.
  common.Progress? progress;
  String? status;
  String? question;
  Completer<bool>? answer;
  bool done = false;
}

/// A one-line text prompt.
class _Prompt {
  _Prompt(this.title, this.onSubmit);

  final String title;
  final void Function(String text) onSubmit;
  final controller = TextEditingController();
}

class KuriTui extends StatefulComponent {
  const KuriTui({super.key, required this.version});

  final String version;

  @override
  State<KuriTui> createState() => _KuriTuiState();
}

class _KuriTuiState extends State<KuriTui> {
  final _scroll = ScrollController();
  final _detailsScroll = ScrollController();
  final _checks = <String, UpdateCheck>{};
  final _checking = <String, Future<void>>{};

  /// By [_changelogKey]; null while loading or not found.
  final _changelogs = <(String, String, Uri?), String?>{};
  var _apps = <App>[];
  var _selected = 0;
  _Activity? _activity;
  _Prompt? _prompt;

  App? get _app => _apps.isEmpty ? null : _apps[_selected];

  List<App> get _outdated => [
    for (final app in _apps)
      if (_checks[app.id]?.release != null) app,
  ];

  @override
  void initState() {
    super.initState();
    common.confirm = _ask;
    common.showProgress = (progress) =>
        _refresh(() => _activity?.progress = progress);
    common.showStatus = (text) => _refresh(() => _activity?.status = text);
    _reload();
  }

  void _refresh(void Function() change) {
    if (mounted) setState(change);
  }

  /// Reads the installed apps and checks any without a known update status.
  void _reload() => _refresh(() {
    final selected = _app?.id;
    // A running check saves its own copy of the app, so keep that copy.
    final busy = {
      for (final app in _apps)
        if (_checking.containsKey(app.id)) app.id: app,
    };
    _apps = [for (final app in App.all()) busy[app.id] ?? app];
    final index = _apps.indexWhere((app) => app.id == selected);
    _selected = index >= 0 ? index : min(_selected, max(0, _apps.length - 1));
    for (final app in _apps) {
      if (!_checks.containsKey(app.id) && !_checking.containsKey(app.id)) {
        _check(app);
      }
    }
    _loadChangelog();
  });

  void _check(App app) {
    _checking[app.id] = checkForUpdate(app).then((check) {
      _checking.remove(app.id);
      _refresh(() => _checks[app.id] = check);
      _loadChangelog();
    });
  }

  /// The update source, version and link of the build whose changelog matters:
  /// the update, or else what is installed.
  (String, String, Uri?) _changelogKey(App app) {
    final update = _checks[app.id]?.release;
    final version = update?.version ?? app.current.version;
    return (app.updateInfo ?? '', version, update?.url);
  }

  /// Loads the selected app's changelog once its update check is done.
  Future<void> _loadChangelog() async {
    final app = _app;
    if (app == null || !_checks.containsKey(app.id)) return;
    final key = _changelogKey(app);
    if (_changelogs.containsKey(key)) return;
    _changelogs[key] = null;
    try {
      final text = await findChangelog(key.$1, key.$2, key.$3);
      _refresh(() => _changelogs[key] = text);
    } on Exception {
      _changelogs.remove(key); // Tried again when the app is next selected.
    }
  }

  /// Runs [action] and shows its output. [apps] are the ones it changes, which
  /// it should read through [_fresh].
  Future<void> _run(
    String title,
    Future<void> Function() action, {
    List<App> apps = const [],
    bool closeWhenDone = false,
    bool recheck = true,
  }) async {
    final activity = _Activity(title);
    _refresh(() => _activity = activity);
    try {
      // A check saves the app too, so let it finish first.
      await Future.wait([for (final app in apps) ?_checking[app.id]]);
      await runZoned(
        action,
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, text) =>
              _refresh(() => activity.lines.addAll(text.split('\n'))),
        ),
      );
      if (closeWhenDone) _activity = null;
    } catch (e) {
      activity.lines.addAll('✗ $e'.split('\n'));
    }
    activity
      ..progress = null
      ..done = true;
    if (recheck) {
      for (final app in apps) {
        _checks.remove(app.id);
      }
    }
    _reload();
  }

  Future<bool> _ask(String question) {
    final answer = Completer<bool>();
    _refresh(() {
      _activity
        ?..question = question
        ..answer = answer;
    });
    return answer.future;
  }

  void _answer(_Activity activity, bool yes) {
    final answer = activity.answer;
    _refresh(() {
      activity
        ..lines.add('${activity.question} ${yes ? 'yes' : 'no'}')
        ..question = null
        ..answer = null;
    });
    answer?.complete(yes);
  }

  void _select(int index) {
    if (_apps.isEmpty) return;
    _refresh(() => _selected = index.clamp(0, _apps.length - 1));
    _detailsScroll.scrollToStart();
    _loadChangelog();
    _scroll.ensureIndexVisible(index: _selected);
  }

  Future<void> _open(App app) async {
    if (!app.file.existsSync()) {
      throw common.KuriException('${app.file.path} is missing');
    }
    // Detached, so the app outlives Kuri and cannot write over its screen.
    await Process.start(
      'sh',
      [
        '-c',
        r'gio launch "$1" || exec "$2"',
        'sh',
        app.desktopFile ?? '',
        app.file.path,
      ],
      workingDirectory: common.home,
      mode: ProcessStartMode.detached,
    );
    print('Its window should appear in a moment.');
  }

  Future<void> _togglePin(App app) async {
    app.pinned = !app.pinned;
    app.save();
  }

  /// Reads [shown] again, and stops if another Kuri has changed it meanwhile.
  static App _fresh(App shown) {
    final app = App.find(shown.id);
    if (app.current.version != shown.current.version ||
        app.current.releaseId != shown.current.releaseId ||
        app.updateInfo != shown.updateInfo ||
        app.pinned != shown.pinned) {
      throw common.KuriException('it changed in the meantime; try again');
    }
    return app;
  }

  Future<void> _updateAll(List<App> apps) async {
    for (final app in apps) {
      print('${app.name} ${_describe(_checks[app.id]!)}');
      final release = _checks[app.id]!.release!;
      try {
        final updated = _fresh(app);
        await installUpdate(updated, release);
        print('${app.id}: updated');
        _checks[app.id] = (
          status: .current,
          message: 'up to date (${updated.current.version})',
          release: null,
        );
      } on Exception catch (e) {
        print('✗ ${app.id}: $e');
      }
    }
  }

  Future<void> _remove(App app) async {
    if (!await common.confirm('Remove ${app.name}?')) return;
    final purge = await common.confirm('Also look for its leftover data?');
    await remove(app, purge: purge);
  }

  Future<void> _doctor() async {
    final (problems: _, :repairable) = await doctor(fix: false);
    if (repairable > 0 &&
        await common.confirm('Repair menu entries, icons and commands?')) {
      await Future.wait(_checking.values); // Checks save apps too.
      await doctor(fix: true);
    }
  }

  /// Asks for a link, accepting the CLI's `--name` and `--asset` after it.
  void _promptForTarget(
    String title,
    void Function(String target, Map<String, String> options) onSubmit,
  ) => _refresh(() {
    _prompt = _Prompt(title, (text) {
      _refresh(() => _prompt = null);
      final options = <String, String>{};
      final target = text
          .replaceAll('\n', '')
          .replaceAllMapped(RegExp(r'\s--(name|asset)\s+(?:"([^"]+)"|(\S+))'), (
            match,
          ) {
            options[match[1]!] = match[2] ?? match[3]!;
            return '';
          })
          .trim()
          // Terminals quote the path of a file dropped on them.
          .replaceFirstMapped(
            RegExp(r'''^(['"])(.+)\1$'''),
            (match) => match[2]!,
          );
      if (target.isEmpty) return;
      onSubmit(
        target.startsWith('~/')
            ? p.join(common.home, target.substring(2))
            : target,
        options,
      );
    });
  });

  static void _quit() {
    _stty('susp ^Z icanon echo'); // nocterm leaves the last two off.
    stdout.write('\x1b[?2004l'); // nocterm leaves bracketed paste mode on.
    shutdownApp();
  }

  static bool _isCtrlC(KeyboardEvent event) =>
      event.matches(LogicalKey.keyC, ctrl: true);

  void _closeActivity() {
    if (_activity?.done ?? false) _refresh(() => _activity = null);
  }

  bool _onKey(KeyboardEvent event) {
    if (_isCtrlC(event)) _quit();
    if (_prompt != null) return false;
    if (event.isControlPressed) return false;
    final key = event.logicalKey;

    final activity = _activity;
    if (activity != null && activity.scroll.maxScrollExtent > 0) {
      final scroll = switch (key) {
        LogicalKey.arrowUp => activity.scroll.scrollUp,
        LogicalKey.arrowDown => activity.scroll.scrollDown,
        LogicalKey.pageUp => activity.scroll.pageUp,
        LogicalKey.pageDown => activity.scroll.pageDown,
        _ => null,
      };
      if (scroll != null) {
        scroll();
        return true;
      }
    }
    if (activity != null && !activity.done) {
      if (activity.question != null) {
        if (event.character == 'y') _answer(activity, true);
        if (event.character == 'n' || key == LogicalKey.escape) {
          _answer(activity, false);
        }
      }
      return true;
    }
    if (activity != null) {
      _closeActivity();
      if (key == LogicalKey.escape || key == LogicalKey.enter) return true;
    }

    if (key == LogicalKey.arrowDown || event.character == 'j') {
      _select(_selected + 1);
    } else if (key == LogicalKey.arrowUp || event.character == 'k') {
      _select(_selected - 1);
    } else if (key == LogicalKey.pageDown) {
      _detailsScroll.pageDown();
    } else if (key == LogicalKey.pageUp) {
      _detailsScroll.pageUp();
    } else if (event.character == 'q') {
      _quit();
    } else {
      _onAction(key == LogicalKey.enter ? 'enter' : event.character);
    }
    return true;
  }

  void _onAction(String? key) {
    switch (key) {
      case 'a':
        _promptForTarget(
          'Add an app: owner/repo, link or file',
          (target, options) => _run(
            'Adding $target',
            () => add(target, name: options['name'], asset: options['asset']),
          ),
        );
      case 'i':
        _run('Importing AppImages', () => adopt([]));
      case 'U' when _outdated.isNotEmpty:
        final apps = _outdated;
        _run(
          'Updating all',
          () => _updateAll(apps),
          apps: apps,
          recheck: false,
        );
      case 'r':
        _checks.clear();
        _reload();
      case 'd':
        _run('Checking your system', _doctor);
    }

    final app = _app;
    if (app == null) return;
    switch (key) {
      case 'enter':
        _run('Opening ${app.name}', () => _open(app));
      case 'u' when _checks[app.id]?.release != null:
        _run(
          'Updating ${app.name}',
          () => _updateAll([app]),
          apps: [app],
          recheck: false,
        );
      case 'b' when app.previous != null:
        _run(
          'Rolling back ${app.name}',
          () => rollback(_fresh(app)),
          apps: [app],
        );
      case 'p':
        _run(
          '${app.pinned ? 'Unpinning' : 'Pinning'} ${app.name}',
          () => _togglePin(_fresh(app)),
          apps: [app],
          closeWhenDone: true,
        );
      case 's':
        _promptForTarget(
          'Update ${app.name} from: owner/repo or link',
          (target, options) => _run(
            'Setting the update source',
            () => setSource(_fresh(app), target, asset: options['asset']),
            apps: [app],
          ),
        );
      case 'x':
        _run('Removing ${app.name}', () => _remove(_fresh(app)), apps: [app]);
    }
  }

  @override
  Component build(BuildContext context) => Focusable(
    focused: true,
    onKeyEvent: _onKey,
    child: LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 76;
        final activity = _activity;
        final app = _app;
        final side = activity != null
            ? _buildActivity(activity)
            : wide && app != null
            ? _details(app)
            : null;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 1),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _header(),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (wide || activity == null) Expanded(child: _list()),
                    if (wide && side != null) const SizedBox(width: 1),
                    if (side != null) Expanded(child: side),
                  ],
                ),
              ),
              _footer(),
            ],
          ),
        );
      },
    ),
  );

  Component _header() {
    final size = _apps.fold(0, (total, app) => total + app.size);
    final count = _apps.length;
    final updates = _outdated.length;
    return Row(
      children: [
        const Text(
          '◆ kuri',
          style: TextStyle(color: _accent, fontWeight: FontWeight.bold),
        ),
        Text(' ${component.version}', style: _mutedText),
        const SizedBox(width: 2),
        Expanded(
          child: RichText(
            textAlign: TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            text: TextSpan(
              children: [
                if (updates > 0)
                  TextSpan(
                    text: '$updates ${updates == 1 ? 'update' : 'updates'} · ',
                    style: const TextStyle(
                      color: _accent,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                TextSpan(
                  text:
                      '$count ${count == 1 ? 'app' : 'apps'} · '
                      '${common.formatSize(size)}',
                  style: _mutedText,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Component _panel(String title, Component child) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 1),
    decoration: BoxDecoration(
      border: BoxBorder.all(color: _muted, style: BoxBorderStyle.rounded),
      title: BorderTitle(text: title),
    ),
    child: child,
  );

  Component _list() => _panel(
    'Apps',
    _apps.isEmpty
        ? const SizedBox.expand(
            child: Text(
              '\nNo apps yet.\n\n'
              'a  add one\n'
              'i  import AppImages you already have',
            ),
          )
        : ListView(
            controller: _scroll,
            children: [
              for (final (index, app) in _apps.indexed) _row(index, app),
            ],
          ),
  );

  Component _row(int index, App app) {
    final selected = index == _selected;
    final (label, color) = _status(app);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        _closeActivity();
        _select(index);
      },
      child: Padding(
        padding: const EdgeInsets.only(bottom: 1),
        child: Container(
          color: selected ? _selection : null,
          child: Row(
            children: [
              Text(
                selected ? '▌ \n▌ ' : '  \n  ',
                style: const TextStyle(color: _accent),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            app.name,
                            style: selected
                                ? _bold.copyWith(color: Colors.white)
                                : _bold,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Text(
                          ' $label ',
                          style: TextStyle(
                            color: selected && color == _muted
                                ? _selectedMuted
                                : color,
                          ),
                        ),
                      ],
                    ),
                    Text(
                      '${app.current.version} · ${common.formatSize(app.size)}',
                      style: selected
                          ? const TextStyle(color: _selectedMuted)
                          : _mutedText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _describe(UpdateCheck check) {
    final size = check.release?.size;
    final download = size == null ? '' : ' (${common.formatSize(size)})';
    return '${check.message}$download';
  }

  (String, Color) _status(App app) {
    final check = _checks[app.id];
    if (check == null) return ('checking…', _muted);
    return switch (check.status) {
      .available => ('↑ ${check.release!.version ?? 'new'}', _accent),
      .current => ('✓', _good),
      .skipped => ('skipped', _muted),
      .pinned => ('pinned', _muted),
      .noSource => ('no source', _muted),
      .failed => ('✗ error', _bad),
    };
  }

  Component _details(App app) {
    final check = _checks[app.id];
    final (label, color) = _status(app);
    final icon = app.icon;
    final changelogKey = _changelogKey(app);
    final changelog = _changelogs[changelogKey];
    final facts = {
      'Version': app.current.version,
      'Previous': app.previous?.version ?? 'none',
      'Size': common.formatSize(app.size),
      'Updated': app.updatedAt.toString().split(' ').first,
      'Source': app.source,
      'Command': app.ownsCommand ? app.id : 'none',
    };
    return _panel(
      app.name,
      LayoutBuilder(
        builder: (context, constraints) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Outside the scroll view, as image icons cannot be cut off.
            if (showsImages && icon != null && constraints.maxHeight >= 18) ...[
              const SizedBox(height: 1),
              AppIcon(icon, app.updatedAt, key: ValueKey(app.id)),
              const SizedBox(height: 1),
            ],
            Expanded(
              child: SingleChildScrollView(
                controller: _detailsScroll,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      app.updateInfo == null
                          ? 'No update source. Press s to set one.'
                          : check == null
                          ? label
                          : _describe(check),
                      style: TextStyle(color: color),
                    ),
                    const SizedBox(height: 1),
                    for (final MapEntry(:key, :value) in facts.entries)
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(key.padRight(10), style: _mutedText),
                          Expanded(child: Text(value)),
                        ],
                      ),
                    if (changelog != null) ...[
                      const SizedBox(height: 1),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              "What's new in ${changelogKey.$2}",
                              style: _bold,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const Text(' PgUp/PgDn', style: _mutedText),
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(changelog),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Component _buildActivity(_Activity activity) {
    final progress = activity.progress;
    final question = activity.question;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _closeActivity,
      child: _panel(
        activity.title,
        SizedBox.expand(
          child: ListView(
            controller: activity.scroll,
            children: [
              for (final line in activity.lines)
                Text(
                  line,
                  style: line.startsWith('✗')
                      ? const TextStyle(color: _bad)
                      : null,
                ),
              if (progress case (:final received, :final total?)) ...[
                Text(
                  'Downloading ${received * 100 ~/ total}%  '
                  '${common.formatSize(received)} / ${common.formatSize(total)}',
                  style: _mutedText,
                ),
                ProgressBar(value: received / total, valueColor: _accent),
              ] else if (progress != null)
                Text(
                  'Downloading ${common.formatSize(progress.received)}',
                  style: _mutedText,
                )
              else if (question != null)
                Text(question, style: _bold)
              else if (!activity.done)
                Text(activity.status ?? 'Working…', style: _mutedText),
            ],
          ),
        ),
      ),
    );
  }

  Component _footer() {
    final prompt = _prompt;
    if (prompt != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${prompt.title}   Enter confirm · Esc cancel', style: _bold),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('› ', style: TextStyle(color: _accent)),
              Expanded(
                child: TextField(
                  controller: prompt.controller,
                  focused: true,
                  maxLines: 5, // Long links wrap; Enter still submits.
                  style: const TextStyle(),
                  cursorColor: _accent,
                  onSubmitted: prompt.onSubmit,
                  onKeyEvent: (event) {
                    if (_isCtrlC(event)) _quit();
                    if (event.logicalKey != LogicalKey.escape) return false;
                    _refresh(() => _prompt = null);
                    return true;
                  },
                ),
              ),
            ],
          ),
        ],
      );
    }

    final app = _app;
    final activity = _activity;
    // Always two lines, so the panels above never move.
    if (activity != null) {
      return _keys([
        if (activity.question != null)
          {'y': 'yes', 'n': 'no'}
        else if (activity.done)
          {'Esc': 'back'}
        else
          {'Ctrl+C': 'stop and quit'},
        {},
      ]);
    }
    return _keys([
      if (app == null)
        {}
      else
        {
          'Enter': 'open',
          if (_checks[app.id]?.release != null) 'u': 'update',
          if (app.previous != null)
            'b': app.skipsPrevious ? 'undo rollback' : 'roll back',
          'p': app.pinned ? 'unpin' : 'pin',
          's': 'source',
          'x': 'remove',
        },
      {
        'a': 'add',
        'i': 'import',
        if (_outdated.isNotEmpty) 'U': 'update all',
        'r': 'refresh',
        'd': 'doctor',
        'q': 'quit',
      },
    ]);
  }

  static Component _keys(List<Map<String, String>> lines) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [for (final keys in lines) _keyLine(keys)],
  );

  static Component _keyLine(Map<String, String> keys) {
    return RichText(
      maxLines: 1,
      text: TextSpan(
        children: [
          for (final MapEntry(:key, :value) in keys.entries) ...[
            TextSpan(
              text: key == keys.keys.first ? key : '  $key',
              style: const TextStyle(
                color: _accent,
                fontWeight: FontWeight.bold,
              ),
            ),
            TextSpan(text: ' $value', style: _mutedText),
          ],
        ],
      ),
    );
  }
}
