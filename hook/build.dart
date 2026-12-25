import 'package:hooks/hooks.dart';
import 'package:native_toolchain_rust/native_toolchain_rust.dart';

/// native assets build hook：把 `rust/` 里的 `proxypin_core` 编进各平台产物。
///
/// 产物作为 code asset `package:proxypin/proxypin_core.dart` 暴露，
/// 由 `lib/native/rust_diff.dart` 的 `@Native` 函数引用。
/// 构建失败/平台不支持时 Dart 侧会自动回退纯 Dart 实现（见 RustDiff.pairLines）。
void main(List<String> args) async {
  await build(args, (input, output) async {
    await const RustBuilder(
      assetName: 'proxypin_core.dart',
      cratePath: 'rust',
    ).run(input: input, output: output);
  });
}
