import 'dart:async';

import 'package:flutter/material.dart';

import '../theme.dart';

/// 在畫面下方顯示一則提示。整個 App 的提示都走這裡,永遠畫在最上層。
void toast(BuildContext context, String message, {int seconds = 3}) => toaster(context)(message, seconds: seconds);

/// 先拿好顯示提示的函式:事情做完時原本那一頁可能已經關掉(它的 context 不能用了),提示照樣要出現。
void Function(String message, {int seconds}) toaster(BuildContext context) {
  final host = context.findAncestorStateOfType<ToastHostState>();
  assert(host != null, '找不到 ToastHost:提示會沒有地方顯示');
  return (message, {seconds = 3}) => host?.show(message, Duration(seconds: seconds));
}

/// 提示的那一層,放在 MaterialApp 的 builder 裡、包住整個 Navigator。
///
/// ★ 不要改用 SnackBar:它屬於某一頁的 Scaffold,會被對話框、底部選單這些另外疊上來的畫面蓋住,
///   例如在紀錄介面按「儲存」失敗時什麼都看不到。這一層在 Navigator 外面,之後再打開什麼都蓋不住它。
class ToastHost extends StatefulWidget {
  const ToastHost({super.key, required this.child});

  final Widget child;

  @override
  State<ToastHost> createState() => ToastHostState();
}

class ToastHostState extends State<ToastHost> {
  String? _message;
  Timer? _timer;

  /// 新的提示直接換掉舊的。
  void show(String message, Duration duration) {
    if (!mounted) return;
    _timer?.cancel();
    _timer = Timer(duration, _hide);
    setState(() => _message = message);
  }

  void _hide() {
    _timer?.cancel();
    if (mounted) setState(() => _message = null);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  /// 離畫面底部多遠:讓開頁籤列,以及對話框最下面的按鈕列(看得到提示,也還能按「儲存」)。
  static const _aboveButtons = 108.0;

  @override
  Widget build(BuildContext context) {
    final message = _message;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final bottom = keyboard > 0 ? keyboard + 16 : MediaQuery.viewPaddingOf(context).bottom + _aboveButtons;
    return Stack(children: [
      Positioned.fill(child: widget.child),
      if (message != null)
        Positioned(
          left: 16,
          right: 16,
          top: MediaQuery.viewPaddingOf(context).top + 16,
          bottom: bottom,
          child: Align(alignment: Alignment.bottomCenter, child: _card(context, message)),
        ),
    ]);
  }

  Widget _card(BuildContext context, String message) {
    final c = context.colors;
    return Semantics(
      liveRegion: true,
      container: true,
      child: GestureDetector(
        onTap: _hide,
        child: Material(
          color: c.surface2,
          elevation: 8,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: c.accent)),
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Text(message, style: Theme.of(context).textTheme.bodyMedium!.copyWith(color: c.text)),
          ),
        ),
      ),
    );
  }
}
