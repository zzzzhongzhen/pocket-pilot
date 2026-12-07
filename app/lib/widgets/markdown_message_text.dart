import 'package:material_ui/material_ui.dart';

/// M5d · 零第三方依赖轻量 Markdown 排版组件：
/// 支持标题（`#` / `##` / `###`）、无序/有序列表、围栏代码块（` ``` `）、行内加粗（`**text**`）与行内代码（`` `code` ``），
/// 彻底告别 AI 长回复挤成一大坨纯文本的问题。
class MarkdownMessageText extends StatelessWidget {
  const MarkdownMessageText({
    super.key,
    required this.data,
    this.textColor,
  });

  final String data;
  final Color? textColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final baseColor = textColor ?? colors.onSurface;
    final baseStyle = TextStyle(
      color: baseColor,
      fontSize: 14.5,
      height: 1.52,
    );

    final blocks = _parseBlocks(data);
    if (blocks.isEmpty) {
      return SelectableText(data, style: baseStyle);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < blocks.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          _buildBlock(context, blocks[i], baseStyle, colors),
        ],
      ],
    );
  }

  Widget _buildBlock(
    BuildContext context,
    _MdBlock block,
    TextStyle baseStyle,
    ColorScheme colors,
  ) {
    switch (block) {
      case _CodeBlock(:final language, :final content):
        return Container(
          width: double.infinity,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: colors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (language.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    language.toUpperCase(),
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: colors.onSurfaceVariant,
                      letterSpacing: 0.6,
                    ),
                  ),
                ),
              SelectableText(
                content,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  height: 1.4,
                  color: colors.onSurface,
                ),
              ),
            ],
          ),
        );

      case _HeadingBlock(:final level, :final text):
        final fontSize = switch (level) {
          1 => 17.0,
          2 => 15.5,
          _ => 14.5,
        };
        return SelectableText.rich(
          TextSpan(
            children: _parseInline(
              text,
              baseStyle.copyWith(
                fontSize: fontSize,
                fontWeight: FontWeight.w700,
                height: 1.35,
              ),
              colors,
            ),
          ),
        );

      case _ListItemBlock(:final marker, :final text):
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: marker.length > 2 ? 22 : 16,
              child: Text(
                marker,
                style: baseStyle.copyWith(
                  fontWeight: FontWeight.w600,
                  color: colors.primary,
                ),
              ),
            ),
            Expanded(
              child: SelectableText.rich(
                TextSpan(children: _parseInline(text, baseStyle, colors)),
              ),
            ),
          ],
        );

      case _ParagraphBlock(:final text):
        return SelectableText.rich(
          TextSpan(children: _parseInline(text, baseStyle, colors)),
        );
    }
  }

  static List<_MdBlock> _parseBlocks(String input) {
    final lines = input.replaceAll('\r\n', '\n').split('\n');
    final blocks = <_MdBlock>[];
    final paraBuf = <String>[];
    var inCode = false;
    var codeLang = '';
    final codeBuf = <String>[];

    void flushParagraph() {
      if (paraBuf.isEmpty) return;
      final joined = paraBuf.join('\n').trim();
      if (joined.isNotEmpty) {
        blocks.add(_ParagraphBlock(joined));
      }
      paraBuf.clear();
    }

    final headingRe = RegExp(r'^(#{1,3})\s+(.+)$');
    final bulletRe = RegExp(r'^[-*•]\s+(.+)$');
    final orderedRe = RegExp(r'^(\d+\.)\s+(.+)$');

    for (final rawLine in lines) {
      final trimmed = rawLine.trim();
      if (trimmed.startsWith('```')) {
        if (!inCode) {
          flushParagraph();
          inCode = true;
          codeLang = trimmed.substring(3).trim();
          codeBuf.clear();
        } else {
          blocks.add(_CodeBlock(codeLang, codeBuf.join('\n')));
          inCode = false;
          codeLang = '';
          codeBuf.clear();
        }
        continue;
      }

      if (inCode) {
        codeBuf.add(rawLine);
        continue;
      }

      if (trimmed.isEmpty) {
        flushParagraph();
        continue;
      }

      final hMatch = headingRe.firstMatch(trimmed);
      if (hMatch != null) {
        flushParagraph();
        blocks.add(_HeadingBlock(hMatch.group(1)!.length, hMatch.group(2)!));
        continue;
      }

      final bMatch = bulletRe.firstMatch(trimmed);
      if (bMatch != null) {
        flushParagraph();
        blocks.add(_ListItemBlock('•', bMatch.group(1)!));
        continue;
      }

      final oMatch = orderedRe.firstMatch(trimmed);
      if (oMatch != null) {
        flushParagraph();
        blocks.add(_ListItemBlock(oMatch.group(1)!, oMatch.group(2)!));
        continue;
      }

      paraBuf.add(rawLine);
    }

    if (inCode && codeBuf.isNotEmpty) {
      blocks.add(_CodeBlock(codeLang, codeBuf.join('\n')));
    }
    flushParagraph();
    return blocks;
  }

  static List<InlineSpan> _parseInline(
    String text,
    TextStyle baseStyle,
    ColorScheme colors,
  ) {
    final spans = <InlineSpan>[];
    final tokenRe = RegExp(r'(\*\*[^*]+\*\*|`[^`]+`)');
    var cursor = 0;

    for (final match in tokenRe.allMatches(text)) {
      if (match.start > cursor) {
        spans.add(
          TextSpan(text: text.substring(cursor, match.start), style: baseStyle),
        );
      }
      final token = match.group(0)!;
      if (token.startsWith('**') && token.endsWith('**') && token.length > 4) {
        spans.add(
          TextSpan(
            text: token.substring(2, token.length - 2),
            style: baseStyle.copyWith(fontWeight: FontWeight.w700),
          ),
        );
      } else if (token.startsWith('`') &&
          token.endsWith('`') &&
          token.length > 2) {
        spans.add(
          TextSpan(
            text: ' ${token.substring(1, token.length - 1)} ',
            style: baseStyle.copyWith(
              fontFamily: 'monospace',
              fontSize: (baseStyle.fontSize ?? 14.5) - 1.5,
              backgroundColor: colors.surfaceContainerHighest,
              color: colors.primary,
            ),
          ),
        );
      } else {
        spans.add(TextSpan(text: token, style: baseStyle));
      }
      cursor = match.end;
    }

    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor), style: baseStyle));
    }
    return spans;
  }
}

sealed class _MdBlock {
  const _MdBlock();
}

final class _HeadingBlock extends _MdBlock {
  const _HeadingBlock(this.level, this.text);
  final int level;
  final String text;
}

final class _ListItemBlock extends _MdBlock {
  const _ListItemBlock(this.marker, this.text);
  final String marker;
  final String text;
}

final class _CodeBlock extends _MdBlock {
  const _CodeBlock(this.language, this.content);
  final String language;
  final String content;
}

final class _ParagraphBlock extends _MdBlock {
  const _ParagraphBlock(this.text);
  final String text;
}
