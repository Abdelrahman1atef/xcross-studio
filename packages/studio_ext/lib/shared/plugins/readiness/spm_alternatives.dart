// studio: 052 — curated alternatives, recheck within 180 days.
final class SpmAlternative {
  const SpmAlternative(this.from, this.to, this.note, this.checked);
  final String from;
  final String to;
  final String note;
  final DateTime checked;
}

final spmAlternatives = <SpmAlternative>[
  SpmAlternative(
    'flutter_braintree',
    'braintree_flutter_plus',
    'Alternative with SwiftPM support.',
    DateTime.utc(2026, 11, 26),
  ),
  SpmAlternative(
    'go_sell_sdk_flutter',
    'checkout_flutter',
    'Alternative payment package.',
    DateTime.utc(2026, 11, 26),
  ),
  SpmAlternative(
    'card_flutter',
    'checkout_flutter',
    'Alternative payment package.',
    DateTime.utc(2026, 11, 26),
  ),
  SpmAlternative(
    'google_maps_flutter',
    'google_maps_flutter_ios_sdk10',
    'Requires iOS 16; google_maps_flutter_ios_sdk9 supports older targets.',
    DateTime.utc(2026, 11, 26),
  ),
  SpmAlternative(
    'flutter_inappwebview',
    'flutter_inappwebview 6.2.0-beta',
    'SwiftPM support is available in the beta.',
    DateTime.utc(2026, 11, 26),
  ),
];

SpmAlternative? alternativeFor(String package) {
  for (final alternative in spmAlternatives) {
    if (alternative.from == package) return alternative;
  }
  return null;
}
