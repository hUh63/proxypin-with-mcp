import 'package:flutter/material.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/util/cert/emudhra.dart';
import 'package:proxypin/network/util/crts.dart';

/// 「旧客户端兼容签名链」设置项（上游 v1.4.2）。
///
/// 抽成一个组件而不是在移动/桌面各写一遍：两边只是容器不同，逻辑完全一致，
/// 分开写迟早会出现「手机上有、桌面上没有」这类不一致。
class LegacyChainTile extends StatelessWidget {
  final Configuration configuration;

  /// 切换后回调（用于 setState 或提示）
  final VoidCallback? onChanged;

  const LegacyChainTile({super.key, required this.configuration, this.onChanged});

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final current = configuration.emudhraChain;
    final chain = EmudhraChains.byId(current);
    return ListTile(
      title: Text(loc.legacyChain),
      subtitle: Text(chain?.label ?? loc.legacyChainOff,
          style: const TextStyle(fontSize: 12), maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: const Icon(Icons.keyboard_arrow_right),
      onTap: () => _showPicker(context, loc),
    );
  }

  Future<void> _showPicker(BuildContext context, AppLocalizations loc) =>
      showLegacyChainPicker(context, configuration, onChanged: onChanged);
}

/// 打开兼容链选择框（移动端 ListTile 与桌面菜单共用同一套选择逻辑）。
Future<void> showLegacyChainPicker(BuildContext context, Configuration configuration,
    {VoidCallback? onChanged}) async {
  final loc = AppLocalizations.of(context)!;
    final selected = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        var value = configuration.emudhraChain;
        return StatefulBuilder(builder: (ctx, setDialogState) {
          return AlertDialog(
            title: Text(loc.legacyChain),
            content: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(loc.legacyChainDesc, style: const TextStyle(fontSize: 12)),
                  const SizedBox(height: 8),
                  RadioListTile<String>(
                    dense: true,
                    value: EmudhraChains.off,
                    groupValue: value,
                    title: Text(loc.legacyChainOff, style: const TextStyle(fontSize: 13)),
                    onChanged: (v) => setDialogState(() => value = v ?? EmudhraChains.off),
                  ),
                  for (final chain in EmudhraChains.all)
                    RadioListTile<String>(
                      dense: true,
                      value: chain.id,
                      groupValue: value,
                      title: Text(chain.label, style: const TextStyle(fontSize: 13)),
                      onChanged: (v) => setDialogState(() => value = v ?? EmudhraChains.off),
                    ),
                ]),
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: Text(loc.cancel)),
              TextButton(
                  onPressed: () => Navigator.pop(dialogContext, value), child: Text(loc.confirm)),
            ],
          );
        });
      },
    );
    if (selected == null) return;
    configuration.emudhraChain = selected;
    // 已签好的叶子证书要全部作废，否则旧连接还在用上一条链
    CertificateManager.cleanCache();
    await configuration.flushConfig();
    onChanged?.call();
}
