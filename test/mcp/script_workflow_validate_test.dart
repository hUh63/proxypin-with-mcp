/*
 * `ScriptWorkflow.validate()` 的纯 Dart 回归。
 *
 * 这次把 validate 的实现换掉了（结果不变）：
 *   - 每节点一次 `nodes.where((n) => n.id == id)` 线性查表（整体 O(V×E)）
 *     → 先建 `nodeIndex` Map，查表 O(1)；
 *   - 递归三色 DFS → 显式栈迭代（长依赖链会把 Dart 调用栈打爆，而
 *     StackOverflow 是 Error，registerWorkflow 外面没有 catch）。
 *
 * 换算法的唯一风险就是「判定结果变了」，所以这里除了常规的环/缺失依赖用例外，
 * 还把一个**逐行复刻旧实现**的参考函数放在测试里，用固定种子的随机图对拍。
 */
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/mcp/script_workflow_engine.dart';

WorkflowNode _n(String id, [List<String> deps = const []]) => WorkflowNode(
      id: id,
      scriptId: id,
      scriptContent: '',
      scriptType: 'javascript',
      dependencies: deps,
    );

ScriptWorkflow _wf(String id, List<WorkflowNode> nodes) =>
    ScriptWorkflow(id: id, name: id, nodes: nodes);

/// 旧实现的逐行复刻（递归 + 每节点线性查找），只用于对拍。
///
/// 直接照抄改动前的代码，不做任何"优化"—— 它就是"必须保持一致的语义"本身。
bool _legacyValidate(ScriptWorkflow wf) {
  final nodes = wf.nodes;
  final nodeIds = nodes.map((n) => n.id).toSet();
  for (final node in nodes) {
    for (final dep in node.dependencies) {
      if (!nodeIds.contains(dep)) return false;
    }
  }
  final visited = <String>{};
  final recStack = <String>{};
  bool hasCycle(String nodeId) {
    if (recStack.contains(nodeId)) return true;
    if (visited.contains(nodeId)) return false;
    visited.add(nodeId);
    recStack.add(nodeId);
    final matched = nodes.where((n) => n.id == nodeId).toList();
    if (matched.isEmpty) return false;
    final node = matched.first;
    for (final depId in node.dependencies) {
      if (hasCycle(depId)) return true;
    }
    recStack.remove(nodeId);
    return false;
  }

  for (final node in nodes) {
    if (hasCycle(node.id)) return false;
  }
  return true;
}

