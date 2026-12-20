import 'package:flutter/material.dart';

// Public Codex CLI commands. The native client applies its own feature and OS gates.
const codexCommands = <String, String>{
  '/clear': '清空上下文，开始新对话',
  '/new': '在当前目录新建会话',
  '/compact': '压缩上下文',
  '/status': '会话状态和用量',
  '/model': '模型与推理',
  '/fast': '切换 Fast 加速',
  '/plan': '规划模式',
  '/goal': '查看或修改会话目标',
  '/review': '审查代码改动',
  '/diff': '查看 Git 差异',
  '/agents': '切换会话',
  '/subagents': '切换父子 Agent',
  '/fork': '创建分支',
  '/resume': '恢复历史会话',
  '/rename': '修改会话名称',
  '/archive': '归档会话',
  '/unarchive': '取消归档会话',
  '/delete': '永久删除会话及子会话',
  '/recap': '生成进度摘要',
  '/side': '开启旁支对话',
  '/btw': '开启旁支对话',
  '/copy': '复制答复',
  '/export': '导出会话 Markdown',
  '/raw': '切换原始文本',
  '/mention': '引用文件',
  '/cd': '切换工作目录',
  '/pwd': '查看工作目录',
  '/cwd': '查看工作目录',
  '/worktree': '使用独立工作树',
  '/init': '生成 AGENTS.md',
  '/skills': '浏览和使用技能',
  '/mcp': '查看 MCP 工具与登录状态',
  '/apps': '应用连接器',
  '/plugins': '插件管理',
  '/hooks': '管理钩子',
  '/permissions': '配置权限',
  '/approve': '重试自动审查拒绝的动作',
  '/memories': '管理记忆',
  '/ps': '列出后台终端',
  '/stop': '停止本会话的后台终端',
  '/clean': '停止本会话的后台终端',
  '/voice': '语音对话',
  '/usage': '查看账户用量',
  '/config': '终端偏好设置',
  '/presets': '管理预设指令',
  '/keymap': '配置键盘快捷键',
  '/vim': '切换 Vim 编辑模式',
  '/title': '配置窗口标题',
  '/statusline': '配置状态栏',
  '/theme': '选择语法高亮主题',
  '/pets': '终端宠物',
  '/pet': '终端宠物',
  '/tui': '切换终端界面模式',
  '/ide': '使用编辑器上下文',
  '/app': '在桌面应用中继续',
  '/import': '导入外部配置与会话',
  '/experimental': '实验功能',
  '/daybreak': '切换 Daybreak',
  '/persistent': '持续模式',
  '/dot': '打开 Dot 对话',
  '/daemon': '后台服务管理',
  '/rc': '管理远程控制',
  '/remote': '管理远程控制',
  '/warnings': '查看警告',
  '/debug-config': '配置来源诊断',
  '/rollout': '查看会话记录路径',
  '/feedback': '反馈与诊断',
  '/setup-default-sandbox': '设置 Windows 沙箱',
  '/logout': '退出账号',
  '/quit': '退出原生界面',
  '/exit': '退出原生界面',
};

Iterable<MapEntry<String, String>> slashMatches(
  Map<String, String> commands,
  String query,
) {
  final term = query.trimLeft().replaceFirst(RegExp(r'^/'), '').toLowerCase();
  final prefix = '/$term';
  final exact = commands[prefix];
  return [
    if (exact != null) MapEntry(prefix, exact),
    for (final entry in commands.entries)
      if (entry.key != prefix &&
          (entry.key.startsWith(prefix) ||
              entry.value.toLowerCase().contains(term)))
        entry,
  ];
}

class SlashTile extends StatelessWidget {
  const SlashTile(
    this.entry, {
    super.key,
    required this.native,
    required this.onTap,
  });
  final MapEntry<String, String> entry;
  final bool native;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    child: Container(
      constraints: const BoxConstraints(minHeight: 48),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          Flexible(
            child: Text(
              entry.key,
              style: Theme.of(context).textTheme.titleSmall,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              entry.value,
              textAlign: TextAlign.end,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          if (native)
            const Padding(
              padding: EdgeInsets.only(left: 8),
              child: Icon(
                Icons.terminal_rounded,
                size: 17,
                semanticLabel: '原生终端',
              ),
            ),
        ],
      ),
    ),
  );
}

Future<String?> slashPalette(
  BuildContext context, {
  Map<String, String> direct = const {},
  bool terminal = false,
}) {
  String query = '';
  bool nativeOnly = terminal;
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (sheet) => StatefulBuilder(
      builder: (context, refresh) {
        final commands = nativeOnly ? codexCommands : direct;
        final rows = slashMatches(commands, query).toList();
        return SafeArea(
          child: Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: FractionallySizedBox(
              heightFactor: .86,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: TextField(
                      autocorrect: false,
                      decoration: const InputDecoration(
                        prefixIcon: Icon(Icons.search),
                        hintText: '搜索命令或功能',
                      ),
                      onChanged: (text) => refresh(() => query = text),
                    ),
                  ),
                  if (!terminal)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        for (final native in [false, true])
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 6,
                            ),
                            child: ChoiceChip(
                              label: Text(native ? '原生终端' : '当前会话'),
                              selected: nativeOnly == native,
                              showCheckmark: false,
                              onSelected: (_) =>
                                  refresh(() => nativeOnly = native),
                            ),
                          ),
                      ],
                    ),
                  if (nativeOnly)
                    const Padding(
                      padding: EdgeInsets.fromLTRB(16, 4, 16, 8),
                      child: Text('预填到终端，由电脑上的 Codex 版本、平台和账号决定可用性。'),
                    ),
                  Expanded(
                    child: rows.isEmpty
                        ? const Center(child: Text('没有匹配的指令'))
                        : ListView.builder(
                            key: ValueKey((nativeOnly, query)),
                            itemCount: rows.length,
                            itemBuilder: (_, i) => SlashTile(
                              rows[i],
                              native: nativeOnly,
                              onTap: () => Navigator.pop(
                                sheet,
                                nativeOnly && !terminal
                                    ? '/native:${rows[i].key}'
                                    : rows[i].key,
                              ),
                            ),
                          ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );
}
