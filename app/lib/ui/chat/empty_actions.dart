// The controls of the new-chat empty state.
//
// - Primary: at most one, and only when the screen has a way forward of its
//   own (「重新连接」). A brand-filled pill.
// - Secondary: the workspace chip and the new chat's options (folder, preset,
//   permissions) — quiet chips of one size: a faint fill, no shadow, muted text.
// - Suggestions: quiet cards with a tinted glyph, a title and one line of
//   what they do; under them one tip line.
//
// The pill and the chips share the height, the side insets and the type
// metrics, so a state change (connected ↔ failed) swaps them in place.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import '../../desktop/platform.dart';
import '../../desktop/ui/desktop_bits.dart';
import '../../l10n/l10n.dart';
import '../common/fade_in.dart';
import '../common/pressable.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'empty_state.dart' show ChatSuggestion;

/// The sizes every empty-state control shares (measured in
/// `test/chat/empty_actions_test.dart`).
abstract final class EmptyActions {
  /// Height at 1× text; grows with the text, equally for both tiers.
  static const height = 36.0;

  /// Side padding of a pill, the same on both sides.
  static const inset = 14.0;

  /// Vertical padding (only matters once large text outgrows [height]).
  static const padV = 6.0;

  static const iconSize = 16.0;
  static const iconGap = 6.0;

  /// Room a Rounded glyph leaves inside its box at [iconSize] (~1.3 at 16):
  /// the leading icon's side gets that much less padding so both sides read
  /// the same.
  static const leadingAir = 1.0;

  /// A trailing chevron (`expand_more`, 18) carries ~4.5 of air on its side.
  static const chevronSize = 18.0;
  static const chevronAir = 4.0;

  /// Between suggestion chips, across and down.
  static const gap = 8.0;

  /// The one type style of both tiers (14 / 1.55): equal line heights keep
  /// the tiers equally tall at every text size.
  static TextStyle? labelStyle(BuildContext context) => Theme.of(context).textTheme.bodyMedium;
}

/// The quiet chip's fill: the filter capsules' unselected tone.
Color quietChipFill(ThemeData theme) => theme.brightness == Brightness.dark
    ? Colors.white.withValues(alpha: 0.07)
    : theme.colorScheme.onSurface.withValues(alpha: 0.05);

/// Shared shell of both tiers: a stadium [Material] with an ink ripple and
/// the 0.97 press, one row of content, [EmptyActions.height] tall.
class _Pill extends StatelessWidget {
  const _Pill({
    required this.color,
    required this.onTap,
    required this.padding,
    required this.child,
    required this.semanticsLabel,
    this.onTapHint,
    this.enabled = true,
    this.expand = false,
  });

  final Color color;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry padding;
  final Widget child;
  final String semanticsLabel;
  final String? onTapHint;
  final bool enabled;

