import 'package:flutter/material.dart';

ThemeData buildReadingTheme() {
  const paper = Color(0xFFFBF7EF);
  const ink = Color(0xFF3F2B25);
  const cinnabar = Color(0xFF9E3D32);
  const line = Color(0xFFD9CBB9);
  final colors = ColorScheme.fromSeed(seedColor: cinnabar).copyWith(
    primary: cinnabar,
    primaryContainer: const Color(0xFFF3E1D7),
    onPrimaryContainer: ink,
    surface: paper,
    onSurface: ink,
    onSurfaceVariant: const Color(0xFF6F5B50),
    outline: const Color(0xFF887669),
    outlineVariant: line,
    surfaceContainerLow: const Color(0xFFF6EEE2),
    surfaceContainer: const Color(0xFFF3EAD8),
  );
  final theme = ThemeData(colorScheme: colors, scaffoldBackgroundColor: paper);
  final fieldBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(8),
    borderSide: const BorderSide(color: line),
  );

  return theme.copyWith(
    textTheme: theme.textTheme.copyWith(
      headlineSmall: theme.textTheme.headlineSmall?.copyWith(
        fontWeight: FontWeight.w600,
        height: 1.35,
        fontFamilyFallback: const ['Songti SC', 'Noto Serif CJK SC'],
      ),
      titleLarge: theme.textTheme.titleLarge?.copyWith(
        fontWeight: FontWeight.w600,
        fontFamilyFallback: const ['Songti SC', 'Noto Serif CJK SC'],
      ),
      titleMedium: theme.textTheme.titleMedium?.copyWith(
        fontWeight: FontWeight.w600,
      ),
      bodyMedium: theme.textTheme.bodyMedium?.copyWith(height: 1.55),
      bodyLarge: theme.textTheme.bodyLarge?.copyWith(height: 1.55),
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: paper,
      foregroundColor: ink,
      scrolledUnderElevation: 0,
      centerTitle: false,
    ),
    dividerTheme: const DividerThemeData(color: line, thickness: 1),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: paper,
      elevation: 0,
      indicatorColor: colors.primaryContainer,
      indicatorShape:
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      iconTheme: WidgetStateProperty.resolveWith((states) => IconThemeData(
            color: states.contains(WidgetState.selected)
                ? cinnabar
                : colors.onSurfaceVariant,
          )),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.surfaceContainerLowest,
      border: fieldBorder,
      enabledBorder: fieldBorder,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(48, 48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    ),
  );
}
