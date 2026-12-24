/// Reading numbers from files other people made (packs, profiles, osu! maps).
/// JSON can hold `1e999`, a time a century away or a negative lane; taken at
/// face value those crash painters or keep loops busy forever.
library;

/// The longest song time taken seriously: a day.
const maxSongMs = 86400000.0;

/// [v] as a finite double within [min]..[max], or null when it isn't a number.
double? finiteOrNull(Object? v, {double min = -double.maxFinite, double max = double.maxFinite}) {
  if (v is! num) return null;
  final d = v.toDouble();
  return d.isFinite ? d.clamp(min, max) : null;
}

double finiteOr(Object? v, double fallback, {double min = -double.maxFinite, double max = double.maxFinite}) =>
    finiteOrNull(v, min: min, max: max) ?? fallback;

int intOr(Object? v, int fallback, {int min = -0x7FFFFFFF, int max = 0x7FFFFFFF}) {
  if (v is! num || !v.isFinite) return fallback;
  return v.toInt().clamp(min, max);
}

/// A song time, or null when [v] isn't one (not a number, or absurdly far).
double? songTimeOrNull(Object? v) {
  final t = finiteOrNull(v);
  return t == null || t.abs() > maxSongMs ? null : t;
}
