# Kuri: AppImage manager for Linux

Install, update, roll back and cleanly remove AppImages from the terminal, with a TUI or simple commands. No root needed.

![Illustrated demo: adding, updating, rolling back and removing an app](demo/demo.gif)

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/sabbaghpierre/kuri/main/install.sh | bash
```

Works on x86_64 and ARM64. Later, upgrade Kuri with `kuri self-update`. Then run `kuri doctor` to check that your system can run AppImages.

## Use

Run `kuri` on its own to browse, update and manage your apps with the keyboard or mouse. Or use the commands:

```sh
kuri add localsend/localsend    # from GitHub, a URL or a local file
kuri adopt                      # import AppImages you already have
kuri list                       # installed apps
kuri info localsend             # version, source, size and location
kuri update                     # update everything; --check only looks
kuri source localsend localsend/localsend   # set where updates come from
kuri rollback localsend         # return to the previous version and skip the one you left
kuri pin localsend              # stop updates; unpin allows them again
kuri remove localsend           # --purge also offers to delete its data
kuri doctor --fix               # repair menu entries, icons and commands
```

Each app gets a menu entry, an icon and a terminal command. Interrupted downloads continue where they stopped, and the app browser shows changelogs for apps from GitHub.

## Good to know

- Updates work for apps from GitHub, or with update information embedded in the AppImage. For others, use `kuri source` with a GitHub project, a link that always leads to the latest version, a download page or JSON release list that links to the AppImage, or a `.zsync` URL:

  ```sh
  kuri source my-app https://example.com/download/latest/linux
  kuri source my-app https://example.com/downloads
  ```
- Published checksums are verified. Embedded signatures are not, but Kuri asks before updating if the signing key changes.
- Kuri runs an AppImage's built-in extractor to read its icon and menu entry, so only add files you trust.
- Old "type 1" AppImages are not supported.

## Uninstall

Remove your apps with `kuri remove`, then:

```sh
rm -r ~/.local/bin/kuri ~/.local/share/kuri
```

## License

[MIT](LICENSE)
