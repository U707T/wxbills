# 收款单管理（WxBills）

识别微信收款单截图里的金额，按金额排序、快速定位，Android 与 Windows 双端可用，支持 WebDAV 同步。

> 本项目是原 Android 单机版（`wxtool`）的重写：把业务逻辑整体搬到 Flutter，
> 用同一份 Dart 代码同时产出 Android APK 与 Windows 桌面程序，
> 并新增 WebDAV 双向同步（多设备共用一份账）。

## 功能

- **金额识别**：内置 25px 字形模板匹配（专用算法，不是通用 OCR），
  不联网、不上传图片、不依赖任何模型文件。18 张真实收款单回归测试全部正确，
  缩到 50% 仍能识别。
- **按金额排序 / 定位**：金额升序、金额降序、时间倒序、导入倒序；
  输入金额即筛（`66` 也能筛出 ¥66.50），
  一键「定位」列表会滚到对应位置并闪一下。
- **手工确认**：点任意一条改金额与备注，打上「手动」标记；
  之后**重新扫描永远不会覆盖**手工结果（旧版的静默数据丢失问题已修）。
- **待核对提示**：识别成功但置信度不足 84% 的条目标黄，避免错账。
- **WebDAV 同步**：记录 + **原图** + 缩略图双向同步，支持坚果云 / Nextcloud / Synology 等。
  换设备也能拿到完整尺寸的原图（复制 / 重新识别都不缺图），缩略图只负责让列表滚得快。
  删除优先：删除会同步（墓碑），且「一台删、另一台改」也会收敛到已删除，不会复活；
  其余冲突按「最后修改时间」合并。
- **刷新图片日期**（Android 专属）：把相册图片的入库时间改成现在，
  让 QQ / 相册把它当成新增图片。走三步兜底策略，失败不丢数据。
- **窗口记得住**（Windows 专属）：退出时的尺寸、位置、最大化状态下次打开直接到位，
  不会先出现一个 1280×720 再跳过去。每台机器各自记，不跟着 WebDAV 走。
- **宽度自适应**（Windows 专属）：窗口能从 360px 拖到任意宽，界面按宽度换排版。
  窄的时候收成「一列列表」（QQ 窄面板那种）：头部图标缩小、低频入口进「更多」菜单、
  排序独占一行、底部按钮用短标签、缩略图和金额各收一档；拖宽了自动变回完整工具条。
  同一份界面，没有「窄模式」开关。
- **贴边隐藏**（Windows 专属，QQ 式，**只贴屏幕顶部**）：点列表右上角的 ⬆ 把窗口贴到
  屏幕顶，鼠标离开就收起、只留 4px；鼠标在露出条上停一下（约 0.2 秒）就弹回来。
  窗口自己正被使用（是当前活动窗口）时不会收，点了别的窗口才恢复自动收起；
  关掉 / 最小化别的窗口也不会把它叫出来、也不会跟着收起，只有**全屏**应用盖住这块屏幕时
  那条边才躲起来（副屏全屏不影响主屏的条，而且躲起来时任务栏按钮还在，随时点得回来）。
  收着的时候**点任务栏按钮 / 再点一次桌面图标 / Alt+Tab 都会整块滑出来**（不会只剩一条边，
  也不会变成最小化）；万一位置被外力改坏（动画被打断、换显示器），下一次轮询会自己
  把窗口摆回工作区，不用重启。
  不用拖拽——Windows 会把"拖到顶边"直接变成最大化，所以贴顶是点一下完成的。
  行为对不上时用 `wxbills.exe --edge-trace` 启动，状态转换会写到
  `%TEMP%\wxbills-edge.log`。
- **双端一致**：Windows 上用系统目录对话框选图，Android 上用 SAF 授权目录；
  业务逻辑、界面、同步完全共用一套代码。

## 使用

