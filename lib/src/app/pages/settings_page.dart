import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/store.dart';
import '../../model/bill.dart';
import '../../platform/window_shell.dart';
import '../app_controller.dart';
import '../layout.dart';
import '../theme.dart';
import '../widgets/ui_kit.dart';

/// 设置页：WebDAV 同步 + 文件夹管理 + 数据维护。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _url;
  late final TextEditingController _user;
  late final TextEditingController _pass;
  late bool _insecure;
  late bool _auto;
  bool _testing = false;
  String _testResult = '';
  bool _showPass = false;
  bool _diagnosing = false;
  String _diagnosis = '';

  /// 导出（桌面专属）：进行中标记 + 上一次导出的完整路径（toast 会消失，卡片里常驻）。
  bool _exporting = false;
  String _exportPath = '';

  /// 用户真的改过表单里的东西才在退出时落盘。
  bool _dirty = false;

  /// WebDAV 填写说明是否展开：默认只在「还没配好」时展开。
  late bool _helpOpen;

  AppController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    final cfg = c.store.sync;
    // 地址框留空，用 hintText 展示默认的坚果云地址。
    // 以前是把默认值直接塞进输入框，再在 dispose 里无条件保存 —— 结果「打开设置
    // 再返回」就等于替用户配好了一个空账号的同步（之后每次改数据都会 401）。
    _url = TextEditingController(text: cfg.url);
    _user = TextEditingController(text: cfg.username);
    _pass = TextEditingController(text: cfg.password);
    _insecure = cfg.allowInsecureTls;
    _auto = cfg.autoSync;
    // 账号密码还没填全 → 说明铺开（用户正在照着填）；已经能用 → 收起
    _helpOpen = cfg.username.isEmpty || cfg.password.isEmpty;
    c.addListener(_onChanged);
    _url.addListener(_onUrlChanged);
  }

  /// 设置页退出时把改动落盘：用户改完开关直接按返回，不点「保存」也不会丢。
  @override
  void dispose() {
    // 只同步内存配置 + 排队落盘，不能 await（dispose 是同步的）。
    // updateSync 内部已经是 unawaited(_persist())。
    _saveQuietlyOnExit();
    c.removeListener(_onChanged);
    _url.removeListener(_onUrlChanged);
    _url.dispose();
    _user.dispose();
    _pass.dispose();
    super.dispose();
  }

  void _saveQuietlyOnExit() {
    // 没改过就什么都不写：打开看一眼不该产生任何副作用。
    if (!_dirty) return;
    // 只读模式的落盘一定是 no-op：别让设置页退出时留下「已保存」的假象。
    if (c.readOnly) return;
    try {
      c.saveSyncSilently(_formConfig());
    } catch (_) {
      // 退出路径上不要因为保存失败把页面弄崩
    }
  }

  /// 当前表单值 → 同步配置（保留上次同步结果字段）。
  SyncConfig _formConfig() => SyncConfig(
    url: _url.text.trim(),
    username: _user.text.trim(),
    password: _pass.text,
    allowInsecureTls: _insecure,
    autoSync: _auto,
    lastSyncAt: c.store.sync.lastSyncAt,
    lastSyncMessage: c.store.sync.lastSyncMessage,
    lastSyncOk: c.store.sync.lastSyncOk,
  );

  void _onChanged() {
    if (mounted) setState(() {});
  }

  /// 地址栏内容变化时刷新「用默认地址」按钮的显隐，并记下「改过了」。
  void _onUrlChanged() {
    _dirty = true;
    if (mounted) setState(() {});
  }

  void _save({bool quiet = false}) {
    // 只读模式：store.save() 是 no-op，这里必须明说，不能弹「已保存」。
    if (c.readOnly) {
      if (!quiet) c.showToast('只读模式：先按提示处理数据目录/数据文件后再操作');
      return;
    }
    c.updateSync(_formConfig());
    _dirty = false;
    if (!quiet) c.showToast('已保存');
  }

  Future<void> _test() async {
    if (c.readOnly) {
      // 只读模式也允许「测试连接」：它只读服务器、不写本地数据。
      // 但不落盘，只把表单值放进内存供 WebDavClient 使用。
      c.store.setSync(_formConfig());
    } else {
      _save(quiet: true);
    }
    setState(() {
      _testing = true;
      _testResult = '';
    });
    final msg = await c.testSync();
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = msg;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cfg = c.store.sync;
    final narrow = AppLayout.isNarrow(context);
    return Scaffold(
      body: Column(
        children: [
          GreenHeader(
            title: '设置',
            subtitle: 'WebDAV 同步 / 文件夹 / 数据',
            compact: narrow,
            trailing: IconButton(
              onPressed: () => Navigator.of(context).maybePop(),
              icon: Icon(Icons.close, color: Colors.white, size: narrow ? 19 : 21),
              padding: EdgeInsets.zero,
              constraints: BoxConstraints.tightFor(
                width: narrow ? 34 : 40,
                height: narrow ? 34 : 40,
              ),
            ),
          ),
          Expanded(
            child: ContentWidth(
              max: 760,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(14, 14, 14, 28),
                children: [
                  _syncCard(cfg, narrow: narrow),
                  const SizedBox(height: 12),
                  _foldersCard(),
                  // 导出功能本轮只做桌面：Android 要接 file_picker 的保存对话框，
                  // 路径与权限模型完全不同，留到下一批（见修复报告「暂缓」）。
                  if (!Platform.isAndroid) ...[
                    const SizedBox(height: 12),
                    _dataCard(),
                  ],
                  if (WindowShell.isSupported) ...[
                    const SizedBox(height: 12),
                    _windowCard(),
                  ],
                  const SizedBox(height: 12),
                  _diagnoseCard(),
                  const SizedBox(height: 12),
                  _aboutCard(),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _syncCard(SyncConfig cfg, {required bool narrow}) {
    final userField = TextField(
      controller: _user,
      autocorrect: false,
      onChanged: (_) => _dirty = true,
      style: const TextStyle(fontSize: 13.5),
      decoration: const InputDecoration(labelText: '用户名'),
    );
    final passField = TextField(
      controller: _pass,
      obscureText: !_showPass,
      autocorrect: false,
      onChanged: (_) => _dirty = true,
      style: const TextStyle(fontSize: 13.5),
      decoration: InputDecoration(
        labelText: '密码 / 应用密码',
        suffixIcon: IconButton(
          icon: Icon(
            _showPass ? Icons.visibility_off : Icons.visibility,
            size: 17,
          ),
          onPressed: () => setState(() => _showPass = !_showPass),
        ),
      ),
    );
    return AppCard(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.cloud_sync_outlined, size: 18, color: Palette.green),
              const SizedBox(width: 8),
              const Text('WebDAV 同步',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
              const Spacer(),
              if (cfg.lastSyncAt > 0)
                Text(
                  '上次 ${_ago(cfg.lastSyncAt)}',
                  style: const TextStyle(fontSize: 11.5, color: Palette.textDim),
                ),
            ],
          ),
          const SizedBox(height: 4),
          // 这段「怎么拿应用密码」的说明只在还没配好时铺开；
          // 配好之后收成一行，需要时点「填写说明」再看。
          // 设置页最常被打开的时机是「已经能用、只想改个开关」，
          // 每次都被这一大段文字挤走半屏很碍事。
          if (_helpOpen)
            const Text(
              '默认用坚果云，地址已填好，只需要再填账号和「应用密码」：'
              '坚果云网页版 → 账户信息 → 安全选项 → 添加应用密码（直接用登录密码会 401）。'
              '也可以换成 Nextcloud / Synology 的 WebDAV 地址。\n'
              '「测试连接」会真的去读一次目录，目录不存在会自动建出来，'
              '并把最终路径回显出来——路径通不通，一眼能看到。',
              style: TextStyle(fontSize: 12, height: 1.55, color: Palette.textDim),
            )
          else
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => setState(() => _helpOpen = true),
                icon: const Icon(Icons.help_outline, size: 15),
                label: const Text('填写说明（应用密码 / 路径）',
                    style: TextStyle(fontSize: 12)),
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
          const SizedBox(height: 14),
          TextField(
            controller: _url,
            keyboardType: TextInputType.url,
            autocorrect: false,
            style: const TextStyle(fontSize: 13.5),
            decoration: InputDecoration(
              labelText: '服务器地址',
              hintText: kDefaultDavUrl,
              // 地址填成网盘根目录时（坚果云根目录只读），一键回到默认子目录
              suffixIcon: _url.text.trim() == kDefaultDavUrl
                  ? null
                  : TextButton(
                      onPressed: () => setState(() => _url.text = kDefaultDavUrl),
                      child: const Text('用默认', style: TextStyle(fontSize: 12)),
                    ),
            ),
          ),
          // 明文 http 不是错误配置（局域网 NAS 常见），但必须说清两件事：
          // 账号密码/账本会明文过网；部分 Android 版本默认禁止明文 HTTP，
          // 那时连不上并不是地址填错了。这样用户不必靠猜错误文案排错。
          if (_url.text.trim().toLowerCase().startsWith('http://'))
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'http:// 是明文传输（账号密码与账本不加密），仅建议在可信局域网里'
                '对自建 NAS 使用；部分 Android 版本禁止明文 HTTP，连不上时优先改用 '
                'https://（自签证书可打开下面的「允许不受信任的证书」）。',
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.5,
                  color: Palette.amber,
                ),
              ),
            ),
          const SizedBox(height: 10),
          // 窄窗口里并排两个输入框各只剩 ~140px，「密码 / 应用密码」这种长标签
          // 会被挤掉半个字，所以窄的时候竖着排。
          if (narrow) ...[
            userField,
            const SizedBox(height: 10),
            passField,
          ] else
            Row(
              children: [
                Expanded(child: userField),
                const SizedBox(width: 10),
                Expanded(child: passField),
              ],
            ),
          const SizedBox(height: 6),
          SwitchListTile(
            value: _insecure,
            onChanged: (v) => setState(() {
              _insecure = v;
              _dirty = true;
            }),
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('允许不受信任的证书',
                style: TextStyle(fontSize: 13.5)),
            subtitle: const Text('自签 HTTPS 的 NAS 才需要打开',
                style: TextStyle(fontSize: 11.5, color: Palette.textDim)),
          ),
          SwitchListTile(
            value: _auto,
            onChanged: (v) => setState(() {
              _auto = v;
              _dirty = true;
            }),
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('自动同步', style: TextStyle(fontSize: 13.5)),
            subtitle: const Text('启动时、以及修改数据后自动同步一次',
                style: TextStyle(fontSize: 11.5, color: Palette.textDim)),
          ),
          if (cfg.lastSyncMessage.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              cfg.lastSyncMessage,
              // 失败信息用红色：这段是唯一的排错线索，不能和说明文字混在一起
              style: TextStyle(
                fontSize: 11.5,
                height: 1.5,
                color: cfg.lastSyncOk ? Palette.textDim : Palette.red,
              ),
            ),
          ],
          if (_testResult.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              _testResult,
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: _testResult.startsWith('连接成功')
                    ? Palette.greenDark
                    : Palette.red,
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: ActionButton(
                  icon: Icons.save_outlined,
                  label: '保存',
                  enabled: !c.readOnly,
                  onPressed: _save,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ActionButton(
                  icon: Icons.wifi_tethering,
                  label: '测试连接',
                  busy: _testing,
                  onPressed: _test,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ActionButton(
                  icon: Icons.sync_rounded,
                  label: '立即同步',
                  primary: true,
                  busy: c.busy,
                  enabled: !c.readOnly,
                  onPressed: () async {
                    _save(quiet: true);
                    await c.runSync();
                  },
                ),
              ),
            ],
          ),
          if (c.readOnly) ...[
            const SizedBox(height: 8),
            Text(
              '只读模式：本次运行不会写盘，保存 / 立即同步已停用（原因见「关于」）。'
              '「测试连接」不受影响，只验证地址是否可用。',
              style: const TextStyle(
                fontSize: 11.5,
                height: 1.5,
                color: Palette.amber,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _foldersCard() {
    final folders = c.store.folders;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.folder_outlined, size: 18, color: Palette.green),
              const SizedBox(width: 8),
              const Text('图片来源文件夹',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
              const Spacer(),
              TextButton.icon(
                // 只读模式：导入目录会立刻触发扫描写缩略图，必须停用
                onPressed: c.readOnly ? null : c.addFolder,
                icon: const Icon(Icons.add, size: 16),
                label: const Text('添加', style: TextStyle(fontSize: 12.5)),
              ),
            ],
          ),
          if (c.readOnly)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                '只读模式：导入 / 扫描 / 移除文件夹已停用（原因见「关于」）。',
                style: TextStyle(fontSize: 11.5, height: 1.5, color: Palette.amber),
              ),
            ),
          if (folders.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 10),
              child: Text(
                '还没有导入文件夹。导入存放收款单截图的目录后，会自动识别每张图的金额。',
                style: TextStyle(fontSize: 12, height: 1.55, color: Palette.textDim),
              ),
            )
          else
            for (final f in folders)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  f.isSaf ? Icons.photo_library_outlined : Icons.folder_open,
                  size: 19,
                  color: Palette.textDim,
                ),
                title: Text(f.name, style: const TextStyle(fontSize: 13.5)),
                subtitle: Text(
                  f.isSaf ? 'Android 授权目录（SAF）' : f.path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, color: Palette.textDim),
                ),
                trailing: IconButton(
                  icon: const Icon(Icons.remove_circle_outline, size: 18),
                  onPressed: c.readOnly
                      ? null
                      : () => _confirmRemoveFolder(f.id, f.name),
                ),
              ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: ActionButton(
                  icon: Icons.document_scanner_outlined,
                  label: '增量扫描',
                  enabled: !c.readOnly,
                  onPressed: () => c.scan(force: false),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ActionButton(
                  icon: Icons.restart_alt,
                  label: '重新识别全部',
                  enabled: !c.readOnly,
                  onPressed: () => c.scan(force: true),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          // 默认关：相册几百上千张，每次打开都比对一遍既慢又没意义。
          // 想要「打开就自动更新」的人自己打开这个开关。
          SwitchListTile(
            value: c.autoScanOnBoot,
            onChanged: c.readOnly
                ? null
                : (v) => unawaited(c.setAutoScanOnBoot(v)),
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('启动时自动扫描', style: TextStyle(fontSize: 13.5)),
            subtitle: Text(
              c.autoScanOnBoot
                  ? '每次打开应用都会扫一遍相册（大相册会慢几秒）'
                  : '已关闭：只在点「扫描识别」时刷新，打开应用更快',
              style: const TextStyle(fontSize: 11.5, color: Palette.textDim),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmRemoveFolder(String id, String name) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除文件夹'),
        content: Text('从列表里移除「$name」？\n已识别的收款单记录会保留。',
            style: const TextStyle(fontSize: 13, height: 1.6)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true), child: const Text('移除')),
        ],
      ),
    );
    if (ok == true) await c.removeFolder(id);
  }

  Future<void> _diagnose() async {
    setState(() {
      _diagnosing = true;
      _diagnosis = '';
    });
    // 跑过一次之后长说明就没用了（下面会收起），记下来省点屏幕
    unawaited(c.markTipSeen(TipKeys.diagnose));
    final text = await c.diagnoseRecognition();
    if (!mounted) return;
    setState(() {
      _diagnosing = false;
      _diagnosis = text;
    });
  }

  /// 导出 CSV / 账本备份（桌面专属，见 [AppController.exportCsv]）。
  Future<void> _export({required bool backup}) async {
    if (c.readOnly || c.busy || _exporting) return;
    setState(() {
      _exporting = true;
      _exportPath = '';
    });
    final result = backup ? await c.exportBackup() : await c.exportCsv();
    if (!mounted) return;
    setState(() {
      _exporting = false;
      _exportPath = result.path;
    });
    if (!result.ok) {
      c.showToast(result.message);
      return;
    }
    // 成功时把路径也留一份「复制路径」动作：toast 会消失，路径不能跟着消失
    c.showToast(
      backup ? '已导出账本备份' : '已导出 CSV',
      actionLabel: '复制路径',
      onAction: () {
        Clipboard.setData(ClipboardData(text: result.path));
      },
    );
  }

  /// 数据导出卡片（桌面）：CSV 对账 + 离线账本备份。
  ///
  /// 两项都是**纯读**操作：只往 `<数据目录>/export/` 写产物，
  /// 不 save 账本、不清缩略图。只读模式 / 忙时禁用，避免导出半份数据。
  Widget _dataCard() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final enabled = !c.busy && !c.readOnly && !_exporting;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.file_download_outlined, size: 18, color: Palette.green),
              SizedBox(width: 8),
              Text('数据导出',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            'CSV 可以直接用 Excel 打开对账（含备注、是否手动、是否已删除）；'
            '账本备份包含 data.json 与它引用的缩略图，换机/重装时用得上。'
            '导出只读账本，不会改动任何数据。',
            style: TextStyle(fontSize: 12, height: 1.55, color: Palette.textDim),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: ActionButton(
                  icon: Icons.table_view_outlined,
                  label: '导出 CSV',
                  busy: _exporting,
                  enabled: enabled,
                  onPressed: () => _export(backup: false),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ActionButton(
                  icon: Icons.inventory_2_outlined,
                  label: '账本备份',
                  enabled: enabled,
                  onPressed: () => _export(backup: true),
                ),
              ),
            ],
          ),
          if (c.readOnly) ...[
            const SizedBox(height: 8),
            const Text(
              '只读模式：账本没读全，导出已停用（避免导出一份空账本）。',
              style: TextStyle(fontSize: 11.5, height: 1.5, color: Palette.amber),
            ),
          ],
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: c.dirs.exportDir.path));
                c.showToast('导出目录路径已复制');
              },
              icon: const Icon(Icons.copy_all_outlined, size: 15),
              label: const Text('复制导出目录路径', style: TextStyle(fontSize: 11.5)),
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(0, 28),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
          ),
          if (_exportPath.isNotEmpty) ...[
            const SizedBox(height: 4),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: dark ? const Color(0xFF262A2C) : const Color(0xFFF4F6F7),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                _exportPath,
                style: const TextStyle(fontSize: 11.5, height: 1.5),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 窗口行为（只有 Windows 有）：记住几何 + 贴边隐藏。
  ///
  /// 两个开关的真实执行者都是 runner（见 `windows/runner/edge_dock.cc`），
  /// 这里只是把它们读写到 `%LOCALAPPDATA%\wxbills\window.ini`。
  Widget _windowCard() {
    final prefs = c.windowPrefs;
    return AppCard(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.window_outlined, size: 18, color: Palette.green),
              SizedBox(width: 8),
              Text('窗口（Windows）',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            ],
          ),
          SwitchListTile(
            value: prefs.remember,
            onChanged: (v) => unawaited(c.setRememberWindow(v)),
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('记住窗口大小与位置', style: TextStyle(fontSize: 13.5)),
            subtitle: const Text(
              '下次打开直接用上次的尺寸和位置，最大化状态也一起记住',
              style: TextStyle(fontSize: 11.5, color: Palette.textDim),
            ),
          ),
          SwitchListTile(
            value: prefs.edgeHide,
            onChanged: (v) => unawaited(c.setEdgeHide(v)),
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('贴边隐藏（只贴屏幕顶部）', style: TextStyle(fontSize: 13.5)),
            subtitle: const Text(
              '开启后，列表右上角会出现 ⬆：点它把窗口贴到屏幕顶部，'
              '鼠标离开就自动收起、只留一条边；鼠标在条上停一下（约 0.2 秒）就弹回来。\n'
              '（不用拖拽：Windows 把"拖到顶边"直接变成最大化了。）'
              '窗口正被使用（是当前活动窗口）、最大化、拖窗口、弹出文件选择框时都不会收；'
              '只有全屏应用在前台时那条边才会躲起来。',
              style: TextStyle(
                  fontSize: 11.5, color: Palette.textDim, height: 1.45),
            ),
          ),
        ],
      ),
    );
  }

  /// 识别诊断：扫描后仍是「未识别」时，用它看清卡在读图、解码还是识别。
  Widget _diagnoseCard() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final seen = c.hasSeenTip(TipKeys.diagnose);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.biotech_outlined, size: 18, color: Palette.green),
              SizedBox(width: 8),
              Text('识别诊断',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            ],
          ),
          const SizedBox(height: 6),
          // 长说明只看一次：之后收成一行，设置页不再被大段文字占满
          Text(
            seen
                ? '用第一条记录跑一遍，看清卡在读图、解码还是识别。'
                : '扫描后仍是「未识别」时，点下面用第一条记录跑一遍，'
                    '看清是读图失败、解码失败，还是识别不出金额。结果可直接复制。',
            style: const TextStyle(fontSize: 12, height: 1.55, color: Palette.textDim),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: ActionButton(
                  icon: Icons.play_circle_outline,
                  label: '诊断第一张图',
                  busy: _diagnosing,
                  onPressed: _diagnose,
                ),
              ),
              if (_diagnosis.isNotEmpty) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: ActionButton(
                    icon: Icons.copy_all_outlined,
                    label: '复制结果',
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: _diagnosis));
                      c.showToast('诊断结果已复制');
                    },
                  ),
                ),
              ],
            ],
          ),
          if (_diagnosis.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: dark ? const Color(0xFF262A2C) : const Color(0xFFF4F6F7),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                _diagnosis,
                style: const TextStyle(fontSize: 11.5, height: 1.55),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _aboutCard() {
    final store = c.store;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.info_outline, size: 18, color: Palette.green),
              SizedBox(width: 8),
              Text('关于',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            ],
          ),
          const SizedBox(height: 10),
          _kv('记录数', '${store.count} 条'),
          _kv('合计金额', '¥${Bill.formatCents(store.sumCents)}'),
          _kv('待核对', '${store.reviewCount} 条'),
          _kv('数据文件', store.dirs.dataFile.path),
          // 只读时把「为什么只读」和现场备份摊开：启动时那句 toast 3 秒就没了，
          // 用户得能在设置里找到原因与文件，才知道怎么恢复。
          if (store.readOnly) ...[
            _kv('只读模式', '是（本次修改不会保存）'),
            _kv(
              '只读原因',
              store.loadWarning.isEmpty ? '未知原因' : store.loadWarning,
            ),
            _kv(
              '现场备份',
              c.brokenBackups.isEmpty
                  ? '没有找到 data.json.broken-*'
                  : c.brokenBackups.join('\n'),
            ),
          ],
          const SizedBox(height: 10),
          const Text(
            '识别算法：内置 25px 字形模板匹配（不联网、不上传图片）。'
            '「刷新日期」为 Android 专属功能，用于让 QQ / 相册把旧图当成新图。',
            style: TextStyle(fontSize: 11.5, height: 1.6, color: Palette.textDim),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () async {
                await c.resetTips();
                c.showToast('已重置，说明会在下次操作时再出现一次');
              },
              icon: const Icon(Icons.replay_outlined, size: 16),
              label: const Text('重新显示所有说明', style: TextStyle(fontSize: 12.5)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 74,
              child: Text(k,
                  style: const TextStyle(fontSize: 12.5, color: Palette.textDim)),
            ),
            Expanded(
              child: Text(v,
                  style: const TextStyle(fontSize: 12.5, height: 1.4)),
            ),
          ],
        ),
      );

  static String _ago(int ms) {
    final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
    if (d.inMinutes < 1) return '刚刚';
    if (d.inHours < 1) return '${d.inMinutes} 分钟前';
    if (d.inDays < 1) return '${d.inHours} 小时前';
    return '${d.inDays} 天前';
  }
}
