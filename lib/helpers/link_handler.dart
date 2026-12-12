import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_linkify/flutter_linkify.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../connector/meshcore_connector.dart';
import '../helpers/coordinate_parser.dart';
import '../helpers/hashtag_parser.dart';
import '../helpers/snack_bar_builder.dart';
import '../helpers/utf8_length_limiter.dart';
import '../l10n/l10n.dart';
import '../models/channel.dart';
import '../screens/channel_chat_screen.dart';
import '../screens/coordinate_map_screen.dart';
import '../theme/mesh_theme.dart';
import '../utils/platform_info.dart';
import '../widgets/mesh_ui.dart';
import '../widgets/right_click_menu_area.dart';

/// Matches a `@[name]` mention and captures just the name.
final RegExp mentionRegExp = RegExp(r'@\[([^\]]+)\]');

/// Base opacity of the background drawn behind a mention.
const double mentionBackgroundAlpha = 0.42;

/// A `@[name]` mention, shown as the bare name in the mention style.
class MentionElement extends LinkifyElement {
  MentionElement(super.name);

  @override
  bool equals(other) => other is MentionElement && super.equals(other);
}

/// Splits `@[name]` mentions out of text elements.
class MentionLinkifier extends Linkifier {
  const MentionLinkifier();

  @override
  List<LinkifyElement> parse(
    List<LinkifyElement> elements,
    LinkifyOptions options,
  ) {
    final list = <LinkifyElement>[];
    for (final element in elements) {
      if (element is TextElement) {
        var lastEnd = 0;
        for (final match in mentionRegExp.allMatches(element.text)) {
          if (match.start > lastEnd) {
            list.add(TextElement(element.text.substring(lastEnd, match.start)));
          }
          list.add(MentionElement(match.group(1)!));
          lastEnd = match.end;
        }
        if (lastEnd == 0) {
          list.add(element);
        } else if (lastEnd < element.text.length) {
          list.add(TextElement(element.text.substring(lastEnd)));
        }
      } else {
        list.add(element);
      }
    }
    return list;
  }
}

class LinkHandler {
  static TextStyle defaultLinkStyle(BuildContext context, TextStyle base) {
    final brightness = Theme.of(context).brightness;
    final orange = brightness == Brightness.dark
        ? const Color(0xFFFFB74D)
        : const Color(0xFFE65100);
    return base.copyWith(color: orange, decoration: TextDecoration.underline);
  }

  static TextStyle mentionStyle(BuildContext context, TextStyle base) {
    return base.copyWith(
      fontWeight: FontWeight.bold,
      color: Theme.of(context).colorScheme.primary,
      backgroundColor: mentionBackground(context),
    );
  }

  /// Background drawn behind a mention to make it stand out.
  static Color mentionBackground(BuildContext context) {
    return Theme.of(
      context,
    ).colorScheme.primary.withValues(alpha: mentionBackgroundAlpha);
  }

  static Color _inferBackground(BuildContext context, TextStyle base) {
    final textColor = base.color;
    if (textColor != null) {
      return textColor.computeLuminance() > 0.5
          ? MeshPalette.bg2
          : Colors.white;
    }
    return Theme.of(context).colorScheme.surfaceContainerLow;
  }

