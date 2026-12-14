import 'dart:io';

/// 刪掉檔案;已經不在就當作完成(暫存檔可能先被 Android 或另一次清理刪掉)。
Future<void> deleteIfThere(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    // 已經不在了。
  }
}
