import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../connector/meshcore_connector.dart';
import '../helpers/path_helper.dart';
import '../helpers/path_hop_resolver.dart';
import '../theme/mesh_theme.dart';
import 'mesh_ui.dart';
import 'path_map_scaffold.dart' show plausibleSelfPoint;

class MessagePathStrip extends StatelessWidget {
  const MessagePathStrip({
    super.key,
    required this.pathBytes,
    required this.pathVariants,
    required this.hashWidth,
    required this.connector,
    required this.isOutgoing,
    required this.channelMessage,
    this.textScale = 1.0,
    this.color,
    this.onTap,
  });

  final Uint8List pathBytes;
  final List<Uint8List> pathVariants;
  final int hashWidth;
  final MeshCoreConnector connector;
  final bool isOutgoing;
  final bool channelMessage;
  final double textScale;
  final Color? color;
  final VoidCallback? onTap;

  static Uint8List shortestPath(Uint8List primary, List<Uint8List> variants) {
    Uint8List best = primary;
    for (final variant in variants) {
      if (variant.isNotEmpty &&
          (best.isEmpty || variant.length < best.length)) {
        best = variant;
      }
    }
    return best;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final labelColor = color ?? scheme.onSurfaceVariant;
    final width = hashWidth.clamp(1, 4).toInt();
    final primaryTmp = shortestPath(pathBytes, pathVariants);
    if (primaryTmp.isEmpty) return const SizedBox.shrink();

    final reverseOrientation = !channelMessage && !isOutgoing;
    final oriented = reverseOrientation
        ? Uint8List.fromList([
            for (final hop in PathHelper.splitPathBytes(
              primaryTmp,
              width,
            ).reversed)
              ...hop,
          ])
        : primaryTmp;

    final resolutions = PathHopResolver.resolveDetailed(
      pathBytes: oriented,
      contacts: connector.allContacts,
      endpoint: plausibleSelfPoint(connector),
      resolveFromEnd: !isOutgoing,
      pathHashByteWidth: width,
    );

    final hopChunks = PathHelper.splitPathBytes(oriented, width);
    if (hopChunks.isEmpty) return const SizedBox.shrink();

    final arrow = isOutgoing ? Icons.arrow_right : Icons.arrow_left;
    final nodes = <Widget>[];
    for (var i = 0; i < hopChunks.length; i++) {
      if (i > 0) {
        nodes.add(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Icon(arrow, size: 13 * textScale, color: labelColor),
          ),
        );
      }
      final contact = i < resolutions.length ? resolutions[i].selected : null;
      final hex = PathHelper.formatHopHex(hopChunks[i]);
      nodes.add(
        _HopNode(
          name: contact?.name ?? hex,
          hex: hex,
          hasName: contact != null,
          size: 22 * textScale,
          color: labelColor,
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: InkWell(
        onTap: onTap,
        child: Wrap(
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: nodes,
        ),
      ),
    );
  }
}

class _HopNode extends StatelessWidget {
  const _HopNode({
    required this.name,
    required this.hex,
    required this.hasName,
    required this.size,
    required this.color,
  });

  final String name;
  final String hex;
  final bool hasName;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 36,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AvatarCircle(
            name: name,
            size: size,
            icon: hasName ? null : Icons.router,
          ),
          const SizedBox(height: 1),
          Text(
            hex,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: MeshTheme.mono(fontSize: 9 * (size / 22), color: color),
          ),
        ],
      ),
    );
  }
}
