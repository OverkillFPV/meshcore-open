import 'dart:typed_data';

import 'package:latlong2/latlong.dart';

import '../connector/meshcore_protocol.dart';
import 'path_helper.dart';
import '../models/contact.dart';

/// One hop of a packed routing path with every locally-known repeater whose
/// public key matches the hop prefix, plus the chosen assignment.
class PathHopResolution {
  final Uint8List hopBytes;
  final String hopHex;

  /// All local repeaters/rooms matching this hop's prefix hash, active ones
  /// first, then preferred contacts, then most recently seen first.
  final List<Contact> candidates;

  /// Contact chosen by an explicit user selection, if any.
  final Contact? forced;

  /// True when more than one repeater shares the prefix and no explicit
  /// selection has been made yet.
  bool ambiguous;

  /// Assignment chosen for this hop (null when nothing matches).
  Contact? selected;

  PathHopResolution({
    required this.hopBytes,
    required this.hopHex,
    required this.candidates,
    this.forced,
    this.ambiguous = false,
  }) : selected = forced ?? (candidates.isEmpty ? null : candidates.first);
}

class PathHopResolver {
  /// A hop-to-hop segment longer than this is treated as physically
  /// impossible for MeshCore's range and never assigned during resolution.
  static const double maxPlausibleHopMeters = 250000;

  /// Maximum plausible single-hop LoRa RF link distance in meters (250 km).
  /// Accommodates long-range line-of-sight mountain-top hops while rejecting
  /// multi-hundred/multi-thousand-km prefix collisions.
  static const double maxSingleHopDistanceMeters = 250000.0;

  /// Hard cap on chain-search states kept per hop. Without it, every located
  /// candidate per hop multiplies the frontier, so a path through prefix
  /// collisions freezes the UI during resolution.
  static const int maxChainStatesPerHop = 256;

  const PathHopResolver._();

  static List<Contact?> resolve({
    required List<int> pathBytes,
    required List<Contact> contacts,
    LatLng? endpoint,
    bool resolveFromEnd = false,
    int pathHashByteWidth = 1,
    double maxHopDistanceMeters = maxSingleHopDistanceMeters,
    List<Contact>? preferredContacts,
  }) {
    return resolveDetailed(
      pathBytes: pathBytes,
      contacts: contacts,
      endpoint: endpoint,
      resolveFromEnd: resolveFromEnd,
      pathHashByteWidth: pathHashByteWidth,
      maxHopDistanceMeters: maxHopDistanceMeters,
      preferredContacts: preferredContacts,
    ).map((r) => r.selected).toList();
  }

  /// Resolves every hop, preferring the assignment with the longest plausible
  /// routing chain and never assigning segments over [maxPlausibleHopMeters];
  /// hops that cannot fit within the cap stay unresolved.
  /// [forcedSelection] maps hop prefix hex to a full public key hex the user
  /// picked for an ambiguous hop.
  static List<PathHopResolution> resolveDetailed({
    required List<int> pathBytes,
    required List<Contact> contacts,
    LatLng? endpoint,
    bool resolveFromEnd = false,
    int pathHashByteWidth = 1,
    Map<String, String> forcedSelection = const {},
    double maxHopDistanceMeters = maxSingleHopDistanceMeters,
    bool Function(Contact)? contactFilter,
    List<Contact>? preferredContacts,
  }) {
    final width = pathHashByteWidth.clamp(1, 3).toInt();
    final hops = PathHelper.splitPathBytes(pathBytes, width);
    return _resolveDetailedHops(
      hops: hops,
      contacts: contacts,
      endpoint: endpoint,
      resolveFromEnd: resolveFromEnd,
      maxHopDistanceMeters: maxHopDistanceMeters,
      contactFilter: contactFilter,
      forcedSelection: forcedSelection,
      preferredContacts: preferredContacts,
    );
  }

  static List<Contact?> resolveHops({
    required List<Uint8List> hops,
    required List<Contact> contacts,
    LatLng? endpoint,
    bool resolveFromEnd = false,
    double maxHopDistanceMeters = maxSingleHopDistanceMeters,
    bool Function(Contact)? contactFilter,
    List<Contact>? preferredContacts,
  }) {
    return _resolveDetailedHops(
      hops: hops,
      contacts: contacts,
      endpoint: endpoint,
      resolveFromEnd: resolveFromEnd,
      maxHopDistanceMeters: maxHopDistanceMeters,
      contactFilter: contactFilter,
      preferredContacts: preferredContacts,
    ).map((r) => r.selected).toList();
  }