1. 首次启动点「导入相册」，选一个存放收款单截图的文件夹（可多选目录）。
2. 导入后会扫一次并按金额升序排列；识别不出的显示「未识别」，点它手动填写。
   之后**只有点「扫描识别」才会刷新**（打开应用不再自动扫相册，秒开）；
   想恢复「启动自动扫描」：设置 → 图片来源文件夹 → 打开「启动时自动扫描」。
3. 同步：右上角齿轮 → 填 WebDAV 地址 / 账号 / 密码 → 测试连接 → 立即同步。
   两台设备填同一个地址即可互通。

### 各平台的差异

| 能力 | Android | Windows |
|------|---------|---------|
| 图片来源 | SAF 授权目录（`content://`） | 本地文件夹路径 |
| 金额识别 | 原生下采样 → Dart 模板匹配 | `image` 包解码 → 同一套匹配 |
| 缩略图 | 系统缩略图（最快） | 解码后缩放 |
| 行内快捷操作 | 刷新图片日期 | **复制图片**（原图进剪贴板；原图不在本机时复制同步来的缩略图） |
| 刷新图片日期 | ✅ | ❌（桌面没有「相册入库时间」概念） |
| 记住窗口大小 / 位置 | ❌ | ✅（`%LOCALAPPDATA%\wxbills\window.ini`） |
| 贴边隐藏 | ❌ | ✅（只贴顶部，点 ⬆ 触发；设置里可关） |
| 宽度自适应（360 ~ 任意宽） | ❌ | ✅（< 440 自动换窄布局） |
| WebDAV 同步 | ✅ | ✅ |

## 同步设计

远端目录结构：

```
<你填的地址>/
  bills.json         全部记录（含删除墓碑）的完整快照
  thumbs/<id>.jpg    缩略图（256px，列表用）
  photos/<id>.<ext>  原图（完整尺寸，另一台设备下载后复制 / 重识别都用它）
```

- **原图同步**：记录里的 `photo` 字段只存文件名（`<id>.<ext>`，两台设备算出来是同一个）。
  本机有原图、远端没有 → 传一次；记录带名字、本机 `media/` 没有副本 → 下载一份。
  每张上限 32MB，单张失败不影响整轮；汇总里会写「上传原图 N 张 / 下载原图 N 张」。
  网盘不允许建子目录时退化成根目录 `photo_<id>.<ext>`（与缩略图的处理一致）。

- **整份快照 + ETag 条件写**：条数在几百量级，一次 PUT 即可；
  用 `If-Match` / `If-None-Match` 保证并发安全，别人先写了就拿到 412，
  然后重新下载 → 重新合并 → 再写（最多 3 轮）。
- **合并规则**：都没删除时，同一条记录（稳定 id）取 `updatedAt` 更新的；
  时间相同则「有金额 > 无金额」「手动 > 自动」，最终结果与合并顺序无关。
- **删除是墓碑，且删除优先**：`deleted=1` 也会同步；合并时先看删除，
  「A 删除、B 修改」一定收敛到已删除，不会复活。扫描也不会把用户删掉的记录重新捡回来。
- **设备私有字段**：`path` / `folder` 是本机定位；远端独有记录不会导入另一台设备的路径，避免误读本机文件或被扫描误判为删除。换设备后原图来自 `photos/`（下载到 `<support>/media/`）；桌面端「复制图片」按「本机原图 → 同步原图 → 缩略图」取。

## 开发

```bash
export PATH=/opt/flutter/bin:$PATH
flutter pub get
flutter analyze
flutter test                      # 全量 OCR / 同步 / 存储 / 扫描 / UI / 窗口回归测试
# 贴边隐藏的几何单测（纯 C++，不依赖 Flutter 和 Windows）
g++ -std=c++17 -Wall -Wextra -Werror windows/runner/dock_math_test.cpp -o /tmp/dock_math_test && /tmp/dock_math_test
flutter build apk --debug --target-platform=android-arm64
```

