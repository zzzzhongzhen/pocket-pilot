import 'package:material_ui/material_ui.dart';

/// M5d · 清爽极简效率风设计语言（浅灰画布 + 纯白微边框卡片 + 靛蓝主色，自动适配深色模式）。
class AppTheme {
  const AppTheme._();

  static const Color _indigoPrimary = Color(0xFF4F46E5);
  static const Color _indigoDarkPrimary = Color(0xFF818CF8);

  static const Color _lightCanvas = Color(0xFFF6F7FB);
  static const Color _lightSurface = Color(0xFFFFFFFF);
  static const Color _lightOutline = Color(0xFFE5E7EB);

  static const Color _darkCanvas = Color(0xFF0F1117);
  static const Color _darkSurface = Color(0xFF181B24);
  static const Color _darkOutline = Color(0xFF282D3B);

  static ThemeData light() {
    final base = ColorScheme.fromSeed(
      seedColor: _indigoPrimary,
      brightness: Brightness.light,
      primary: _indigoPrimary,
      surface: _lightSurface,
    );
    final scheme = base.copyWith(
      surface: _lightSurface,
      surfaceContainerLowest: _lightSurface,
      surfaceContainerLow: const Color(0xFFFAFBFD),
      surfaceContainer: const Color(0xFFF3F4F8),
      surfaceContainerHigh: const Color(0xFFECEEF5),
      surfaceContainerHighest: const Color(0xFFE6E9F2),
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
      seedColor: _indigoDarkPrimary,
      brightness: Brightness.dark,
      primary: _indigoDarkPrimary,
      surface: _darkSurface,
    );
    final scheme = base.copyWith(
      surface: _darkSurface,
      surfaceContainerLowest: const Color(0xFF12151D),
      surfaceContainerLow: _darkSurface,
      surfaceContainer: const Color(0xFF1E222E),
      surfaceContainerHigh: const Color(0xFF242938),
      surfaceContainerHighest: const Color(0xFF2B3142),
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