  static TextStyle defaultCoordinateStyle(
    BuildContext context,
    TextStyle base, {
    Color? backgroundColor,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final effectiveBg = backgroundColor ?? _inferBackground(context, base);
    final accent = readableAccent(
      scheme.primary,
      effectiveBg,
      minContrast: 4.5,
    );
    return base.copyWith(
      color: accent,
      decoration: TextDecoration.underline,
      decorationColor: accent,
      fontWeight: FontWeight.w600,
    );
  }

  /// Returns an interactive rich-text widget (selectable on desktop) with URL,
  /// email, GPS coordinate, `#hashtag`, and `@[name]` mention detection.
  ///
  /// Hashtags use [defaultLinkStyle] and call [onHashtagTap] with the name
  /// without `#`; with no callback they fall back to [handleHashtagTap].
  ///
  /// When [selfMentionName] matches a mention, that mention's background
  /// gently pulses. Pass [mentionAttention] (true while the chat first opens)
  /// to flash it a few times before it settles. Animations are skipped when
  /// the platform asks for reduced motion.
  static Widget buildLinkifyText({
    required BuildContext context,
    required String text,
    required TextStyle style,
    TextStyle? linkStyle,
    TextStyle? coordinateStyle,
    Color? backgroundColor,
    VoidCallback? onSecondaryTap,
    String? selfMentionName,
    bool mentionAttention = false,
    ValueChanged<String>? onHashtagTap,
    bool selectable = true,
  }) {
    final effectiveLinkStyle = linkStyle ?? defaultLinkStyle(context, style);
    const options = LinkifyOptions(humanize: false, defaultToHttps: false);

    var elements = CoordinateParser.linkifyWithCoordinates(text);
    elements = const MentionLinkifier().parse(elements, options);
    elements = const HashtagLinkifier().parse(elements, options);

    if (selfMentionName != null &&
        !(MediaQuery.maybeDisableAnimationsOf(context) ?? false) &&
        elements.any(
          (element) =>
              element is MentionElement &&
              _namesMatch(element.text, selfMentionName),
        )) {
      return _MentionPulseText(
        elements: elements,
        style: style,
        linkStyle: effectiveLinkStyle,
        coordinateStyle: coordinateStyle,
        backgroundColor: backgroundColor,
        selfMentionName: selfMentionName,
        attention: mentionAttention,
        onSecondaryTap: onSecondaryTap,
        onHashtagTap: onHashtagTap ?? (tag) => handleHashtagTap(context, tag),
      );
    }
    return _InteractiveMessageText(
      text: text,
      style: style,
      linkStyle: effectiveLinkStyle,
      coordinateStyle: coordinateStyle,
      backgroundColor: backgroundColor,
      mentionFor: (_) => mentionStyle(context, style),
      onSecondaryTap: onSecondaryTap,
      onHashtagTap: onHashtagTap ?? (tag) => handleHashtagTap(context, tag),
      selectable: selectable,
    );
  }

  static bool _namesMatch(String a, String b) =>
      a.toLowerCase() == b.toLowerCase();

  static Widget _buildText(
    BuildContext context,
    List<LinkifyElement> elements, {
    required TextStyle style,
    required TextStyle linkStyle,
    required TextStyle Function(String mentionName) mentionFor,
    TextStyle? coordinateStyle,
    Color? backgroundColor,
    bool selectable = true,
    VoidCallback? onSecondaryTap,
    ValueChanged<String>? onHashtagTap,
  }) {
    void onOpen(LinkableElement link) => handleLinkTap(context, link.url);
    final effectiveCoordinateStyle =
        coordinateStyle ??
        defaultCoordinateStyle(
          context,
          style,
          backgroundColor: backgroundColor,
        );

    final children = <InlineSpan>[
      for (final element in elements)
        if (element is MentionElement)
          TextSpan(text: element.text, style: mentionFor(element.text))
        else if (element is HashtagElement)
          TextSpan(
            text: element.text,
            style: linkStyle,
            recognizer: TapGestureRecognizer()
              ..onTap = () {
                if (onHashtagTap != null) {
                  onHashtagTap(element.tag);
                } else {
                  handleHashtagTap(context, element.tag);
                }
              },
            mouseCursor: SystemMouseCursors.click,
          )
        else if (element is CoordinateElement)
          TextSpan(
            text: element.text,
            style: effectiveCoordinateStyle,
            recognizer: _CoordinateGestureRecognizer(
              onTap: () => openCoordinateMap(context, element),
              onLongPress: () => showCoordinateActionSheet(context, element),
            ),
            mouseCursor: SystemMouseCursors.click,
          )
        else if (element is LinkableElement)
          TextSpan(
            text: element.text,
            style: linkStyle,
            recognizer: TapGestureRecognizer()..onTap = () => onOpen(element),
            mouseCursor: SystemMouseCursors.click,
          )
        else
          TextSpan(text: element.text, style: style),
    ];
    final span = TextSpan(children: children);

    if (selectable && PlatformInfo.isDesktop) {
      final selectableText = SelectableText.rich(span);
      if (onSecondaryTap == null) return selectableText;
      return Listener(
        onPointerDown: (event) {
          if (event.buttons & kSecondaryMouseButton != 0) onSecondaryTap();
        },
        behavior: HitTestBehavior.translucent,
        child: selectableText,
      );
    }
    return Text.rich(span);
  }

  static void openCoordinateMap(
    BuildContext context,
    CoordinateElement coordinate,
  ) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CoordinateMapScreen(
          latitude: coordinate.latitude,
          longitude: coordinate.longitude,
          label: coordinate.text,
        ),
      ),
    );
  }

  static Future<void> copyCoordinateLocation(
    BuildContext context,
    String text,
  ) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    showDismissibleSnackBar(
      context,
      content: Text(context.l10n.coordinate_copied),
    );
  }

  static Future<void> openCoordinateInExternalMaps(
    BuildContext context,
    double latitude,
    double longitude,
  ) async {
    final uri = buildExternalMapUri(latitude, longitude);
    try {
      if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        if (context.mounted) {
          showDismissibleSnackBar(
            context,
            content: Text(context.l10n.chat_couldNotOpenLink(uri.toString())),
            backgroundColor: Theme.of(context).colorScheme.error,
          );
        }
      }
    } catch (_) {
      if (context.mounted) {
        showDismissibleSnackBar(
          context,
          content: Text(context.l10n.chat_couldNotOpenLink(uri.toString())),
          backgroundColor: Theme.of(context).colorScheme.error,
        );
      }
    }
  }

  static Future<void> showCoordinateActionSheet(
    BuildContext context,
    CoordinateElement coordinate,
  ) {
    return showMeshSheet<void>(
      context,
      builder: (sheetContext) {
        final l10n = sheetContext.l10n;
        return SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                BottomSheetHeader(
                  title: coordinate.text,
                  subtitle: l10n.chat_location,
                ),
                ListTile(
                  leading: const Icon(Icons.copy),
                  title: Text(l10n.coordinate_copyLocation),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    copyCoordinateLocation(context, coordinate.text);
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.open_in_new),
                  title: Text(l10n.coordinate_openInMaps),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    openCoordinateInExternalMaps(
                      context,
                      coordinate.latitude,
                      coordinate.longitude,
                    );
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  static Future<void> handleLinkTap(BuildContext context, String url) async {
    // Show confirmation dialog
    final shouldOpen = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(context.l10n.chat_openLink),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              context.l10n.chat_openLinkConfirmation,
              style: const TextStyle(fontSize: 14),
            ),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                url,
                style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.common_cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.chat_open),
          ),
        ],
      ),
    );

    if (shouldOpen != true) return;

    // Launch URL
    try {
      final uri = Uri.parse(url);
      if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        if (context.mounted) {
          showDismissibleSnackBar(
            context,
            content: Text(context.l10n.chat_couldNotOpenLink(url)),
            backgroundColor: Colors.red,
          );
        }
      }
    } catch (e) {
      if (context.mounted) {
        showDismissibleSnackBar(
          context,
          content: Text(context.l10n.chat_invalidLink),
          backgroundColor: Colors.red,
        );
      }
    }
  }

  /// Opens the tapped `#hashtag` channel, or offers to add it if missing.
  static Future<void> handleHashtagTap(
    BuildContext context,
    String hashtag,
  ) async {
    final channelName = '#$hashtag';
    final connector = context.read<MeshCoreConnector>();

    final existing = connector.channels.where(
      (c) => c.name.toLowerCase() == channelName.toLowerCase(),
    );
    if (existing.isNotEmpty) {
      final channel = existing.first;
      final unread = connector.getUnreadCountForChannelIndex(channel.index);
      connector.markChannelRead(channel.index);
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (context) =>
              ChannelChatScreen(channel: channel, initialUnreadCount: unread),
        ),
      );
      return;
    }

    final shouldAdd = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(dialogContext.l10n.chat_hashtagAddChannelTitle),
        content: Text(
          dialogContext.l10n.chat_hashtagAddChannelConfirm(channelName),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(dialogContext.l10n.common_cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(dialogContext.l10n.common_add),
          ),
        ],
      ),
    );
    if (shouldAdd != true || !context.mounted) return;

    if (!connector.isConnected) {
      showDismissibleSnackBar(
        context,
        content: Text(context.l10n.settings_notConnectedError),
      );
      return;
    }
    if (connector.channels.any(
      (c) => c.name.toLowerCase() == channelName.toLowerCase(),
    )) {
      showDismissibleSnackBar(
        context,
        content: Text(context.l10n.chat_hashtagChannelExists(channelName)),
      );
      return;
    }
    if (utf8ByteLength(channelName) > maxRadioNameBytes) {
      showDismissibleSnackBar(
        context,
        content: Text(context.l10n.channels_nameTooLong(maxRadioNameBytes)),
      );
      return;
    }
    if (connector.isSyncingChannels || !connector.hasLoadedChannels) {
      showDismissibleSnackBar(
        context,
        content: Text(context.l10n.channels_waitForSync),
      );
      return;
    }
    final usedIndices = {
      ...connector.channels.map((c) => c.index),
      ...connector.unconfirmedChannelSlots,
    };
    int? slot;
    for (var i = 0; i < connector.maxChannels; i++) {
      if (!usedIndices.contains(i)) {
        slot = i;
        break;
      }
    }
    if (slot == null) {
      showDismissibleSnackBar(
        context,
        content: Text(context.l10n.channels_noFreeSlots),
      );
      return;
    }
    try {
      await connector.setChannel(
        slot,
        channelName,
        Channel.derivePskFromHashtag(hashtag),
      );
    } catch (e) {
      if (context.mounted) {
        showDismissibleSnackBar(
          context,
          content: Text('$e'),
          backgroundColor: Colors.red,
        );
      }
      return;
    }
    if (context.mounted) {
      showDismissibleSnackBar(
        context,
        content: Text(context.l10n.channels_channelAdded(channelName)),
      );
    }
  }
}