  /// Fill the width given (a grid cell) and centre the content.
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final tap = enabled ? onTap : null;
    return Semantics(
      button: true,
      enabled: tap != null,
      label: semanticsLabel,
      onTapHint: tap == null ? null : onTapHint,
      onTap: tap,
      excludeSemantics: true,
      child: Pressable(
        enabled: tap != null,
        child: Material(
          color: color,
          shape: const StadiumBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: tap,
            customBorder: const StadiumBorder(),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: EmptyActions.height),
              // Shrinks to the content, or (expand) fills the cell and
              // centres it: equal room on both sides either way.
              child: Align(
                widthFactor: expand ? null : 1,
                heightFactor: 1,
                child: Padding(padding: padding, child: child),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Tier 1: the empty state's one primary action, a brand-filled pill.
class EmptyPrimaryPill extends StatelessWidget {
  const EmptyPrimaryPill({super.key, required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return _Pill(
      color: scheme.primary,
      onTap: onTap,
      semanticsLabel: label,
      padding: const EdgeInsets.symmetric(horizontal: EmptyActions.inset + 4, vertical: EmptyActions.padV),
      child: Text(
        label,
        maxLines: 1,
        style: EmptyActions.labelStyle(context)?.copyWith(color: scheme.onPrimary, fontWeight: FontWeight.w600),
      ),
    );
  }
}

/// Tier 2: a quiet chip — [icon], one line of [label], an optional
/// [trailing] chevron. Shrinks to its content unless [expand].
class QuietChip extends StatelessWidget {
  const QuietChip({
    super.key,
    required this.label,
    this.icon,
    this.trailing,
    this.onTap,
    this.enabled = true,
    this.expand = false,
    this.semanticsLabel,
    this.onTapHint,
  });

  final String label;
  final IconData? icon;

  /// A chevron that says "this opens a choice".
  final IconData? trailing;
  final VoidCallback? onTap;
  final bool enabled;
  final bool expand;

  /// Read instead of [label].
  final String? semanticsLabel;
  final String? onTapHint;

  /// The padding that makes both sides read the same (see [EmptyActions]).
  static EdgeInsetsDirectional paddingFor({bool icon = false, bool trailing = false}) => EdgeInsetsDirectional.fromSTEB(
    EmptyActions.inset - (icon ? EmptyActions.leadingAir : 0),
    EmptyActions.padV,
    EmptyActions.inset - (trailing ? EmptyActions.chevronAir : 0),
    EmptyActions.padV,
  );

  /// The width a chip needs to show [label] whole.
  static double widthFor(BuildContext context, String label, {bool icon = false, bool trailing = false}) {
    final painter = TextPainter(
      text: TextSpan(text: label, style: EmptyActions.labelStyle(context)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return paddingFor(icon: icon, trailing: trailing).horizontal +
        width +
        (icon ? EmptyActions.iconSize + EmptyActions.iconGap : 0) +
        (trailing ? EmptyActions.chevronSize + 2 : 0);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    return _Pill(
      color: quietChipFill(theme),
      onTap: onTap,
      enabled: enabled,
      expand: expand,
      semanticsLabel: semanticsLabel ?? label,
      onTapHint: onTapHint,
      padding: paddingFor(icon: icon != null, trailing: trailing != null),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: EmptyActions.iconSize, color: muted),
            const SizedBox(width: EmptyActions.iconGap),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: EmptyActions.labelStyle(context)?.copyWith(color: muted),
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: 2),
            Icon(trailing, size: EmptyActions.chevronSize, color: muted),
          ],
        ],
      ),
    );
  }
}

/// The colour family of a suggestion's glyph badge. Each suggestion is its own
/// kind of start, so each carries one calm hue; none of them is an accent.
enum SuggestionTint { teal, violet, amber, blue }

/// The badge colour of [tint], readable on the card in both themes.
Color suggestionTintColor(BuildContext context, SuggestionTint tint) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  final dsh = DshColors.of(context);
  return switch (tint) {
    SuggestionTint.teal => dsh.success,
    SuggestionTint.violet => dark ? DshPalette.duskLift : DshPalette.dusk,
    SuggestionTint.amber => dsh.warning,
    SuggestionTint.blue => dsh.info,
  };
}

/// Sizes of the suggestion cards (measured in `test/chat/empty_actions_test.dart`).
abstract final class SuggestionCardMetrics {
  /// Between cards, across and down.
  static const gap = 10.0;

  static const padH = 12.0;
  static const padV = 12.0;

  /// The tinted square at the card's start, and the glyph in it.
  static const badge = 34.0;
  static const glyph = 18.0;

  /// Badge → text.
  static const badgeGap = 12.0;

  /// The trailing circle: gap, box, and glyph.
  static const arrowGap = 8.0;
  static const arrow = 28.0;
  static const arrowGlyph = 16.0;

  /// A slightly smaller circle for full-width phones where the regular one
  /// would crowd the detail line, but hiding it is not yet necessary.
  static const cozyArrowGap = 6.0;
  static const cozyArrow = 24.0;
  static const cozyArrowGlyph = 14.0;

  /// Narrow (compact) cards drop the trailing circle and take one step less
  /// padding and badge, so the title and detail stay whole instead of wrapping
  /// a single orphan glyph.
  static const compactPadH = 9.0;
  static const compactPadV = 10.0;
  static const compactBadge = 28.0;
  static const compactGlyph = 16.0;
  static const compactBadgeGap = 8.0;
  static const compactTitleSize = 13.0;

  /// What a card spends beside its text at each density: both paddings, the
  /// badge and its gap, plus the trailing circle when it carries one.
  static const regularInset = padH * 2 + badge + badgeGap + arrowGap + arrow;
  static const cozyInset = padH * 2 + badge + badgeGap + cozyArrowGap + cozyArrow;
  static const compactInset = compactPadH * 2 + compactBadge + compactBadgeGap;

  /// Below this a cell leaves the text too little room beside the badge, and
  /// the cards go one per row instead.
  static const minCell = 150.0;

  /// Desktop uses slightly roomier frosted cards and gutters.
  static const desktopGap = 12.0;
  static const desktopPadH = 14.0;
  static const desktopPadV = 13.0;
  static const desktopBadge = 36.0;
}

/// The title style of a suggestion card. Compact cards set the stock 14 down
/// one step to 13; packs whose own title is already smaller keep their size.
TextStyle? suggestionTitleStyle(BuildContext context, {required bool plain, bool dense = false}) {
  final base = Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: plain ? FontWeight.w600 : null);
  if (!dense) return base;
  final size = base?.fontSize ?? 14.0;
  return base?.copyWith(
    fontSize: size > SuggestionCardMetrics.compactTitleSize ? SuggestionCardMetrics.compactTitleSize : size,
  );
}