量 Windows 冷启动（原生 + Dart 写同一份日志，平时零开销）：

```powershell
.\wxbills.exe --startup-trace
type $env:TEMP\wxbills-startup.log
```

测试覆盖的重点：

| 测试文件 | 覆盖内容 |
|---------|---------|
| `test/amount_reader_test.dart` | 18 张真实收款单 + 50% 缩图 + 空白图 |
| `test/ocr_layout_test.dart` | 金额不在固定高度（状态栏 / 长截图）也要认得出；PNG 字节自解码与桌面路径一致 |
| `test/recognition_retry_test.dart` | 未识别记录会重试、静默扫描不重试、手工金额不被覆盖 |
| `test/sync_test.dart` | 首次上传 / 拉取 / 双向修改 / 删除同步 / ETag 冲突重试 / 401 / 500 / 远端损坏 / 缩略图 |
| `test/sync_nutstore_test.dart` | 坚果云式路径（子目录自建）/ 重复同步 0 PUT / 缩略图只下载一次 / 弱 ETag 不 412 / 测试连接回显路径 |
| `test/copy_test.dart` | 同步来的记录复制走缩略图兜底 / 原图优先 / 缺图与剪贴板被占用的提示 / 文件名清洗 / 同名不覆盖 |
| `test/photo_sync_test.dart` | 原图上传到 photos/ / 另一台设备下载后复制到原图 / 重复同步不重复传 / 拒绝建目录时退化 / 原图名字不随合并丢失 |
| `test/store_test.dart` | 金额格式化、合并交换律、原子写、坏文件恢复、墓碑清理 |
| `test/query_test.dart` | 金额查询语义：`66` → 66.5、660 / 166 不命中、未识别不参与、`66.` / `.5` / `1.00`、文字查询 |
| `test/scanner_test.dart` | 增量扫描、手工金额不被覆盖、删除留墓碑、跨设备记录不误删 |
| `test/regression_test.dart` | 列目录失败不误删、删后重扫不复活、并发落盘、定位屏外记录、删除优先合并 |
| `test/boot_sync_test.dart` | 启动时真的会跑一次自动同步（scan 与 sync 不互相抢 _busy） |
| `test/app_ui_test.dart` | 空态、排序、搜索、编辑、删除、设置页、提示条真的能显示、说明只弹一次、窗口开关（Windows 显示 / 非 Windows 不显示） |
| `test/window_shell_test.dart` | 窗口开关通道：读回、写入参数、通道不通时降级、非 Windows 完全不碰通道 |
| `windows/runner/dock_math_test.cpp` | 贴边几何（C++）：顶边判定、藏到哪、唤出热区、全屏覆盖判定（含壳表面 / 最小化 / DWM 隐身）、拔显示器后夹回（含缩尺寸）、缓动不过冲、样本过期 fail-open、唤出保护期、"几乎看不见/卡半截"的自愈判据（158 条断言） |
| `test/ux_prefs_test.dart` | 启动不自动扫相册（手动才刷新）/ 开关生效 / 一次性说明持久化 / 提示去重 / 列表缓存失效 |

同步测试用 `test/support/test_dav_server.dart` 起一个内存 WebDAV 服务器，
不依赖外网，也能注入 412 冲突与 500 故障。

## 目录结构

