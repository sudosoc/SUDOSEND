import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sudosend/app/scope.dart';

/// The version is written in three places by hand, and they drift.
///
/// v0.12.0 shipped a CLI binary that reported 0.11.0, because only
/// pubspec.yaml and kAppVersion had been bumped. That is not cosmetic:
/// `sudosend update` compares its own `_version` against the newest release,
/// so a stale string makes the CLI claim an update is available for ever,
/// however many times the user installs it.
///
/// This test fails the build when the three disagree, so the next release
/// cannot repeat it.
void main() {
  test('pubspec, kAppVersion and the CLI version all agree', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final match = RegExp(r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)', multiLine: true).firstMatch(pubspec);
    expect(match, isNotNull, reason: 'pubspec.yaml has no parseable version line');
    final pubspecVersion = match!.group(1)!;

    expect(kAppVersion, pubspecVersion,
        reason: 'lib/app/scope.dart kAppVersion is out of step with pubspec.yaml');

    final cli = File('packages/wraith_core/bin/sudosend.dart').readAsStringSync();
    final cliMatch = RegExp(r"^const _version = '([^']+)';", multiLine: true).firstMatch(cli);
    expect(cliMatch, isNotNull, reason: 'the CLI has no parseable _version constant');
    expect(cliMatch!.group(1), pubspecVersion,
        reason: 'packages/wraith_core/bin/sudosend.dart _version is out of step with pubspec.yaml');
  });

  test('the release notes for this version exist', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final version = RegExp(r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)', multiLine: true).firstMatch(pubspec)!.group(1)!;
    // publish_release.sh reads release_notes/<version>.md for the "What's new"
    // section, and the in-app update dialog shows the same text. Without it a
    // release goes out with nothing but a download table.
    expect(File('release_notes/$version.md').existsSync(), isTrue,
        reason: 'release_notes/$version.md is missing — the release would ship with no notes');
  });
}