/// Whether [text] lays out on one line within [maxWidth].
bool _fitsOnOneLine(
  String text,
  TextStyle? style, {
  required double maxWidth,
  required TextScaler textScaler,
  required TextDirection textDirection,
}) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: textDirection,
    textScaler: textScaler,
    maxLines: 1,
  )..layout(maxWidth: math.max(0.0, maxWidth));
  final ok = !painter.didExceedMaxLines;
  painter.dispose();
  return ok;
}

/// The natural width of [text] on one line.
double _textWidth(
  String text,
  TextStyle? style, {
  required TextScaler textScaler,
  required TextDirection textDirection,
}) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: textDirection,
    textScaler: textScaler,
    maxLines: 1,
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
}

/// Breaks a title that is too wide for one line into two evenly balanced lines:
/// at a space when there is one, otherwise between wide (CJK) glyphs around the
/// middle. Returns null when the title already fits on one line, or when there
/// is no sensible break (a single long word), in which case the text wraps
/// naturally. The semantics label always keeps the unbroken title.
String? _balancedSuggestionTitle({
  required String label,
  required TextStyle? style,
  required double maxWidth,
  required TextScaler textScaler,
  required TextDirection textDirection,
}) {
  if (maxWidth <= 0) return null;
  if (_textWidth(label, style, textScaler: textScaler, textDirection: textDirection) <= maxWidth) return null;
  final runes = label.runes.toList(growable: false);
  if (runes.length < 2) return null;
  bool isSpace(int rune) => rune == 0x20 || rune == 0x09 || rune == 0x0A || rune == 0x0D;
  (String, String)? best;
  var bestOverflow = true;
  var bestWidest = double.infinity;
  var bestImbalance = double.infinity;
  var bestAtSpace = false;
  void consider(String left, String right, {required bool atSpace}) {
    final l = left.trim();
    final r = right.trim();
    if (l.isEmpty || r.isEmpty) return;
    final lw = _textWidth(l, style, textScaler: textScaler, textDirection: textDirection);
    final rw = _textWidth(r, style, textScaler: textScaler, textDirection: textDirection);
    final overflow = lw > maxWidth + 0.5 || rw > maxWidth + 0.5;
    final widest = math.max(lw, rw);
    final imbalance = (lw - rw).abs();
    final better = best == null ||
        (overflow != bestOverflow
            ? !overflow
            : widest < bestWidest - 0.5
                ? true
                : widest > bestWidest + 0.5
                    ? false
                    : atSpace != bestAtSpace
                        ? atSpace
                        : imbalance < bestImbalance - 0.5);
    if (better) {
      best = (l, r);
      bestOverflow = overflow;
      bestWidest = widest;
      bestImbalance = imbalance;
      bestAtSpace = atSpace;
    }
  }

  for (var i = 1; i < runes.length; i++) {
    if (isSpace(runes[i])) {
      consider(String.fromCharCodes(runes.sublist(0, i)), String.fromCharCodes(runes.sublist(i + 1)), atSpace: true);
    }
  }
  for (var i = 1; i < runes.length; i++) {
    final before = runes[i - 1];
    final after = runes[i];
    if (!isSpace(before) && !isSpace(after) && before > 0x7F && after > 0x7F) {
      consider(String.fromCharCodes(runes.sublist(0, i)), String.fromCharCodes(runes.sublist(i)), atSpace: false);
    }
  }
  if (best == null) return null;
  return '${best!.$1}\n${best!.$2}';
}

/// The hairline around a quiet card: the same weight as the chips' fill.
Color quietCardRim(ThemeData theme) => theme.brightness == Brightness.dark
    ? Colors.white.withValues(alpha: 0.08)
    : theme.colorScheme.onSurface.withValues(alpha: 0.06);

/// One suggestion: a tinted glyph badge at the start, and beside it a short
/// title over one line of what it will do, in a low quiet card. The whole
/// card is the target.
class SuggestionCard extends StatelessWidget {
  const SuggestionCard({
    super.key,
    required this.suggestion,
    required this.onTap,
    this.enabled = true,
    this.showDetail = true,
    this.detailMaxLines = 1,
    this.dense = false,
    this.smallArrow = false,
    this.displayTitle,
    this.titleMaxLines,
  });

  final ChatSuggestion suggestion;
  final VoidCallback onTap;
  final bool enabled;

  /// The line under the title; the grid turns it off for every card at once
  /// when one of them would wrap (a narrow phone, large text). Screen readers
  /// hear it either way.
  final bool showDetail;

  /// 2 under a theme pack whose type is too wide for one line (see [SuggestionCards]).
  final int detailMaxLines;

  /// Compact metrics for narrow cards: no trailing circle, a smaller badge, a
  /// tighter inset and a 13-step title (see [SuggestionCards]).
  final bool dense;