```
lib/
  main.dart                    启动：解析目录 → 建 store → 渲染 → 加载数据
  src/
    ocr/                       金额识别（纯 Dart，可单测）
      digit_templates.dart     内置字形模板（由原 Kotlin 版机械转换）
      amount_reader.dart       识别算法
    model/bill.dart            记录模型 + 金额格式化 + 合并规则
    data/
      store.dart               本地存储（JSON 快照，原子写）
      copy_plan.dart           「复制图片」取哪个文件（原图 → 同步原图 → 缩略图）
      scanner.dart             目录扫描 + 增量识别 + 缩略图
      app_dirs.dart            私有目录布局
      json_io.dart             原子写 / 坏文件兜底
    platform/photo_source.dart 平台差异（Android SAF / Windows 文件系统）
    platform/window_shell.dart 窗口开关通道（仅 Windows，其它平台空实现）
    platform/startup_trace.dart 冷启动埋点（--startup-trace，平时零开销）
    webdav/
      webdav_client.dart       PROPFIND/GET/PUT/MKCOL/HEAD（Basic + 条件写）
      sync.dart                同步引擎（合并 + 墓碑 + 缩略图 + 重试）
    app/                       界面（列表 / 设置 / 主题 / 组件）
android/app/src/main/kotlin/…  MainActivity：下采样解码 + 刷新图片日期
windows/runner/
  main.cpp                     读 window.ini → 按记忆的几何建窗 → 消息循环
  flutter_window.cpp           托管 Flutter + 窗口通道 + 几何/贴边的消息钩子
  window_state.cc              window.ini 读写（原子写，%LOCALAPPDATA%）
  edge_dock.cc                 贴边隐藏状态机（轮询鼠标 / 滑动动画 / 隐藏时置顶）
  dock_math.h                  纯几何（贴哪条边、藏到哪、唤出热区）+ dock_math_test.cpp
  startup_trace.cc             冷启动埋点（QueryPerformanceCounter）
```

## 发布

推送到 `main` 触发 GitHub Actions：测试 → 构建 Android（debug + 分 ABI 的 release）
→ 构建 Windows x64 → 版本号未发过则自动创建 Release。

## 说明

- 识别算法只针对微信收款单的版式（顶部绿底 + 白色卡片 + `¥ XX.XX`）：
  金额所在高度不再写死，截图带状态栏 / 长截图也能认；但**其他 App 的付款截图**
  或整段聊天记录截图仍需要调整字形模板。
- 本应用不收集、不上传任何图片；同步只把你自己的记录与缩略图写到你自己的网盘。
- **Android 关闭了系统自动备份**（`android:allowBackup="false"`）：账本 `data.json` 里有
  明文的 WebDAV 口令，不能让系统把它（连同缩略图）随着 Auto Backup 传去 Google 云端。
  换机时请用「设置 → 数据导出 → 账本备份」，或重新同步一次 WebDAV。

---

## 本地构建缓存（沙箱）

> `build/` + `.dart_tool/` 合计约 **1.4 GB**，大头都是同一产物的重复拷贝；但沙箱 `dl.google.com` 不通，**要重下的东西不能删**。详见 `/workspace/AI通用说明.md` §2。

| 路径 | 现状（2026-11-04） | 怎么办 |
|---|---|---|
| `.dart_tool/flutter_build/<hash>` | 1 份 / 75 MB | 保留最新 1 份（曾累积 7 份 = 409 MB） |
| `build/test_cache/build/*.dill` | 1 份 / 54 MB | 只留最新（曾累积 20 份 = 1.1 GB） |
| `build/app/intermediates` | 约 880 MB | **别删**，删了下次全量重编 |
| `build/app/outputs/apk/debug/` | 与 `outputs/flutter-apk/` 同一份 | 可删 |
| `~/.pub-cache/hosted` | 全局 | **别删** |

清理（安全）：

```bash
ls -t .dart_tool/flutter_build | tail -n +2 | xargs -r -I{} rm -rf .dart_tool/flutter_build/{}
ls -t build/test_cache/build/*.dill | tail -n +2 | xargs -r rm -f
rm -rf build/app/outputs/apk/debug
```

- debug APK 正常体积 **84 MB**（arm64 单 ABI）。600 MB+ 说明 `llvm-strip` 失效（AI通用说明 §7.2）。
- 本地验证优先 `flutter test --no-pub`；只在要装真机时才 `flutter build apk --debug --target-platform=android-arm64`。