/// Linkified text whose self-mentions gently pulse, flashing a few times
/// when [attention] is set so opening the chat draws the eye to them.
class _MentionPulseText extends StatefulWidget {
  const _MentionPulseText({
    required this.elements,
    required this.style,
    required this.linkStyle,
    required this.selfMentionName,
    required this.attention,
    this.coordinateStyle,
    this.backgroundColor,
    this.onSecondaryTap,
    this.onHashtagTap,
  });

  final List<LinkifyElement> elements;
  final TextStyle style;
  final TextStyle linkStyle;
  final TextStyle? coordinateStyle;
  final Color? backgroundColor;
  final String selfMentionName;
  final bool attention;
  final VoidCallback? onSecondaryTap;
  final ValueChanged<String>? onHashtagTap;

  @override
  State<_MentionPulseText> createState() => _MentionPulseTextState();
}

class _MentionPulseTextState extends State<_MentionPulseText>
    with TickerProviderStateMixin {
  static const Duration _pulsePeriod = Duration(milliseconds: 2600);
  static const Duration _attentionDuration = Duration(milliseconds: 1800);
  static const double _pulseAmplitude = 0.12;
  static const double _attentionAmplitude = 0.45;

  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: _pulsePeriod,
  )..repeat(reverse: true);
  AnimationController? _attention;

  @override
  void initState() {
    super.initState();
    if (!widget.attention) return;
    final attention = AnimationController(
      vsync: this,
      duration: _attentionDuration,
    );
    _attention = attention;
    attention.forward().then((_) {
      if (!mounted) {
        attention.dispose();
        return;
      }
      setState(() => _attention = null);
      attention.dispose();
    });
  }

  @override
  void dispose() {
    _pulse.dispose();
    _attention?.dispose();
    super.dispose();
  }

  /// Three flashes that fade out over the attention window.
  static double _attentionFlash(double t) =>
      (1.0 - t) * (0.5 + 0.5 * math.cos(t * math.pi * 5));

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: _pulse,
      builder: (context, _) {
        final attention = _attention;
        final flash = attention == null
            ? 0.0
            : _attentionFlash(attention.value);
        final alpha =
            (mentionBackgroundAlpha +
                    math.sin(_pulse.value * math.pi) * _pulseAmplitude +
                    flash * _attentionAmplitude)
                .clamp(0.0, 0.92);
        final selfMentionName = widget.selfMentionName;
        return LinkHandler._buildText(
          context,
          widget.elements,
          style: widget.style,
          linkStyle: widget.linkStyle,
          coordinateStyle: widget.coordinateStyle,
          backgroundColor: widget.backgroundColor,
          mentionFor: (name) {
            final base = LinkHandler.mentionStyle(context, widget.style);
            if (!LinkHandler._namesMatch(name, selfMentionName)) return base;
            return base.copyWith(
              backgroundColor: scheme.primary.withValues(alpha: alpha),
              color: Color.lerp(
                scheme.primary,
                scheme.onPrimary,
                ((alpha - 0.62) / 0.3).clamp(0.0, 1.0),
              ),
            );
          },
          onSecondaryTap: widget.onSecondaryTap,
          onHashtagTap: widget.onHashtagTap,
        );
      },
    );
  }
}