  static List<PathHopResolution> _resolveDetailedHops({
    required List<Uint8List> hops,
    required List<Contact> contacts,
    LatLng? endpoint,
    bool resolveFromEnd = false,
    double maxHopDistanceMeters = maxSingleHopDistanceMeters,
    bool Function(Contact)? contactFilter,
    Map<String, String> forcedSelection = const {},
    List<Contact>? preferredContacts,
  }) {
    if (hops.isEmpty) return const [];

    final widths = <int>{
      for (final hop in hops)
        if (hop.isNotEmpty) hop.length,
    };
    bool includeContact(Contact contact) =>
        contactFilter?.call(contact) ??
        (contact.type == advTypeRepeater || contact.type == advTypeRoom);

    void indexContact(Map<String, List<Contact>> buckets, Contact contact) {
      for (final width in widths) {
        if (contact.publicKey.length < width) continue;
        final prefix = PathHelper.formatHopHex(
          contact.publicKey.sublist(0, width),
        );
        buckets.putIfAbsent(prefix, () => <Contact>[]).add(contact);
      }
    }

    final preferredKeys = <String>{
      for (final contact in preferredContacts ?? const <Contact>[])
        contact.publicKeyHex.toLowerCase(),
    };
    final allByPrefix = <String, List<Contact>>{};
    for (final contact in contacts) {
      if (!includeContact(contact)) continue;
      indexContact(allByPrefix, contact);
    }

    for (final candidates in allByPrefix.values) {
      candidates.sort((a, b) {
        if (a.isActive != b.isActive) {
          return a.isActive ? -1 : 1;
        }
        final aPreferred = preferredKeys.contains(a.publicKeyHex.toLowerCase());
        final bPreferred = preferredKeys.contains(b.publicKeyHex.toLowerCase());
        if (aPreferred != bPreferred) {
          return aPreferred ? -1 : 1;
        }
        return b.lastSeen.compareTo(a.lastSeen);
      });
    }

    final resolutions = <PathHopResolution>[];
    for (final hop in hops) {
      final hex = PathHelper.formatHopHex(hop);
      final candidates = List<Contact>.from(
        allByPrefix[hex] ?? const <Contact>[],
      );
      final forcedKey = forcedSelection[hex]?.toLowerCase();
      Contact? forced;
      if (forcedKey != null) {
        for (final contact in candidates) {
          if (contact.publicKeyHex.toLowerCase() == forcedKey) {
            forced = contact;
            break;
          }
        }
      }
      resolutions.add(
        PathHopResolution(
          hopBytes: hop,
          hopHex: hex,
          candidates: candidates,
          forced: forced,
          ambiguous: forced == null && candidates.length > 1,
        ),
      );
    }

    final chainOrder = resolveFromEnd
        ? List<int>.generate(
            resolutions.length,
            (i) => resolutions.length - 1 - i,
          )
        : List<int>.generate(resolutions.length, (i) => i);
    _assignShortestTotal(
      resolutions,
      chainOrder,
      endpoint,
      maxHopDistanceMeters,
      preferredKeys,
    );
    return resolutions;
  }

  /// Picks one candidate per hop so the assignment maximizes the longest
  /// plausible routing chain, while keeping every segment within the distance
  /// budget. Forced hops have a single locked option.
  static void _assignShortestTotal(
    List<PathHopResolution> resolutions,
    List<int> chainOrder,
    LatLng? endpoint,
    double maxHopDistanceMeters,
    Set<String> preferredKeys,
  ) {
    if (resolutions.isEmpty) return;
    final distance = Distance();
    LatLng? positionOf(Contact? contact) {
      if (contact == null ||
          !contact.hasLocation ||
          contact.latitude == null ||
          contact.longitude == null) {
        return null;
      }
      return LatLng(contact.latitude!, contact.longitude!);
    }

    final hopOptions = <List<_Option>>[];
    for (final index in chainOrder) {
      final resolution = resolutions[index];
      if (resolution.forced != null) {
        final forced = resolution.forced!;
        hopOptions.add([
          _Option(
            forced,
            positionOf(forced),
            preferredKeys.contains(forced.publicKeyHex.toLowerCase()),
          ),
        ]);
      } else {
        hopOptions.add([
          for (final contact in resolution.candidates)
            _Option(
              contact,
              positionOf(contact),
              preferredKeys.contains(contact.publicKeyHex.toLowerCase()),
            ),
          _Option(null, null, false),
        ]);
      }
    }

    final assignment = _runPass(
      hopOptions,
      endpoint,
      distance,
      maxHopDistanceMeters,
    );
    if (assignment != null) {
      for (var i = 0; i < chainOrder.length; i++) {
        resolutions[chainOrder[i]].selected = assignment[i];
      }
      return;
    }
    for (final resolution in resolutions) {
      if (resolution.forced == null) {
        resolution.selected = null;
      }
    }
  }

