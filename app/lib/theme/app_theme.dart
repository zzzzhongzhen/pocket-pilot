import 'package:material_ui/material_ui.dart';

/// M9 · Google App 极简纯白风格设计语言（纯白底色 + #F8F9FA 柔和容器 + Google Blue 主色，拒绝霓虹渐变与 AI 炫光）。
class AppTheme {
  const AppTheme._();

  static const Color _googleBlue = Color(0xFF1A73E8);
  static const Color _googleBlueDark = Color(0xFF8AB4F8);

  static const Color _lightCanvas = Color(0xFFFFFFFF);
  static const Color _lightSurface = Color(0xFFFFFFFF);
  static const Color _lightOutline = Color(0xFFDADCE0);

  static const Color _darkCanvas = Color(0xFF131314);
  static const Color _darkSurface = Color(0xFF1E1F20);
  static const Color _darkOutline = Color(0xFF3C4043);

  static ThemeData light() {
    final base = ColorScheme.fromSeed(
      seedColor: _googleBlue,
      brightness: Brightness.light,
      primary: _googleBlue,
      surface: _lightSurface,
    );
    final scheme = base.copyWith(
      primary: _googleBlue,
      onPrimary: Colors.white,
      primaryContainer: const Color(0xFFE8F0FE),
      onPrimaryContainer: const Color(0xFF174EA6),
      secondary: const Color(0xFF5F6368),
      surface: _lightSurface,
      surfaceContainerLowest: _lightSurface,
      surfaceContainerLow: const Color(0xFFF8F9FA),
      surfaceContainer: const Color(0xFFF1F3F4),
      surfaceContainerHigh: const Color(0xFFE8EAED),
      surfaceContainerHighest: const Color(0xFFE0E2E7),
      outline: const Color(0xFF747775),
      outlineVariant: _lightOutline,
    );
    return _buildTheme(
      scheme: scheme,
      scaffoldBg: _lightCanvas,
      cardBorder: _lightOutline,
    );
  }

  static ThemeData dark() {
    final base = ColorScheme.fromSeed(
      seedColor: _googleBlueDark,
      brightness: Brightness.dark,
      primary: _googleBlueDark,
      surface: _darkSurface,
    );
    final scheme = base.copyWith(
      surface: _darkSurface,
      surfaceContainerLowest: _darkCanvas,
      surfaceContainerLow: _darkSurface,
      surfaceContainer: const Color(0xFF28292A),
      surfaceContainerHigh: const Color(0xFF303134),
      surfaceContainerHighest: const Color(0xFF3C4043),
      outlineVariant: _darkOutline,
    );
    return _buildTheme(
      scheme: scheme,
      scaffoldBg: _darkCanvas,
      cardBorder: _darkOutline,
    );
  }

  static ThemeData _buildTheme({
    required ColorScheme scheme,
    required Color scaffoldBg,
    required Color cardBorder,
  }) {
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: scaffoldBg,
      appBarTheme: AppBarTheme(
        backgroundColor: scaffoldBg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0.5,
        centerTitle: false,
        titleTextStyle: TextStyle(
          color: scheme.onSurface,
          fontSize: 18,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.2,
        ),
      ),
      cardTheme: CardThemeData(
        color: scheme.surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: cardBorder, width: 1),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: cardBorder.withValues(alpha: 0.8),
        thickness: 0.8,
        space: 1,
      ),
      chipTheme: ChipThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(999),
        ),
        side: BorderSide(color: cardBorder),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surface,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 10,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: cardBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: cardBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: scheme.primary, width: 1.5),
        ),
      ),
    );
  }
}
