import 'package:args/args.dart';

import 'common.dart';

const _appCommands = [
  'info', 'changelog', 'update', 'source', 'rollback', 'pin', 'unpin', //
  'remove',
];

/// The script that lets [shell] complete commands, options and app ids.
String completionScript(String shell, ArgParser parser) => switch (shell) {
  'bash' => _bash(parser),
  'zsh' => _zsh(parser),
  'fish' => _fish(parser),
  _ => throw KuriException('completion supports bash, zsh and fish'),
};

String _optionCases(ArgParser parser, String Function(String options) use) => [
  for (final MapEntry(key: command, value: options) in parser.commands.entries)
    if (options.options.isNotEmpty)
      '      $command) ${use(options.options.keys.map((o) => '--$o').join(' '))} ;;',
].join('\n');

String _bash(ArgParser parser) =>
    '''
_kuri() {
  local cur="\${COMP_WORDS[COMP_CWORD]}" choices=""
  if [[ \$COMP_CWORD == 1 ]]; then
    choices="${parser.commands.keys.join(' ')}"
  elif [[ "\$cur" == -* ]]; then
    case "\${COMP_WORDS[1]}" in
${_optionCases(parser, (options) => 'choices="$options"')}
    esac
  else
    case "\${COMP_WORDS[1]}" in
      ${_appCommands.join('|')}) choices="\$(kuri completion apps)" ;;
      completion) choices="bash zsh fish" ;;
    esac
  fi
  COMPREPLY=(\$(compgen -W "\$choices" -- "\$cur"))
}
complete -o default -F _kuri kuri''';

String _zsh(ArgParser parser) =>
    '''
_kuri() {
  if (( CURRENT == 2 )); then
    compadd -- ${parser.commands.keys.join(' ')}
  elif [[ "\$PREFIX" == -* ]]; then
    case "\$words[2]" in
${_optionCases(parser, (options) => 'compadd -- $options')}
    esac
  else
    case "\$words[2]" in
      ${_appCommands.join('|')}) compadd -- \$(kuri completion apps) ;;
      completion) compadd -- bash zsh fish ;;
      add|adopt) _files ;;
    esac
  fi
}
compdef _kuri kuri''';

String _fish(ArgParser parser) => [
  'complete -c kuri -f',
  'complete -c kuri -n __fish_use_subcommand -a "${parser.commands.keys.join(' ')}"',
  'complete -c kuri -n "__fish_seen_subcommand_from ${_appCommands.join(' ')}" -a "(kuri completion apps)"',
  'complete -c kuri -n "__fish_seen_subcommand_from completion" -a "bash zsh fish"',
  'complete -c kuri -n "__fish_seen_subcommand_from add adopt" -F',
  for (final MapEntry(key: command, value: options) in parser.commands.entries)
    for (final option in options.options.values)
      'complete -c kuri -n "__fish_seen_subcommand_from $command" '
          '-l ${option.name}${option.isFlag ? '' : ' -x'}',
].join('\n');