  /// Forward DP over the chain. State is the last positioned choice seen
  /// (or the anchor), the hop index of that anchor, and the quality of the
  /// chain built so far. Null/unpositioned options carry the state forward at
  /// zero cost. Returns null when no assignment fits the cap.
  static List<Contact?>? _runPass(
    List<List<_Option>> hopOptions,
    LatLng? endpoint,
    Distance distance,
    double capMeters,
  ) {
    final start = _ChainState(endpoint, -1, 0, 0, 0.0, 0);
    var frontier = <_ChainState, _ChainState>{start: start};
    final chosen = <Map<_ChainState, _Option>>[];
    final carry = <Map<_ChainState, _ChainState>>[];

    for (var step = 0; step < hopOptions.length; step++) {
      final next = <_ChainState, _ChainState>{};
      final pick = <_ChainState, _Option>{};
      final from = <_ChainState, _ChainState>{};

      for (final state in frontier.keys) {
        for (final option in hopOptions[step]) {
          final newState = _transition(
            state,
            option,
            step,
            distance,
            capMeters,
          );
          if (newState == null) continue;
          final existing = next[newState];
          if (existing == null || _betterState(newState, existing)) {
            next[newState] = newState;
            pick[newState] = option;
            from[newState] = state;
          }
        }
      }

      if (next.isEmpty) return null;
      frontier = _pruneFrontier(next, pick, from);
      chosen.add(pick);
      carry.add(from);
    }

    var best = frontier.values.first;
    for (final state in frontier.values) {
      if (_betterState(state, best)) best = state;
    }

    final result = List<Contact?>.filled(hopOptions.length, null);
    var state = best;
    for (var i = hopOptions.length - 1; i >= 0; i--) {
      final option = chosen[i][state] ?? hopOptions[i].first;
      result[i] = option.contact;
      state = carry[i][state] ?? state;
    }
    return result;
  }

  /// Keeps the best [maxChainStatesPerHop] states of a step's frontier so the
  /// chain search stays linear in the path length even with heavy prefix
  /// collisions, and drops the map entries of pruned states.
  static Map<_ChainState, _ChainState> _pruneFrontier(
    Map<_ChainState, _ChainState> next,
    Map<_ChainState, _Option> pick,
    Map<_ChainState, _ChainState> from,
  ) {
    if (next.length <= maxChainStatesPerHop) return next;
    final states = next.keys.toList()
      ..sort((a, b) => _betterState(a, b) ? -1 : 1);
    final kept = states.take(maxChainStatesPerHop).toList();
    final pruned = states.skip(maxChainStatesPerHop);
    for (final state in pruned) {
      pick.remove(state);
      from.remove(state);
    }
    return <_ChainState, _ChainState>{
      for (final state in kept) state: next[state]!,
    };
  }

  static _ChainState? _transition(
    _ChainState state,
    _Option option,
    int step,
    Distance distance,
    double capMeters,
  ) {
    if (option.position == null) return state;

    final seen = option.contact?.lastSeen.millisecondsSinceEpoch ?? 0;
    if (state.position != null) {
      final gap = step - state.lastIndex;
      final segment = distance(state.position!, option.position!);
      final maxAllowed = gap * capMeters;
      if (segment > maxAllowed + 1e-6) return null;
      return _ChainState(
        option.position,
        step,
        state.locatedCount + 1,
        state.preferredCount + (option.isPreferred ? 1 : 0),
        state.distance + segment,
        state.lastSeenSum + seen,
      );
    }

    return _ChainState(
      option.position,
      step,
      state.locatedCount + 1,
      state.preferredCount + (option.isPreferred ? 1 : 0),
      state.distance,
      state.lastSeenSum + seen,
    );
  }

  static bool _betterState(_ChainState a, _ChainState b) {
    if (a.locatedCount != b.locatedCount) {
      return a.locatedCount > b.locatedCount;
    }
    if (a.preferredCount != b.preferredCount) {
      return a.preferredCount > b.preferredCount;
    }
    if ((a.distance - b.distance).abs() > 1e-6) {
      return a.distance < b.distance;
    }
    if (a.lastSeenSum != b.lastSeenSum) {
      return a.lastSeenSum > b.lastSeenSum;
    }
    return a.lastIndex > b.lastIndex;
  }
}

class _Option {
  final Contact? contact;
  final LatLng? position;
  final bool isPreferred;

  const _Option(this.contact, this.position, this.isPreferred);
}

class _ChainState {
  final LatLng? position;
  final int lastIndex;
  final int locatedCount;
  final int preferredCount;
  final double distance;
  final int lastSeenSum;

  const _ChainState(
    this.position,
    this.lastIndex,
    this.locatedCount,
    this.preferredCount,
    this.distance,
    this.lastSeenSum,
  );

  @override
  bool operator ==(Object other) {
    if (other is! _ChainState) return false;
    return position == other.position &&
        lastIndex == other.lastIndex &&
        locatedCount == other.locatedCount &&
        preferredCount == other.preferredCount &&
        (distance - other.distance).abs() <= 1e-6 &&
        lastSeenSum == other.lastSeenSum;
  }

  @override
  int get hashCode => Object.hashAll([
    position?.latitude,
    position?.longitude,
    lastIndex,
    locatedCount,
    preferredCount,
    distance.round(),
    lastSeenSum,
  ]);
}
