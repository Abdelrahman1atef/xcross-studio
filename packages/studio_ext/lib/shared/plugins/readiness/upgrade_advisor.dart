// studio: 052 — compatible plugin version recommendations.
import 'package:pub_semver/pub_semver.dart';
import 'package:studio_ext/shared/plugins/readiness/plugin_verdict.dart';
import 'package:studio_ext/shared/plugins/readiness/pub_dev_client.dart';
import 'package:studio_ext/shared/plugins/readiness/spm_alternatives.dart';

final class UpgradeAdvisor {
  const UpgradeAdvisor();

  Future<Map<String, Object?>> advise({
    required String package,
    required String currentConstraint,
    required String implementationPackage,
    required String appFacingConstraint,
    required PubPackageVersions versions,
    required Map<String, PluginVerdict> verdicts,
    required Future<PluginVerdict?> Function(PubPackageVersion version)?
    judgeVersion,
    required String? dartVersion,
    required String? flutterVersion,
    PubPackageVersions? appFacingVersions,
    String? lockedVersion,
    String? lockedImplementationVersion,
  }) async {
    final isFederated = package != implementationPackage;
    final lockedApp = _parseVersion(lockedVersion ?? '') ?? Version.none;
    final lockedImplementation =
        _parseVersion(lockedImplementationVersion ?? lockedVersion ?? '') ??
        Version.none;
    final appVersions = [
      for (final item
          in appFacingVersions?.versions ?? const <PubPackageVersion>[])
        if (!item.retracted)
          if (_parseVersion(item.version) case final version?
              when !version.isPreRelease && version >= lockedApp)
            (item, version),
    ]..sort((a, b) => b.$2.compareTo(a.$2));
    final compatible = <(PubPackageVersion, Version)>[];
    final stable = <(PubPackageVersion, Version)>[];
    final firstSpm = <(PubPackageVersion, Version)>[];
    for (final item in versions.versions) {
      final Version version;
      try {
        version = Version.parse(item.version);
      } on FormatException {
        continue;
      }
      if (version.isPreRelease ||
          item.retracted ||
          version <= lockedImplementation) {
        continue;
      }
      stable.add((item, version));
      if (_allows(item.dartConstraint, dartVersion) &&
          _allows(item.flutterConstraint, flutterVersion)) {
        compatible.add((item, version));
      }
      final verdict = verdicts['$implementationPackage@${item.version}'];
      if (verdict?.spm == 'yes') firstSpm.add((item, version));
    }
    compatible.sort((a, b) => b.$2.compareTo(a.$2));
    stable.sort((a, b) => a.$2.compareTo(b.$2));
    firstSpm.sort((a, b) => a.$2.compareTo(b.$2));
    final judged = <String, PluginVerdict?>{};
    Future<PluginVerdict?> verdictFor(PubPackageVersion item) async {
      final cached = verdicts['$implementationPackage@${item.version}'];
      if (cached != null) return cached;
      if (!judged.containsKey(item.version)) {
        judged[item.version] = await judgeVersion?.call(item);
      }
      return judged[item.version];
    }

    Future<PubPackageVersion> firstSupporting(PubPackageVersion upper) async {
      var right = stable.indexWhere((pair) => pair.$1.version == upper.version);
      var left = 0;
      while (left < right) {
        final mid = (left + right) ~/ 2;
        final verdict = await verdictFor(stable[mid].$1);
        if (verdict == null) return upper;
        if (verdict.spm == 'yes') {
          right = mid;
        } else {
          left = mid + 1;
        }
      }
      return stable[left].$1;
    }

    for (final (index, candidate) in compatible.indexed) {
      final (item, _) = candidate;
      final target = isFederated
          ? appVersions
                .where(
                  (app) =>
                      _allows(app.$1.dartConstraint, dartVersion) &&
                      _allows(app.$1.flutterConstraint, flutterVersion) &&
                      app.$1.dependencies.containsKey(implementationPackage) &&
                      _allows(
                        app.$1.dependencies[implementationPackage],
                        item.version,
                      ),
                )
                .firstOrNull
                ?.$1
          : item;
      if (target == null) continue;
      if (index > 0 &&
          !verdicts.containsKey('$implementationPackage@${item.version}')) {
        continue;
      }
      final verdict = await verdictFor(item);
      if (verdict?.spm != 'yes') continue;
      final first = firstSpm.firstOrNull?.$1 ?? await firstSupporting(item);
      return {
        'kind': 'upgrade',
        'package': package,
        'implementation': implementationPackage,
        'to': target.version,
        if (isFederated) 'implementationTo': item.version,
        'firstSpm': first.version,
        'needsFlutter': item.flutterConstraint,
        'constraintChange': !_allows(appFacingConstraint, target.version),
        'changelog': 'https://pub.dev/packages/$package/changelog',
        'command': null,
      };
    }
    var first = firstSpm.firstOrNull?.$1;
    final latest = stable.lastOrNull?.$1;
    if (first == null &&
        latest != null &&
        (await verdictFor(latest))?.spm == 'yes') {
      first = await firstSupporting(latest);
    }
    final firstVersion = first?.version;
    final futureTarget = first == null
        ? null
        : isFederated
        ? appVersions
              .where(
                (app) =>
                    app.$1.dependencies.containsKey(implementationPackage) &&
                    _allows(
                      app.$1.dependencies[implementationPackage],
                      firstVersion,
                    ),
              )
              .lastOrNull
              ?.$1
        : first;
    if (futureTarget != null &&
        (!_allows(first!.dartConstraint, dartVersion) ||
            !_allows(first.flutterConstraint, flutterVersion) ||
            !_allows(futureTarget.dartConstraint, dartVersion) ||
            !_allows(futureTarget.flutterConstraint, flutterVersion))) {
      return {
        'kind': 'upgrade_flutter',
        'package': package,
        'implementation': implementationPackage,
        'to': futureTarget.version,
        if (isFederated) 'implementationTo': first.version,
        'firstSpm': first.version,
        'needsFlutter':
            first.flutterConstraint ?? futureTarget.flutterConstraint,
        'constraintChange': !_allows(appFacingConstraint, futureTarget.version),
        'changelog': 'https://pub.dev/packages/$package/changelog',
        'command': null,
      };
    }
    final beta =
        versions.versions
            .where((item) => item.version.contains('-') && !item.retracted)
            .toList()
          ..sort((a, b) {
            try {
              return Version.parse(
                b.version,
              ).compareTo(Version.parse(a.version));
            } on FormatException {
              return 0;
            }
          });
    final alternative = alternativeFor(package);
    final betaTarget = beta.firstOrNull;
    final hasBeta =
        betaTarget != null && (await verdictFor(betaTarget))?.spm == 'yes';
    return {
      'kind': alternative != null
          ? 'alternative'
          : hasBeta
          ? 'beta_only'
          : 'none',
      if (alternative != null) 'alternative': alternative.to,
      if (alternative != null) 'note': alternative.note,
      if (hasBeta) 'beta': betaTarget.version,
      'message':
          'No stable version supports SwiftPM yet; check with the plugin author.',
      'changelog': 'https://pub.dev/packages/$package/changelog',
      'command': null,
    };
  }

  Version? _parseVersion(String value) {
    try {
      return Version.parse(value);
    } on FormatException {
      return null;
    }
  }

  bool _allows(String? constraint, String? version) {
    if (constraint == null ||
        constraint.isEmpty ||
        version == null ||
        version.isEmpty) {
      return true;
    }
    try {
      return VersionConstraint.parse(constraint).allows(Version.parse(version));
    } on FormatException {
      return true;
    }
  }
}
