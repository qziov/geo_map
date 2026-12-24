/// Runtime region state for opt-in render layers.
///
/// The controller is owned by the host (one per map instance) and is a pure
/// state holder: it never reaches into layer widgets. Layers subscribe to the
/// per-key [ValueNotifier] they care about, either directly through
/// `CustomPainter.repaint` or through [RegionScope] / [RegionSelector].
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:geo_map_core/geo_map_core.dart'
    show GeoBounds, RegionInput, RegionSnapshot, prepareRegionInput;

const GeoBounds _worldBounds = GeoBounds(
  south: -90,
  west: -180,
  north: 90,
  east: 180,
);

int _vertexCount(RegionInput input) {
  var n = 0;
  for (final ring in input.rings) {
    n += ring.length;
  }
  return n;
}

Future<RegionInput> _prepareInIsolate(RegionInput input) =>
    compute(prepareRegionInput, input);

class RegionController extends ChangeNotifier {
  RegionController({this.isolateVertexThreshold = 500});

  /// Above this many ring vertices, [setRegionAsync] normalises in an isolate.
  final int isolateVertexThreshold;

  final Map<String, ValueNotifier<RegionSnapshot>> _regions =
      <String, ValueNotifier<RegionSnapshot>>{};
  final Map<String, String> _sourceBindings = <String, String>{};
  final Map<String, int> _generations = <String, int>{};

  /// Global revision: changes when keys are added / bindings change. Per-key
  /// revision is carried by the snapshot itself.
  int _revision = 0;
  int get revision => _revision;

  Iterable<String> get keys => _regions.keys;

  ValueNotifier<RegionSnapshot> region(String key) =>
      _regions.putIfAbsent(key, () {
        final notifier = ValueNotifier<RegionSnapshot>(
          RegionSnapshot(
            key: key,
            revision: 0,
            enabled: false,
            bounds: _worldBounds,
          ),
        );
        _regions[key] = notifier;
        return notifier;
      });

  ValueNotifier<RegionSnapshot>? operator [](String key) => _regions[key];

  RegionSnapshot? snapshot(String key) => _regions[key]?.value;

  /// Publish a region immediately. Identity is stable when nothing changed.
  void setRegion(
    String key, {
    required RegionInput input,
    bool enabled = true,
  }) {
    final notifier = region(key);
    final next = RegionSnapshot(
      key: key,
      revision: notifier.value.revision + 1,
      enabled: enabled,
      bounds: input.bounds,
      rings: input.rings,
    );
    if (notifier.value.sameAs(next)) return;
    notifier.value = next;
  }

  /// Heavy-input variant. Stale isolate results are discarded by generation.
  Future<void> setRegionAsync(
    String key, {
    required RegionInput input,
    bool enabled = true,
  }) async {
    final token = (_generations[key] ?? 0) + 1;
    _generations[key] = token;

    final prepared = _vertexCount(input) >= isolateVertexThreshold
        ? await _prepareInIsolate(input)
        : input;
    if (_generations[key] != token) return;
    setRegion(key, input: prepared, enabled: enabled);
  }

  void setEnabled(String key, bool enabled) {
    final notifier = _regions[key];
    if (notifier == null || notifier.value.enabled == enabled) return;
    notifier.value = RegionSnapshot(
      key: key,
      revision: notifier.value.revision + 1,
      enabled: enabled,
      bounds: notifier.value.bounds,
      rings: notifier.value.rings,
    );
  }

  /// Bind a feature source to a region key so hit-testing can mirror painting.
  void bindSource(String sourceId, String regionKey) {
    if (_sourceBindings[sourceId] == regionKey) return;
    region(regionKey); // ensure the notifier exists
    _sourceBindings[sourceId] = regionKey;
    _revision++;
    notifyListeners();
  }

  String? regionKeyForSource(String sourceId) => _sourceBindings[sourceId];

  RegionSnapshot? snapshotForSource(String sourceId) {
    final key = _sourceBindings[sourceId];
    return key == null ? null : _regions[key]?.value;
  }

  @override
  void dispose() {
    for (final notifier in _regions.values) {
      notifier.dispose();
    }
    _regions.clear();
    super.dispose();
  }
}

/// Makes a per-key region notifier available to a small subtree.
///
/// Prefer passing the notifier directly to engine layers. Use this scope only
/// for business widgets that need to *read* region state (legend, switches…).
class RegionScope extends InheritedNotifier<ValueNotifier<RegionSnapshot>> {
  const RegionScope({
    super.key,
    required ValueNotifier<RegionSnapshot> notifier,
    required super.child,
  }) : super(notifier: notifier);

  static RegionSnapshot? maybeOf(BuildContext context, {bool listen = true}) {
    final InheritedNotifier<ValueNotifier<RegionSnapshot>>? scope;
    if (listen) {
      scope = context
          .dependOnInheritedWidgetOfExactType<RegionScope>();
    } else {
      final element = context
          .getElementForInheritedWidgetOfExactType<RegionScope>();
      scope = element?.widget as RegionScope?;
    }
    return scope?.notifier?.value;
  }
}

/// Rebuilds only when [selector] produces a different value.
class RegionSelector<T> extends StatefulWidget {
  const RegionSelector({
    super.key,
    required this.notifier,
    required this.selector,
    required this.builder,
  });

  final ValueNotifier<RegionSnapshot> notifier;
  final T Function(RegionSnapshot snapshot) selector;
  final Widget Function(BuildContext context, T value) builder;

  @override
  State<RegionSelector<T>> createState() => _RegionSelectorState<T>();
}

class _RegionSelectorState<T> extends State<RegionSelector<T>> {
  late T _value = widget.selector(widget.notifier.value);

  @override
  void initState() {
    super.initState();
    widget.notifier.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(RegionSelector<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.notifier != widget.notifier) {
      oldWidget.notifier.removeListener(_onChanged);
      widget.notifier.addListener(_onChanged);
      _value = widget.selector(widget.notifier.value);
    }
  }

  void _onChanged() {
    final next = widget.selector(widget.notifier.value);
    if (next == _value) return;
    setState(() => _value = next);
  }

  @override
  void dispose() {
    widget.notifier.removeListener(_onChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _value);
}
