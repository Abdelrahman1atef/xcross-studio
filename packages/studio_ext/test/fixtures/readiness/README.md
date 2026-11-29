# Readiness fixtures (AC-052)

`projects/matrix` and `pub-cache` are a checked-in, self-contained fixture
project and its fake package cache. The test passes that project directly to
`LockedPluginResolver`, so it exercises the files as they are laid out here.
The matrix covers:

- a plugin with both `Package.swift` and a podspec, podspec only, and
  `Package.swift` only;
- a shared Darwin plugin, an FFI plugin, and a Dart-only package;
- a federated app-facing package with a locked iOS implementation;
- path and git dependencies resolved from the fixture project/cache.

`projects/workspace` tests resolution from a member with no local lockfile.
The resolver tests also create temporary cases for missing packages and for
paths that vary by host.

`url_launcher_ios-6.3.0.tar.gz` is the unmodified public Pub.dev release
archive for `url_launcher_ios` 6.3.0. It includes the Flutter Authors’ BSD
license. Tests serve its bytes from a fake HTTP client.

`federated-versions.json` records deterministic Pub.dev-shaped responses for
an app-facing plugin and its iOS implementation.
