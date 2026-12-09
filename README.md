# Rex4L

Linux and macOS client for the Rex multiplexer, built with Zig and GTK4.

## Development

```sh
nix develop
zig build
zig build run
```

## Native macOS development

Install the Xcode command line tools (`xcode-select --install`), Zig 0.17.0, and the Homebrew dependencies:

```sh
brew install gtk4 pkgconf
zig build
zig build test
zig build run
```

Start the local Rex server first (`rex server start`). The app uses `$XDG_RUNTIME_DIR/rex/server.sock` when set, otherwise on macOS it uses `~/Library/Application Support/rex/server.sock`. Set `REX4L_SOCKET` to override either default. The macOS build uses Ghostty's terminal emulator with a Cairo software renderer; Linux continues to use the Ghostty EGL renderer. The `test-ghostty-gpu` smoke test is Linux-only.

## Nix package

```sh
nix build
nix run
```

`zig2nix` generates the dependency expressions used to populate Zig's cache
before the sandboxed build. Dependency fetching happens in separate fixed-output
Nix derivations; the application build does not need network access.

After changing dependencies in `build.zig.zon`, regenerate both files:

```sh
nix develop -c zig2nix zon2lock build.zig.zon
nix develop -c zig2nix zon2nix build.zig.zon2json-lock
```

Commit `build.zig.zon2json-lock` and `build.zig.zon.nix` alongside the manifest.