/// Extends [TapGestureRecognizer] so Flutter's paragraph/editable semantics
/// recognize it as a tappable link while also forwarding pointers to an owned
/// [LongPressGestureRecognizer] in the same gesture arena.
class _CoordinateGestureRecognizer extends TapGestureRecognizer {
  final LongPressGestureRecognizer _longPress;

  _CoordinateGestureRecognizer({
    required VoidCallback onTap,
    required VoidCallback onLongPress,
  }) : _longPress = LongPressGestureRecognizer()..onLongPress = onLongPress {
    this.onTap = onTap;
  }

  @override
  void addPointer(PointerDownEvent event) {
    super.addPointer(event);
    _longPress.addPointer(event);
  }

  @override
  void dispose() {
    _longPress.dispose();
    super.dispose();
  }
}

class _InteractiveMessageText extends StatefulWidget {
  final String text;
  final TextStyle style;
  final TextStyle? linkStyle;
  final TextStyle? coordinateStyle;
  final Color? backgroundColor;
  final VoidCallback? onSecondaryTap;
  final ValueChanged<String>? onHashtagTap;
  final TextStyle Function(String mentionName) mentionFor;
  final bool selectable;

  const _InteractiveMessageText({
    required this.text,
    required this.style,
    required this.mentionFor,
    this.linkStyle,
    this.coordinateStyle,
    this.backgroundColor,
    this.onSecondaryTap,
    this.onHashtagTap,
    this.selectable = true,
  });

