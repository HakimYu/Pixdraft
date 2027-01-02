import 'package:flutter/material.dart';

extension Notice on ScaffoldMessengerState {
  Future<SnackBarClosedReason> showNotice(
    String message, {
    bool error = false,
    VoidCallback? undo,
  }) {
    removeCurrentSnackBar();
    return showSnackBar(
      SnackBar(
        content: Text(message),
        persist: false,
        duration: Duration(
          seconds: undo != null
              ? 6
              : error
              ? 4
              : 2,
        ),
        action: undo == null
            ? null
            : SnackBarAction(label: '撤销', onPressed: undo),
      ),
    ).closed;
  }
}
