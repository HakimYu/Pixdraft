import 'package:flutter/material.dart';

ThemeData studioTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final canvas = dark ? const Color(0xff17171e) : const Color(0xfff1eff3);
  final paper = dark ? const Color(0xff23232d) : const Color(0xfffffcff);
  final tint = dark ? const Color(0xff30313e) : const Color(0xffe9e9f4);
  final colors =
      ColorScheme.fromSeed(
        seedColor: const Color(0xff52659c),
        brightness: brightness,
      ).copyWith(
        primary: dark ? const Color(0xffb6c6ff) : const Color(0xff4d6097),
        onPrimary: dark ? const Color(0xff192e5c) : Colors.white,
        secondary: dark ? const Color(0xff9cd6ce) : const Color(0xff306960),
        secondaryContainer: dark
            ? const Color(0xff204742)
            : const Color(0xffceeae5),
        onSecondaryContainer: dark
            ? const Color(0xffc2eee6)
            : const Color(0xff123b37),
        surface: paper,
        surfaceContainerLow: tint,
        surfaceContainerLowest: paper,
        surfaceContainer: canvas,
        outlineVariant: dark
            ? const Color(0xff41414e)
            : const Color(0xffdcdce6),
      );
  final base = ThemeData(useMaterial3: true, colorScheme: colors);
  final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(18));
  final field = OutlineInputBorder(
    borderRadius: BorderRadius.circular(16),
    borderSide: BorderSide.none,
  );
  return base.copyWith(
    scaffoldBackgroundColor: canvas,
    dividerColor: colors.outlineVariant,
    appBarTheme: AppBarTheme(
      backgroundColor: canvas,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: base.textTheme.titleLarge!.copyWith(
        fontSize: 22,
        fontWeight: FontWeight.w600,
        color: colors.onSurface,
      ),
    ),
    cardTheme: CardThemeData(
      color: paper,
      elevation: 0,
      shape: shape,
      margin: const EdgeInsets.only(bottom: 12),
    ),
    chipTheme: ChipThemeData(
      shape: const StadiumBorder(),
      side: BorderSide.none,
      backgroundColor: paper,
      selectedColor: colors.primaryContainer,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: paper,
      modalBackgroundColor: paper,
      surfaceTintColor: Colors.transparent,
      dragHandleColor: colors.outline,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
    ),
    dialogTheme: DialogThemeData(backgroundColor: paper),
    popupMenuTheme: PopupMenuThemeData(color: paper, shape: shape),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: shape,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: tint,
      border: field,
      enabledBorder: field,
      focusedBorder: field.copyWith(
        borderSide: BorderSide(color: colors.primary, width: 1.5),
      ),
      errorBorder: field.copyWith(borderSide: BorderSide(color: colors.error)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
    ),
  );
}