  @override
  State<_InteractiveMessageText> createState() =>
      _InteractiveMessageTextState();
}

class _InteractiveMessageTextState extends State<_InteractiveMessageText> {
  late List<({LinkifyElement element, GestureRecognizer? recognizer})> _items;
  bool _hasSelection = false;
  bool _rightPress = false;
  int? _menuPointer;
  FocusNode? _focusNode;
  TextSpan? _lastSpan;

  @override
  void initState() {
    super.initState();
    _rebuildItems();
  }

  @override
  void didUpdateWidget(covariant _InteractiveMessageText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      _disposeRecognizers();
      _rebuildItems();
    }
  }

  @override
  void dispose() {
    _disposeRecognizers();
    _focusNode?.dispose();
    super.dispose();
  }

  // SelectableText clears its selection on focus loss without calling
  // onSelectionChanged.
  void _handleFocusChanged() {
    if (!_focusNode!.hasFocus &&
        SchedulerBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _hasSelection = false;
    }
  }

  void _disposeRecognizers() {
    for (final item in _items) {
      item.recognizer?.dispose();
    }
    _items = const [];
  }

  void _rebuildItems() {
    const options = LinkifyOptions(humanize: false, defaultToHttps: false);
    var elements = CoordinateParser.linkifyWithCoordinates(widget.text);
    elements = const MentionLinkifier().parse(elements, options);
    elements = const HashtagLinkifier().parse(elements, options);
    _items = [
      for (final element in elements)
        (element: element, recognizer: _createRecognizer(element)),
    ];
  }

  GestureRecognizer? _createRecognizer(LinkifyElement element) {
    if (element is CoordinateElement) {
      return _CoordinateGestureRecognizer(
        onTap: () {
          if (!mounted) return;
          LinkHandler.openCoordinateMap(context, element);
        },
        onLongPress: () {
          if (!mounted) return;
          LinkHandler.showCoordinateActionSheet(context, element);
        },
      );
    }
    if (element is HashtagElement) {
      return TapGestureRecognizer()
        ..onTap = () {
          if (!mounted) return;
          widget.onHashtagTap?.call(element.tag);
        };
    }
    if (element is LinkableElement) {
      return TapGestureRecognizer()
        ..onTap = () {
          if (!mounted) return;
          LinkHandler.handleLinkTap(context, element.url);
        };
    }
    return null;
  }

  InlineSpan _buildElementSpan(
    ({LinkifyElement element, GestureRecognizer? recognizer}) item,
    TextStyle effectiveLinkStyle,
    TextStyle effectiveCoordinateStyle,
  ) {
    final element = item.element;
    if (element is MentionElement) {
      return TextSpan(
        text: element.text,
        style: widget.mentionFor(element.text),
      );
    }
    if (element is CoordinateElement) {
      return TextSpan(
        text: element.text,
        style: effectiveCoordinateStyle,
        recognizer: item.recognizer,
        mouseCursor: SystemMouseCursors.click,
      );
    }
    if (element is HashtagElement) {
      final tappable = widget.onHashtagTap != null;
      return TextSpan(
        text: element.text,
        style: tappable ? effectiveLinkStyle : widget.style,
        recognizer: tappable ? item.recognizer : null,
        mouseCursor: tappable ? SystemMouseCursors.click : null,
      );
    }
    if (element is LinkableElement) {
      return TextSpan(
        text: element.text,
        style: effectiveLinkStyle,
        recognizer: item.recognizer,
        mouseCursor: SystemMouseCursors.click,
      );
    }
    return TextSpan(text: element.text, style: widget.style);
  }

  @override
  Widget build(BuildContext context) {
    final effectiveLinkStyle =
        widget.linkStyle ?? LinkHandler.defaultLinkStyle(context, widget.style);
    final effectiveCoordinateStyle =
        widget.coordinateStyle ??
        LinkHandler.defaultCoordinateStyle(
          context,
          widget.style,
          backgroundColor: widget.backgroundColor,
        );
    final span = TextSpan(
      style: widget.style,
      children: [
        for (final item in _items)
          _buildElementSpan(item, effectiveLinkStyle, effectiveCoordinateStyle),
      ],
    );

    // SelectableText drops its selection when the span changes, without
    // calling onSelectionChanged.
    if (PlatformInfo.isDesktopBrowser && span != _lastSpan) {
      _lastSpan = span;
      _hasSelection = false;
    }

    if (widget.selectable && PlatformInfo.usesDesktopInput) {
      // In a desktop browser the right-click opens the message sheet, and the
      // text's own Copy toolbar would cover it; with text selected, it keeps
      // the browser menu, to copy it.
      final selectable = PlatformInfo.isDesktopBrowser
          ? SelectableText.rich(
              span,
              contextMenuBuilder: null,
              focusNode: _focusNode ??= FocusNode(skipTraversal: true)
                ..addListener(_handleFocusChanged),
              onSelectionChanged: (selection, cause) {
                // A right-click selects the word under it; that alone does
                // not count.
                if (_rightPress &&
                    cause == SelectionChangedCause.tap &&
                    !selection.isCollapsed) {
                  return;
                }
                _hasSelection = !selection.isCollapsed;
              },
            )
          : SelectableText.rich(span);
      if (widget.onSecondaryTap == null) return selectable;
      return Listener(
        onPointerDown: (event) {
          _rightPress = event.buttons & kSecondaryMouseButton != 0;
          if (_rightPress && _hasSelection) {
            RightClickMenuArea.keepBrowserMenu();
          }
          _menuPointer = _rightPress && !_hasSelection ? event.pointer : null;
        },
        // Opened on release: the text takes focus when the button goes up,
        // so a sheet opened on press would lose it and Escape would not
        // close it.
        onPointerUp: (event) {
          if (event.pointer == _menuPointer) widget.onSecondaryTap?.call();
        },
        behavior: HitTestBehavior.translucent,
        child: selectable,
      );
    }

    return Text.rich(span);
  }
}