  /// Uses the 24-step trailing circle instead of the 28-step one on a
  /// full-width phone where the regular circle would force the detail out.
  final bool smallArrow;

  /// The title to draw when [SuggestionCards] balanced it over two lines; the
  /// original [ChatSuggestion.label] is still what screen readers announce.
  final String? displayTitle;

  /// Overrides the title's line budget; defaults to one line while a detail is
  /// shown and two otherwise.
  final int? titleMaxLines;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;
    final themeStyle = DshThemeStyle.of(context);
    final cardVariant = themeStyle.components.suggestionCardStyle;
    final tint = suggestionTintColor(context, suggestion.tint);
    final detail = suggestion.detail;
    // The pack's card radius, when it names one, replaces each variant's own step.
    OutlinedBorder themed(Color color, double step, double width) => themeStyle.shapeFor(
      BorderRadius.all(Radius.circular(themeStyle.shapes.cardRadius ?? themeStyle.scaleRadius(step))),
      BorderSide(color: color, width: width),
    );
    // The stock mobile palette: four porcelain tiles, each washed with its own
    // accent instead of four identical grey slabs. Packs keep their own style.
    final plain = themeStyle.pack == null;
    final dark = theme.brightness == Brightness.dark;
    final padH = dense ? SuggestionCardMetrics.compactPadH : SuggestionCardMetrics.padH;
    final padV = dense ? SuggestionCardMetrics.compactPadV : SuggestionCardMetrics.padV;
    final badgeSize = dense ? SuggestionCardMetrics.compactBadge : SuggestionCardMetrics.badge;
    final glyphSize = dense ? SuggestionCardMetrics.compactGlyph : SuggestionCardMetrics.glyph;
    final badgeGap = dense ? SuggestionCardMetrics.compactBadgeGap : SuggestionCardMetrics.badgeGap;
    final titleStyle = suggestionTitleStyle(context, plain: plain, dense: dense)?.copyWith(
      color: theme.colorScheme.onSurface,
    );
    final ShapeBorder shape = plain
        ? AppShape.outlined(tint.withValues(alpha: dark ? 0.32 : 0.24), radius: AppShape.xl, width: 1.0)
        : switch (cardVariant) {
            ThemeSuggestionCardStyle.glass => themed(quietCardRim(theme), AppShape.lg, 0.5),
            ThemeSuggestionCardStyle.paper => themed(
              scheme.outlineVariant,
              AppShape.md,
              themeStyle.borderWidth.clamp(0.5, 2.0),
            ),
            ThemeSuggestionCardStyle.outlined => themed(
              scheme.outline,
              AppShape.md,
              themeStyle.borderWidth.clamp(1.0, 2.0),
            ),
            ThemeSuggestionCardStyle.minimal => themed(Colors.transparent, AppShape.sm, 0),
          };
    final cardFill = plain
        ? Color.alphaBlend(tint.withValues(alpha: dark ? 0.15 : 0.075), scheme.surface)
        : switch (cardVariant) {
      ThemeSuggestionCardStyle.glass => quietChipFill(theme),
      ThemeSuggestionCardStyle.paper => scheme.surfaceContainerLow,
      ThemeSuggestionCardStyle.outlined => Colors.transparent,
      ThemeSuggestionCardStyle.minimal => Colors.transparent,
    };
    // Line and bare cards carry one accent: four hues read as noise without a fill to sit on.
    final badgeFill = plain
        ? Color.alphaBlend(tint.withValues(alpha: dark ? 0.26 : 0.18), Colors.white.withValues(alpha: dark ? 0.06 : 0.78))
        : switch (cardVariant) {
      ThemeSuggestionCardStyle.paper || ThemeSuggestionCardStyle.outlined => Colors.transparent,
      ThemeSuggestionCardStyle.minimal => scheme.primary.withValues(alpha: 0.14),
      ThemeSuggestionCardStyle.glass => tint.withValues(alpha: 0.14),
    };
    final iconColor = plain
        ? Color.lerp(tint, dark ? Colors.white : Colors.black, dark ? 0.22 : 0.24)!
        : switch (cardVariant) {
      ThemeSuggestionCardStyle.glass => tint,
      _ => scheme.primary,
    };
    final tap = enabled ? onTap : null;
    if (isDesktop && (themeStyle.pack == null || cardVariant == ThemeSuggestionCardStyle.glass)) {
      return _DesktopGlassSuggestionCard(
        suggestion: suggestion,
        detail: detail,
        showDetail: showDetail,
        detailMaxLines: detailMaxLines,
        tint: tint,
        iconColor: iconColor,
        radius: themeStyle.pack == null
            ? AppShape.radiusLg
            : BorderRadius.all(Radius.circular(themeStyle.shapes.cardRadius ?? themeStyle.scaleRadius(AppShape.lg))),
        onTap: tap,
      );
    }
    return Semantics(
      button: true,
      enabled: tap != null,
      label: detail == null ? suggestion.label : '${suggestion.label}, $detail',
      onTap: tap,
      excludeSemantics: true,
      child: Pressable(
        enabled: tap != null,
        child: Material(
          color: cardFill,
          shape: shape,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: tap,
            customBorder: shape,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: padH,
                vertical: padV,
              ),
              child: Row(
                children: [
                  DecoratedBox(
                    decoration: ShapeDecoration(
                      color: badgeFill,
                      shape: const SquircleBorder(borderRadius: AppShape.radiusSm),
                    ),
                    child: SizedBox.square(
                      dimension: badgeSize,
                      child: Icon(suggestion.icon, size: glyphSize, color: iconColor),
                    ),
                  ),
                  SizedBox(width: badgeGap),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          displayTitle ?? suggestion.label,
                          maxLines: titleMaxLines ?? (showDetail && detail != null ? 1 : 2),
                          overflow: TextOverflow.ellipsis,
                          style: titleStyle,
                        ),
                        if (showDetail && detail != null) ...[
                          const SizedBox(height: 1),
                          Text(
                            detail,
                            maxLines: detailMaxLines,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (plain && !dense) ...[
                    SizedBox(width: smallArrow ? SuggestionCardMetrics.cozyArrowGap : SuggestionCardMetrics.arrowGap),
                    Container(
                      width: smallArrow ? SuggestionCardMetrics.cozyArrow : SuggestionCardMetrics.arrow,
                      height: smallArrow ? SuggestionCardMetrics.cozyArrow : SuggestionCardMetrics.arrow,
                      decoration: BoxDecoration(
                        color: tint.withValues(alpha: dark ? 0.16 : 0.10),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        AppIcons.forward,
                        size: smallArrow ? SuggestionCardMetrics.cozyArrowGlyph : SuggestionCardMetrics.arrowGlyph,
                        color: iconColor,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Desktop frosted-glass starter card: [GlassTier.card] (`blurSigma == 0`) with
/// crisp 0.5px hairline, top specular rim, aligned tinted icon tile, and subtle
/// hover/focus lift isolated in a [RepaintBoundary].
class _DesktopGlassSuggestionCard extends StatefulWidget {
  const _DesktopGlassSuggestionCard({
    required this.suggestion,
    required this.detail,
    required this.showDetail,
    required this.detailMaxLines,
    required this.tint,
    required this.iconColor,
    required this.radius,
    required this.onTap,
  });

  final ChatSuggestion suggestion;
  final String? detail;
  final bool showDetail;
  final int detailMaxLines;
  final Color tint;
  final Color iconColor;
  final BorderRadius radius;
  final VoidCallback? onTap;

  @override
  State<_DesktopGlassSuggestionCard> createState() => _DesktopGlassSuggestionCardState();
}

class _DesktopGlassSuggestionCardState extends State<_DesktopGlassSuggestionCard> {
  bool _hover = false;
  bool _down = false;
  bool _focus = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final base = DshSurfaces.of(context).card;
    final enabled = widget.onTap != null;
    final activeFill = !enabled
        ? base.fill
        : _down
        ? Color.alphaBlend(desktopHoverFill(context, pressed: true), base.fill)
        : _hover
        ? Color.alphaBlend(desktopHoverFill(context), base.fill)
        : base.fill;
    final activeHairline = _focus
        ? desktopFocusRing(context)
        : !enabled
        ? base.hairline
        : (_hover || _down)
        ? (dark ? Colors.white.withValues(alpha: 0.14) : scheme.onSurface.withValues(alpha: 0.12))
        : base.hairline;
    final style = base.copyWith(
      fill: activeFill,
      fallbackFill: activeFill,
      hairline: activeHairline,
      hairlineWidth: _focus ? 1.5 : 0.5,
    );
    final detail = widget.detail;
    return Semantics(
      button: true,
      enabled: enabled,
      label: detail == null ? widget.suggestion.label : '${widget.suggestion.label}, $detail',
      onTap: widget.onTap,
      excludeSemantics: true,
      child: MouseRegion(
        onEnter: enabled ? (_) => setState(() => _hover = true) : null,
        onExit: (_) => setState(() => _hover = false),
        child: FocusableActionDetector(
          enabled: enabled,
          mouseCursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
          onShowFocusHighlight: (value) => setState(() => _focus = value),
          actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onTap?.call())},
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTap: enabled
                ? () {
                    setState(() => _down = false);
                    widget.onTap!();
                  }
                : null,
            child: RepaintBoundary(
              child: Pressable(
                enabled: enabled,
                child: GlassSurface(
                  tier: GlassTier.card,
                  borderRadius: widget.radius,
                  style: style,
                  padding: const EdgeInsets.symmetric(
                    horizontal: SuggestionCardMetrics.desktopPadH,
                    vertical: SuggestionCardMetrics.desktopPadV,
                  ),
                  child: Row(
                    children: [
                      DecoratedBox(
                        decoration: ShapeDecoration(
                          color: widget.tint.withValues(alpha: dark ? 0.18 : 0.12),
                          shape: SquircleBorder(
                            borderRadius: AppShape.radiusSm,
                            side: BorderSide(
                              color: widget.tint.withValues(alpha: dark ? 0.28 : 0.16),
                              width: 0.5,
                            ),
                          ),
                        ),
                        child: SizedBox.square(
                          dimension: SuggestionCardMetrics.desktopBadge,
                          child: Icon(
                            widget.suggestion.icon,
                            size: SuggestionCardMetrics.glyph,
                            color: widget.iconColor,
                          ),
                        ),
                      ),
                      const SizedBox(width: SuggestionCardMetrics.badgeGap),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.suggestion.label,
                              maxLines: widget.showDetail && detail != null ? 1 : 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleSmall?.copyWith(
                                color: scheme.onSurface,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            if (widget.showDetail && detail != null) ...[
                              const SizedBox(height: 2),
                              Text(
                                detail,
                                maxLines: widget.detailMaxLines,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The suggestions as cards: two equal columns edge to edge with the
/// composer, [SuggestionCardMetrics.gap] apart both ways, each row as tall as
/// its taller card. Titles wrap to two lines, so large text keeps two columns
/// until a cell is narrower than [SuggestionCardMetrics.minCell]; then every
/// card takes the full width, one per row.
class SuggestionCards extends StatelessWidget {
  const SuggestionCards({
    super.key,
    required this.suggestions,
    required this.enabled,
    required this.onSuggestion,
    this.firstIndex = 0,
  });

  final List<ChatSuggestion> suggestions;
  final bool enabled;
  final ValueChanged<ChatSuggestion> onSuggestion;

  /// Entrance stagger of the first card (after what is above them).
  final int firstIndex;

  @override
  Widget build(BuildContext context) {
    if (suggestions.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        final desktop = isDesktop;
        final gap = desktop ? SuggestionCardMetrics.desktopGap : SuggestionCardMetrics.gap;
        final padH = desktop ? SuggestionCardMetrics.desktopPadH : SuggestionCardMetrics.padH;
        final badge = desktop ? SuggestionCardMetrics.desktopBadge : SuggestionCardMetrics.badge;
        final themeStyle = DshThemeStyle.of(context);
        final preferGrid = themeStyle.emptyState.suggestionsDisplay == ThemeSuggestionsDisplay.grid;
        final minCell = preferGrid ? 128.0 : SuggestionCardMetrics.minCell;
        final cell = (constraints.maxWidth - gap) / 2;
        final columns = cell >= minCell ? 2 : 1;
        final columnWidth = columns == 2 ? cell : constraints.maxWidth;
        final theme = Theme.of(context);
        final plain = themeStyle.pack == null;
        final titleStyle = suggestionTitleStyle(context, plain: plain);
        final compactTitleStyle = suggestionTitleStyle(context, plain: plain, dense: true);
        final detailStyle = theme.textTheme.bodySmall;
        final textScaler = MediaQuery.textScalerOf(context);
        final textDirection = Directionality.of(context);
        bool fits(String text, TextStyle? style, double width) => _fitsOnOneLine(
          text,
          style,
          maxWidth: width,
          textScaler: textScaler,
          textDirection: textDirection,
        );

        // Room beside the badge in the card's regular dress, and in the
        // arrowless compact dress that can trade the circle for text room.
        final plainRoom = columnWidth - 2 * padH - badge - SuggestionCardMetrics.badgeGap;
        final regularRoom = desktop ? plainRoom : columnWidth - SuggestionCardMetrics.regularInset;
        final cozyRoom = columnWidth - SuggestionCardMetrics.cozyInset;
        bool allFit(double room) => suggestions.every(
          (s) =>
              fits(s.label, titleStyle, room) &&
              (s.detail == null || fits(s.detail!, detailStyle, room)),
        );
        bool titlesFit(double room) => suggestions.every((s) => fits(s.label, titleStyle, room));

        // Responsive dress, chosen by measured text rather than a guessed
        // screen width (so font scale and locale come along for free). The
        // regular card keeps its 28-step circle and 14-step title whenever
        // every title fits beside them, so a full-width phone stays as
        // designed. Only when a title would wrap or lose glyphs does the card
        // go compact: drop the circle, tighten padding/badge and step the
        // title to 13, handing that width back to title and detail. Between
        // the two, a 24-step circle is tried when it alone is enough to keep
        // every detail line.
        // Desktop glass cards and theme packs have no circle to trade, so they
        // only go compact when their titles themselves would be cut.
        final bool dense;
        final bool smallArrow;
        if (desktop) {
          dense = false;
          smallArrow = false;
        } else if (plain) {
          if (!titlesFit(regularRoom)) {
            dense = true;
            smallArrow = false;
          } else if (allFit(regularRoom)) {
            dense = false;
            smallArrow = false;
          } else if (allFit(cozyRoom)) {
            dense = false;
            smallArrow = true;
          } else {
            // Every title fits the regular card, but a detail line does not
            // fit even with the smaller circle: keep the regular title and
            // circle; `oneLine` below hides the details, as before.
            dense = false;
            smallArrow = false;
          }
        } else {
          dense = !titlesFit(plainRoom);
          smallArrow = false;
        }
        final textWidth = dense
            ? columnWidth - SuggestionCardMetrics.compactInset
            : plain && !desktop
                ? (smallArrow ? cozyRoom : regularRoom)
                : plainRoom;

        // Every detail on one line, or none (unless a pack wraps them once).
        final oneLine = suggestions.every((s) => s.detail == null || fits(s.detail!, detailStyle, textWidth));
        // A pack's type can be wider than the app's (a mono UI font): on a phone
        // that would drop every detail, so there they wrap once instead.
        final wrapDetails = !oneLine && themeStyle.pack != null;
        final showDetails = oneLine || wrapDetails;

        Widget card(int i) {
          final s = suggestions[i];
          // A compact card keeps its title on one line when it can. When even
          // that is too wide (large text, a very narrow window), the title is
          // balanced over two lines instead of leaving a lone trailing glyph.
          final compactTitleFits = !dense || fits(s.label, compactTitleStyle, textWidth);
          final displayTitle = dense && !compactTitleFits
              ? _balancedSuggestionTitle(
                  label: s.label,
                  style: compactTitleStyle,
                  maxWidth: textWidth,
                  textScaler: textScaler,
                  textDirection: textDirection,
                )
              : null;
          return FadeSlideIn(
            index: firstIndex + i,
            child: AnimatedOpacity(
              opacity: enabled ? 1 : 0.5,
              duration: AppMotion.of(context, AppMotion.quick),
              child: SuggestionCard(
                suggestion: s,
                enabled: enabled,
                showDetail: showDetails,
                detailMaxLines: wrapDetails ? 2 : 1,
                dense: dense,
                smallArrow: smallArrow,
                displayTitle: displayTitle,
                titleMaxLines: dense ? (compactTitleFits ? 1 : 2) : null,
                onTap: () => onSuggestion(s),
              ),
            ),
          );
        }

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < suggestions.length; i += columns) ...[
              if (i > 0) SizedBox(height: gap),
              if (columns == 1)
                card(i)
              else
                IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: card(i)),
                      SizedBox(width: gap),
                      Expanded(child: i + 1 < suggestions.length ? card(i + 1) : const SizedBox.shrink()),
                    ],
                  ),
                ),
            ],
          ],
        );
      },
    );
  }
}

/// Where the tip line starts (tests pin it so the copy is reproducible).
@visibleForTesting
int Function(int count) tipStart = (count) => math.Random().nextInt(count);

/// How long one tip stays before the next rises in.
const tipDwell = Duration(seconds: 7);

/// One quiet line under the suggestions: a small bulb and one tip about using
/// DSH Go. The tips turn on their own every [tipDwell]; a tap shows the next
/// one at once and starts the wait again. With reduced motion they stay put
/// until tapped. Screen readers get the tip shown, not a live region. Every
/// tip is shown whole: the line is as tall as the longest tip at this width
/// and text size, so nothing is cut and nothing below shifts as tips turn.
class TipLine extends StatefulWidget {
  const TipLine({super.key, required this.tips, this.start});

  final List<String> tips;

  /// First tip shown; defaults to [tipStart].
  final int? start;

  @override
  State<TipLine> createState() => _TipLineState();
}

class _TipLineState extends State<TipLine> with WidgetsBindingObserver {
  late int _index = widget.tips.isEmpty ? 0 : (widget.start ?? tipStart(widget.tips.length)) % widget.tips.length;
  Timer? _turn;
  bool _tickerEnabled = true;
  bool _routeCurrent = true;
  bool _reduced = false;

  /// The longest tip's height, for the tips and layout it was measured with.
  (List<String>, Object, double)? _tallest;

  bool get _many => widget.tips.length > 1;

  bool get _canTurn {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return _many &&
        _tickerEnabled &&
        _routeCurrent &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        !_reduced;
  }

  double _tallestTip(BuildContext context, double width, TextStyle style) {
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final layout = (width, style, scaler, direction);
    if (_tallest case (final tips, final l, final h) when l == layout && listEquals(tips, widget.tips)) return h;
    var tallest = 0.0;
    for (final tip in widget.tips) {
      final painter = TextPainter(
        text: TextSpan(text: tip, style: style),
        textDirection: direction,
        textScaler: scaler,
      )..layout(maxWidth: width);
      if (painter.height > tallest) tallest = painter.height;
      painter.dispose();
    }
    _tallest = (List.of(widget.tips), layout, tallest.ceilToDouble());
    return _tallest!.$3;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    _routeCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    _reduced = AppMotion.reduced(context);
    _schedule();
  }

  @override
  void didUpdateWidget(TipLine old) {
    super.didUpdateWidget(old);
    if (widget.tips.isNotEmpty) _index %= widget.tips.length;
    _schedule(reset: !listEquals(old.tips, widget.tips));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _schedule();

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _turn?.cancel();
    super.dispose();
  }

  /// (Re)starts the wait for the next tip, or stops it where tips don't turn.
  void _schedule({bool reset = false}) {
    if (!_canTurn) {
      _turn?.cancel();
      _turn = null;
      return;
    }
    if (!reset && _turn != null) return;
    _turn?.cancel();
    _turn = Timer(tipDwell, () {
      _turn = null;
      if (!mounted) return;
      _next();
    });
  }

  void _next() {
    setState(() => _index = (_index + 1) % widget.tips.length);
    _schedule(reset: true);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.tips.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final l10n = context.l10n;
    final tip = widget.tips[_index];
    final style = DefaultTextStyle.of(context).style
        .merge(theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary));
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            // Sit the bulb on the first line's centre.
            padding: const EdgeInsets.only(top: 1),
            child: Icon(AppIcons.tip, size: 16, color: dsh.warning),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) => SizedBox(
                height: _tallestTip(context, constraints.maxWidth, style),
                child: ClipRect(
                  child: AnimatedSwitcher(
                    duration: AppMotion.of(context, AppMotion.page),
                    // Out-then-in intervals guarantee the departing tip hits opacity 0
                    // before the next tip fades in, preventing mid-transition ghost overlap.
                    switchInCurve: const Interval(0.45, 1.0, curve: AppMotion.enter),
                    switchOutCurve: const Interval(0.62, 1.0, curve: Curves.easeOut),
                    layoutBuilder: (current, previous) =>
                        Stack(alignment: AlignmentDirectional.topStart, children: [...previous, ?current]),
                    transitionBuilder: (child, animation) => FadeTransition(
                      opacity: animation,
                      child: SlideTransition(
                        position: Tween(begin: const Offset(0, 0.22), end: Offset.zero).animate(animation),
                        child: child,
                      ),
                    ),
                    child: Text(tip, key: ValueKey(_index), style: style),
                  ),
                ),
              ),
            ),
          ),
          if (_many) ...[
            const SizedBox(width: 6),
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(AppIcons.disclosure, size: 14, color: dsh.textTertiary),
            ),
          ],
        ],
      ),
    );
    return Semantics(
      button: _many,
      label: l10n.viewTipLabel(tip),
      onTapHint: _many ? l10n.viewTipNext : null,
      onTap: _many ? _next : null,
      excludeSemantics: true,
      child: isDesktop
          ? (_many
                ? Tooltip(
                    message: l10n.viewTipNext,
                    waitDuration: const Duration(milliseconds: 500),
                    child: DesktopHover(
                      onTap: _next,
                      borderRadius: AppShape.radiusMd,
                      cursor: SystemMouseCursors.click,
                      child: content,
                    ),
                  )
                : content)
          : Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: _many ? _next : null,
                customBorder: const SquircleBorder(borderRadius: AppShape.radiusMd),
                child: content,
              ),
            ),
    );
  }
}

/// One of the new chat's options, light: a small glyph, its value and a
/// caret, with no fill until pressed. A row of them reads as this chat's
/// settings rather than as more buttons.
class SetupItem extends StatelessWidget {
  const SetupItem({
    super.key,
    required this.icon,
    required this.label,
    required this.semanticsLabel,
    required this.onTap,
    this.onTapHint,
  });

  final IconData icon;
  final String label;
  final String semanticsLabel;
  final VoidCallback onTap;
  final String? onTapHint;

  static const height = 32.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final body = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: height),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: muted),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(fontSize: 13, color: muted),
              ),
            ),
            const SizedBox(width: 2),
            Icon(AppIcons.expand, size: 14, color: dsh.textTertiary),
          ],
        ),
      ),
    );
    return Semantics(
      button: true,
      label: semanticsLabel,
      onTapHint: onTapHint,
      onTap: onTap,
      excludeSemantics: true,
      child: isDesktop
          ? DesktopHover(onTap: onTap, borderRadius: AppShape.radiusSm, cursor: SystemMouseCursors.click, child: body)
          : Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: onTap,
                customBorder: const SquircleBorder(borderRadius: AppShape.radiusSm),
                child: body,
              ),
            ),
    );
  }
}