void main() {
  group('validate：环的形态', () {
    test('自环（节点依赖自己）→ false', () {
      expect(_wf('self', [_n('a', ['a'])]).validate(), isFalse);
    });

    test('两节点互依赖 → false', () {
      final wf = _wf('two', [_n('a', ['b']), _n('b', ['a'])]);
      expect(wf.validate(), isFalse);
      expect(_legacyValidate(wf), isFalse);
    });

    test('长链尾部回环（a←b←c←d，d 又依赖 a）→ false', () {
      final wf = _wf('long', [
        _n('a', ['b']),
        _n('b', ['c']),
        _n('c', ['d']),
        _n('d', ['a']),
      ]);
      expect(wf.validate(), isFalse);
      expect(_legacyValidate(wf), isFalse);
    });

    test('环只在其中一个连通分量里 → false', () {
      final wf = _wf('mixed', [
        _n('ok1'),
        _n('ok2', ['ok1']),
        _n('c1', ['c2']),
        _n('c2', ['c1']),
      ]);
      expect(wf.validate(), isFalse);
      expect(_legacyValidate(wf), isFalse);
    });

    test('菱形（无环，共享依赖）→ true', () {
      final wf = _wf('diamond', [
        _n('root'),
        _n('l', ['root']),
        _n('r', ['root']),
        _n('join', ['l', 'r']),
      ]);
      expect(wf.validate(), isTrue);
      expect(_legacyValidate(wf), isTrue);
    });

    test('同一对节点有重复依赖声明（a 依赖 b 两次）不误判成环', () {
      final wf = _wf('dupdep', [_n('a', ['b', 'b']), _n('b')]);
      expect(wf.validate(), isTrue);
      expect(_legacyValidate(wf), isTrue);
    });
  });

  group('validate：缺失依赖', () {
    test('依赖指向不存在的节点 → false（不抛异常）', () {
      final wf = _wf('missing', [_n('b', ['ghost'])]);
      expect(wf.validate(), isFalse);
      expect(_legacyValidate(wf), isFalse);
    });

    test('缺失依赖优先判 false：即使同时存在环也一样是 false（不抛）', () {
      final wf = _wf('missing+cycle', [
        _n('a', ['b', 'ghost']),
        _n('b', ['a']),
      ]);
      expect(wf.validate(), isFalse);
    });

    test('空工作流 → true', () {
      expect(_wf('empty', const []).validate(), isTrue);
    });
  });

  group('validate：大图（性能 + 不爆栈）', () {
    test('2000 节点宽图：正确且不慢（旧的 O(V×E) 线性查表会明显更慢）', () {
      // 2000 个节点，每个依赖前 3 个节点：V=2000、E≈6000。
      // 旧实现每个节点在 DFS 里扫一次全表 → 约 2000×2000 次 id 比较。
      final nodes = <WorkflowNode>[];
      for (var i = 0; i < 2000; i++) {
        final deps = <String>[
          for (var d = 1; d <= 3; d++)
            if (i - d >= 0) 'n${i - d}',
        ];
        nodes.add(_n('n$i', deps));
      }
      final wf = _wf('big', nodes);
      final sw = Stopwatch()..start();
      final ok = wf.validate();
      sw.stop();
      expect(ok, isTrue);
      // 阈值给得非常宽松（CI 抖动 / 调试模式 JIT）：只要不是 O(V²) 的实现都轻松过。
      // 这里断言的是「没有退化成平方级」这件事，不是精确耗时。
      expect(sw.elapsedMilliseconds, lessThan(2000),
          reason: '2000 节点索引化后应在毫秒级，实测 ${sw.elapsedMilliseconds}ms');
    });

    test('2000 节点里含环：仍然判 false', () {
      final nodes = <WorkflowNode>[];
      for (var i = 0; i < 2000; i++) {
        final deps = <String>[
          for (var d = 1; d <= 3; d++)
            if (i - d >= 0) 'n${i - d}',
        ];
        nodes.add(_n('n$i', deps));
      }
      // 让最早的两个节点互依赖 → 必然有环
      nodes[0] = _n('n0', ['n1']);
      nodes[1] = _n('n1', ['n0']);
      final wf = _wf('big-cycle', nodes);
      expect(wf.validate(), isFalse);
    });

    test('5000 层深链：迭代实现不爆栈（递归版会 StackOverflow）', () {
      // 递归实现在这种链上每层留一个栈帧，深度上千就会 StackOverflowError
      // （是 Error 不是 Exception，registerWorkflow 外面根本接不住）。
      //
      // 依赖方向必须「向后指」：n0 → n1 → n2 → …，这样从 n0 起根才会一路深入
      // 到底（若反过来指，前面几个节点先被标黑，DFS 深度只有 1，测不到栈）。
      const depth = 5000;
      final nodes = <WorkflowNode>[
        for (var i = 0; i < depth - 1; i++) _n('n$i', ['n${i + 1}']),
        _n('n${depth - 1}'),
      ];
      final wf = _wf('deep', nodes);
      expect(wf.validate(), isTrue, reason: '迭代式 DFS 处理 5000 层链不应抛错');
    });

    test('5000 层深链 + 末端回边 → false', () {
      const depth = 5000;
      final nodes = <WorkflowNode>[
        for (var i = 0; i < depth - 1; i++) _n('n$i', ['n${i + 1}']),
        _n('n${depth - 1}', ['n0']),
      ];
      expect(_wf('deep-cycle', nodes).validate(), isFalse);
    });
  });

  group('validate：与旧实现随机对拍', () {
    test('固定种子 200 张随机图：结果逐张一致', () {
      final rnd = Random(20260102);
      for (var round = 0; round < 200; round++) {
        final n = 1 + rnd.nextInt(12);
        final deps = List.generate(n, (_) => <String>[]);
        final edgeCount = rnd.nextInt(n * 2 + 1);
        for (var e = 0; e < edgeCount; e++) {
          final a = rnd.nextInt(n);
          final b = rnd.nextInt(n);
          deps[a].add('n$b');
        }
        final nodes = <WorkflowNode>[
          for (var i = 0; i < n; i++) _n('n$i', deps[i]),
        ];
        final wf = _wf('rand$round', nodes);
        expect(wf.validate(), _legacyValidate(wf),
            reason: '第 $round 轮不一致：nodes=$n edges=$edgeCount deps=$deps');
      }
    });

    test('固定种子 200 张「小图 + 缺失引用」：结果逐张一致', () {
      final rnd = Random(777);
      for (var round = 0; round < 200; round++) {
        final n = 1 + rnd.nextInt(8);
        final deps = List.generate(n, (_) => <String>[]);
        for (var e = 0; e < rnd.nextInt(n + 1); e++) {
          final a = rnd.nextInt(n);
          // 有一半概率引用一个不存在的节点
          final b = rnd.nextBool() ? 'n${rnd.nextInt(n)}' : 'ghost${rnd.nextInt(3)}';
          deps[a].add(b);
        }
        final nodes = <WorkflowNode>[
          for (var i = 0; i < n; i++) _n('n$i', deps[i]),
        ];
        final wf = _wf('randm$round', nodes);
        expect(wf.validate(), _legacyValidate(wf),
            reason: '第 $round 轮不一致：deps=$deps');
      }
    });
  });

  group('nodeIndex', () {
    test('重复 id 时先出现者为准（与旧实现 nodes.where(...).first 一致）', () {
      final first = _n('a', ['b']);
      final second = _n('a');
      final wf = _wf('dup-id', [first, _n('b'), second]);
      final index = wf.nodeIndex;
      expect(index.length, 2);
      expect(identical(index['a'], first), isTrue);
      // 重复 id 的节点仍按依赖完整性判定（它的依赖也是合法节点）
      expect(wf.validate(), isTrue);
    });

    test('入口节点 / 后继查询不受影响', () {
      final wf = _wf('api', [_n('a'), _n('b', ['a']), _n('c', ['b'])]);
      expect(wf.entryNodes.map((n) => n.id).toList(), ['a']);
      expect(wf.getSuccessors('a').map((n) => n.id).toList(), ['b']);
      expect(wf.getSuccessors('c'), isEmpty);
    });
  });
}
