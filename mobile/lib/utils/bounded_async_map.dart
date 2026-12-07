/// Applies [action] to [items] while keeping no more than [maxConcurrent]
/// futures in flight. Results retain the input order.
Future<List<R>> mapWithConcurrencyLimit<T, R>(
  Iterable<T> items, {
  required int maxConcurrent,
  required Future<R> Function(T item) action,
}) async {
  if (maxConcurrent < 1) {
    throw ArgumentError.value(
      maxConcurrent,
      'maxConcurrent',
      'Must be greater than zero',
    );
  }

  final values = items.toList(growable: false);
  final results = <R>[];
  for (var start = 0; start < values.length; start += maxConcurrent) {
    final end = (start + maxConcurrent < values.length)
        ? start + maxConcurrent
        : values.length;
    final futures = <Future<R>>[];
    for (var index = start; index < end; index++) {
      futures.add(action(values[index]));
    }
    results.addAll(await Future.wait(futures));
  }
  return results;
}
