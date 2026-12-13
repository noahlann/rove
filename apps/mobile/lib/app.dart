import 'package:flutter/material.dart';

import 'data/demo_repository.dart';
import 'design/theme.dart';
import 'features/workspace.dart';
import 'features/live/connection.dart';

class RoveApp extends StatefulWidget {
  const RoveApp({super.key, this.repository});
  final DemoRepository? repository;

  @override
  State<RoveApp> createState() => _RoveAppState();
}

class _RoveAppState extends State<RoveApp> {
  DemoRepository? get _repository => widget.repository;
  ThemeMode _theme = ThemeMode.system;

  @override
  void dispose() {
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Rove',
    debugShowCheckedModeBanner: false,
    theme: RoveTheme.build(Brightness.light),
    darkTheme: RoveTheme.build(Brightness.dark),
    themeMode: _theme,
    home: _repository == null
        ? ConnectionPage(onToggleTheme: _toggleTheme)
        : WorkspacePage(repository: _repository!, onToggleTheme: _toggleTheme),
  );

  void _toggleTheme() {
    setState(
      () =>
          _theme = _theme == ThemeMode.dark ? ThemeMode.light : ThemeMode.dark,
    );
  }
}
