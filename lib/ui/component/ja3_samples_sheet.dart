import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/util/cert/emudhra.dart';
import 'package:proxypin/network/util/cert/ja3_registry.dart';
import 'package:proxypin/network/util/crts.dart';

/// JA3 样本与规则面板（auto 模式的「样本表」）。
///
/// 表里每一行都来自本机实测：`ok` 是用某条链握手通过的次数，`✕` 是被客户端
/// 拒掉的次数。没有实测过的指纹不会出现在规则里 —— 指纹只能说明客户端长什么样，
/// 不能证明它信任哪条中间 CA。
Future<void> showJa3SamplesSheet(BuildContext context) {
  return showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => const _Ja3SamplesSheet(),
  );
}

class _Ja3SamplesSheet extends StatefulWidget {
  const _Ja3SamplesSheet();

  @override
  State<_Ja3SamplesSheet> createState() => _Ja3SamplesSheetState();
}

class _Ja3SamplesSheetState extends State<_Ja3SamplesSheet> {
  AppLocalizations get loc => AppLocalizations.of(context)!;

  @override
  Widget build(BuildContext context) {
    final samples = Ja3Registry.sortedSamples();
    final rules = Ja3Registry.rules.length;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.82),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 8, 4),
            child: Row(children: [
              Expanded(child: Text(loc.ja3Samples, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600))),
              if (samples.isNotEmpty)
                TextButton(onPressed: () => setState(Ja3Registry.clearSamples), child: Text(loc.ja3ClearSamples)),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(loc.ja3SamplesDesc, style: const TextStyle(fontSize: 12)),
          ),
          SwitchListTile(
            dense: true,
            value: Ja3Registry.autoLearn,
            title: Text(loc.ja3AutoLearn, style: const TextStyle(fontSize: 13)),
            subtitle: Text(loc.ja3AutoLearnDesc, style: const TextStyle(fontSize: 11)),
            onChanged: (value) => setState(() => Ja3Registry.setAutoLearn(value)),
          ),
          if (rules > 0)
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(loc.ja3LearnedCount(rules), style: const TextStyle(fontSize: 12)),
              ),
            ),
          const Divider(height: 8),
          Flexible(
            child: samples.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(loc.ja3NoSamples,
                        textAlign: TextAlign.center, style: const TextStyle(fontSize: 12)),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: samples.length,
                    itemBuilder: (_, index) => _row(samples[index]),
                  ),
          ),
        ]),
      ),
    );
  }

  Widget _row(Ja3Sample sample) {
    final rule = Ja3Registry.rules[sample.ja3Hash];
    final chain = EmudhraChains.byId(rule?.chainId ?? sample.chainId);
    final countColor = sample.reject > 0 ? Colors.redAccent : Colors.green;
    return ListTile(
      dense: true,
      leading: Tooltip(
        message: sample.ja3Text,
        child: Icon(Icons.fingerprint, size: 20, color: countColor),
      ),
      title: Row(children: [
        Expanded(
          child: Text(sample.ja3Hash.length > 16 ? sample.ja3Hash.substring(0, 16) : sample.ja3Hash,
              style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
        ),
        Text('ok ${sample.accept} / ✕ ${sample.reject}', style: TextStyle(fontSize: 11, color: countColor)),
      ]),
      subtitle: Text(
        [
          chain?.label ?? loc.legacyChainOff,
          if (sample.sni != null) sample.sni!,
          if (sample.userAgent != null) sample.userAgent!,
        ].join(' · '),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 11),
      ),
      trailing: PopupMenuButton<String>(
        padding: EdgeInsets.zero,
        icon: const Icon(Icons.more_vert, size: 18),
        onSelected: (value) => _action(value, sample),
        itemBuilder: (_) => [
          PopupMenuItem(value: 'copy', child: Text(loc.copy)),
          PopupMenuItem(value: 'pin', child: Text(loc.ja3SetChain)),
          if (sample.hasEdge) PopupMenuItem(value: 'reset', child: Text(loc.ja3ResetProbe)),
          if (rule != null) PopupMenuItem(value: 'unpin', child: Text(loc.ja3RemoveRule)),
          PopupMenuItem(value: 'remove', child: Text(loc.ja3RemoveSample)),
        ],
      ),
    );
  }

  Future<void> _action(String value, Ja3Sample sample) async {
    switch (value) {
      case 'copy':
        await Clipboard.setData(ClipboardData(text: '${sample.ja3Hash}\n${sample.ja3Text}'));
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(loc.ja3Copied)));
      case 'pin':
        final chainId = await _pickChain();
        if (chainId == null || !mounted) return;
        Ja3Registry.setRule(sample.ja3Hash, chainId);
        CertificateManager.cleanCache();
        setState(() {});
      case 'reset':
        Ja3Registry.resetTried(sample.ja3Hash);
        setState(() {});
      case 'unpin':
        Ja3Registry.removeRule(sample.ja3Hash);
        setState(() {});
      case 'remove':
        Ja3Registry.removeSample(sample.ja3Hash);
        setState(() {});
    }
  }

  Future<String?> _pickChain() {
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(loc.ja3SetChain, style: const TextStyle(fontSize: 15)),
        children: <Widget>[
          for (final chain in EmudhraChains.all)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, chain.id),
              child: Text(chain.label, style: const TextStyle(fontSize: 13)),
            ),
        ],
      ),
    );
  }
}
