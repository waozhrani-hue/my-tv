import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../theme.dart';
import 'common.dart';

/// What a film or a series is, shown before anything plays: artwork, the
/// facts, the buttons, and the story. Shared by both so they read the same.
///
/// [details] may be null while it is still being fetched, or empty when the
/// provider knows nothing. Neither holds the [actions] back - someone who
/// already knows what they want should not wait for a synopsis.
class TitleInfo extends StatelessWidget {
  const TitleInfo({
    super.key,
    required this.item,
    required this.details,
    required this.actions,
    this.extraFact,
  });

  final MediaItem item;
  final MediaDetails? details;
  final List<Widget> actions;

  /// One more fact for the line under the title, such as an episode count.
  final String? extraFact;

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 640;
    final poster = ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: SizedBox(
        width: wide ? 200 : 104,
        height: wide ? 300 : 156,
        child: ColoredBox(
          color: AppTheme.surfaceHigh,
          child: ChannelLogo(
            url: item.logo ?? details?.cover,
            name: item.name,
            size: null,
            radius: 12,
            fit: BoxFit.cover,
          ),
        ),
      ),
    );

    final heading = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          item.name,
          style: TextStyle(
            fontSize: wide ? 24 : 18,
            height: 1.25,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.3,
          ),
        ),
        const SizedBox(height: 10),
        _Facts(details: details, extra: extraFact, group: item.group),
      ],
    );
    final buttons = Wrap(spacing: 10, runSpacing: 10, children: actions);
    final story = _Story(details: details);

    return Padding(
      padding: EdgeInsets.fromLTRB(wide ? 24 : 16, 16, wide ? 24 : 16, 12),
      child: wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                poster,
                const SizedBox(width: 26),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      heading,
                      const SizedBox(height: 20),
                      buttons,
                      story,
                    ],
                  ),
                ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    poster,
                    const SizedBox(width: 16),
                    Expanded(child: heading),
                  ],
                ),
                const SizedBox(height: 16),
                buttons,
                story,
              ],
            ),
    );
  }
}

class _Facts extends StatelessWidget {
  const _Facts({
    required this.details,
    required this.extra,
    required this.group,
  });

  final MediaDetails? details;
  final String? extra;
  final String? group;

  @override
  Widget build(BuildContext context) {
    final about = details;
    final category = (group ?? '').trim();
    final facts = [
      ?about?.year,
      if (about?.duration case final d?) formatRuntime(d),
      ?extra,
      // The provider's own category stands in until a genre is known.
      ?about?.genre ?? (category.isEmpty ? null : category),
    ];
    final style = TextStyle(
      fontSize: 13,
      height: 1.4,
      color: Colors.white.withValues(alpha: 0.6),
    );

    return Wrap(
      spacing: 14,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (about?.rating case final rating?)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.star_rounded,
                size: 16,
                color: Color(0xFFFFC53D),
              ),
              const SizedBox(width: 4),
              Text(
                rating.toStringAsFixed(1),
                style: style.copyWith(
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        for (final fact in facts) Text(fact, style: style),
      ],
    );
  }
}

class _Story extends StatelessWidget {
  const _Story({required this.details});

  final MediaDetails? details;

  @override
  Widget build(BuildContext context) {
    final about = details;
    if (about == null) {
      return const Padding(
        padding: EdgeInsets.only(top: 22),
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2.2),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (about.plot case final plot?)
          Padding(
            padding: const EdgeInsets.only(top: 20),
            child: Text(
              plot,
              // Follows the text, not the app: many of these are in Arabic.
              textDirection: directionOf(plot),
              style: TextStyle(
                fontSize: 14,
                height: 1.6,
                color: Colors.white.withValues(alpha: 0.78),
              ),
            ),
          ),
        if (about.cast case final cast?) _credit('Cast', cast),
        if (about.director case final director?) _credit('Director', director),
      ],
    );
  }

  Widget _credit(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '$label  ',
              style: TextStyle(color: Colors.white.withValues(alpha: 0.45)),
            ),
            TextSpan(text: value),
          ],
        ),
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 13,
          height: 1.5,
          color: Colors.white.withValues(alpha: 0.75),
        ),
      ),
    );
  }
}

/// `1h 45m`, or `52m` under an hour.
String formatRuntime(Duration d) {
  final hours = d.inHours;
  final minutes = d.inMinutes.remainder(60);
  return hours > 0 ? '${hours}h ${minutes}m' : '${d.inMinutes}m';
}

/// Right-to-left when the first letter found is Arabic or Hebrew.
TextDirection directionOf(String text) {
  final letter = RegExp(r'\p{L}', unicode: true).firstMatch(text)?.group(0);
  final code = letter?.codeUnitAt(0) ?? 0;
  final rtl =
      (code >= 0x0590 && code <= 0x08FF) || (code >= 0xFB1D && code <= 0xFEFC);
  return rtl ? TextDirection.rtl : TextDirection.ltr;
}
