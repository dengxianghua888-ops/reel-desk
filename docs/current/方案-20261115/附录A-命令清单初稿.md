# 附录 A 命令清单初稿

2026-11-15。这是阶段零"命令和界面控件盘点"的起点，从代码里直接数出来的。建议的命名只是提案，以盘点后的登记表为准。

代码位置相对产品目录 `outputs/project-os-harness-integration-workbench/implementation/iteration-local-analysis-20260920/product/`。

## 1. 现状一句话

编辑器内核里有 42 个可撤销的命令类和 30 个快捷键动作。**Agent 现在一条都不能按名字调用**，只能走"候选采用"那条窄路。

## 2. 42 个命令类

位置：`editor/apps/web/src/commands/`。类名是从代码里数出来的。"作用"一栏按类名和界面功能归纳，盘点时要逐条核对。

### 片段（10 个）

| 命令类 | 作用 | 建议命名 |
|---|---|---|
| InsertElementCommand | 插入片段 | `element.insert` |
| InsertSourceCommand | 把源素材的一段插入时间线 | `element.insertSource` |
| MoveElementCommand | 移动片段 | `element.move` |
| UpdateElementsCommand | 改片段属性，裁切、位置、参数等 | `element.update` |
| SplitElementsCommand | 分割 | `element.split` |
| DeleteElementsCommand | 删除 | `element.delete` |
| DeleteLinkedCommand | 连同关联对象一起删除 | `element.deleteLinked` |
| DuplicateElementsCommand | 创建副本 | `element.duplicate` |
| ToggleSourceAudioSeparationCommand | 分离或恢复原声 | `element.toggleSourceAudio` |
| PasteCommand | 粘贴 | `clipboard.paste` |

### 轨道（5 个）

| 命令类 | 作用 | 建议命名 |
|---|---|---|
| AddTrackCommand | 加轨道 | `track.add` |
| RemoveTrackCommand | 删轨道 | `track.remove` |
| ToggleTrackMuteCommand | 轨道静音 | `track.toggleMute` |
| ToggleTrackVisibilityCommand | 轨道隐藏 | `track.toggleVisibility` |
| TracksSnapshotCommand | 整轨快照，内部使用 | 不对外 |

### 关键帧（5 个）

| 命令类 | 作用 | 建议命名 |
|---|---|---|
| UpsertKeyframeCommand | 加或改关键帧 | `keyframe.upsert` |
| RemoveKeyframeCommand | 删关键帧 | `keyframe.remove` |
| RetimeKeyframeCommand | 改关键帧的时间 | `keyframe.retime` |
| UpdateScalarKeyframeCurveCommand | 改缓动曲线 | `keyframe.updateCurve` |
| PasteKeyframesCommand | 粘贴关键帧 | `keyframe.paste` |

### 效果（7 个）

| 命令类 | 作用 | 建议命名 |
|---|---|---|
| AddClipEffectCommand | 给片段加效果 | `effect.add` |
| RemoveClipEffectCommand | 去掉效果 | `effect.remove` |
| ToggleClipEffectCommand | 开关效果 | `effect.toggle` |
| ReorderClipEffectsCommand | 调整效果顺序 | `effect.reorder` |
| UpdateClipEffectParamsCommand | 改效果参数 | `effect.updateParams` |
| UpsertEffectParamKeyframeCommand | 给效果参数加关键帧 | `effect.keyframe.upsert` |
| RemoveEffectParamKeyframeCommand | 删效果参数的关键帧 | `effect.keyframe.remove` |

### 蒙版（4 个）

| 命令类 | 作用 | 建议命名 |
|---|---|---|
| RemoveMaskCommand | 删蒙版 | `mask.remove` |
| ToggleMaskInvertedCommand | 反转蒙版 | `mask.toggleInverted` |
| InsertFreeformPathMaskPointCommand | 给自由路径蒙版加点 | `mask.path.insertPoint` |
| DeleteFreeformPathMaskPointsCommand | 删自由路径蒙版的点 | `mask.path.deletePoints` |

### 场景和书签（7 个）

| 命令类 | 作用 | 建议命名 |
|---|---|---|
| CreateSceneCommand | 新建场景 | `scene.create` |
| DeleteSceneCommand | 删除场景 | `scene.delete` |
| RenameSceneCommand | 场景改名 | `scene.rename` |
| ToggleBookmarkCommand | 加或去书签 | `bookmark.toggle` |
| UpdateBookmarkCommand | 改书签 | `bookmark.update` |
| MoveBookmarkCommand | 移动书签 | `bookmark.move` |
| RemoveBookmarkCommand | 删书签 | `bookmark.remove` |

### 素材和工程（3 个）

| 命令类 | 作用 | 建议命名 |
|---|---|---|
| AddMediaAssetCommand | 素材进工程 | `media.add` |
| RemoveMediaAssetCommand | 素材移出工程 | `media.remove` |
| UpdateProjectSettingsCommand | 改工程设置，画布、帧率等 | `project.updateSettings` |

### 基础设施（1 个）

| 命令类 | 作用 | 备注 |
|---|---|---|
| BatchCommand | 把多条命令合成一步 | 编辑会话的"整体提交"可以直接用它 |

## 3. 30 个快捷键动作

位置：`editor/apps/web/src/actions/definitions.ts`。下面按功能归类。

| 类别 | 动作 |
|---|---|
| 播放（4） | toggle-play、stop-playback、seek-forward、seek-backward |
| 导航（6） | frame-step-forward、frame-step-backward、jump-forward、jump-backward、goto-start、goto-end |
| 编辑（10） | split、split-left、split-right、delete-selected、copy-selected、paste-copied、duplicate-selected、toggle-elements-muted-selected、toggle-elements-visibility-selected、toggle-bookmark |
| 选择（3） | select-all、deselect-all、cancel-interaction |
| 历史（2） | undo、redo |
| 时间线开关（3） | toggle-snapping、toggle-ripple-editing、toggle-source-audio |
| 素材（2） | remove-media-asset、remove-media-assets |

其中播放、导航、选择、开关这几类不改工程，登记为"视图命令"：不进撤销历史，同样留交互日志。Agent 调用视图命令时，作用在它自己会话里的视图上，不移动你的播放头和选区；吸附、波纹、联动这类开关是你的设置，Agent 不能改。见 11 第 2 节。

## 4. 盘点时要重点查的

这份清单只覆盖了已经成形的命令和动作。下面这些要在盘点里补齐：

1. **一条命令承担了很多种修改。** 属性面板的大部分修改都走 `UpdateElementsCommand`。要决定是对外拆成更细的命名操作，还是保留一条命令并把参数的各种形状写清楚。
2. **还没看到对应命令的操作。** 加蒙版、加文字、加贴纸、导入字幕、导入素材、导出、改作品名、播放头拖动、时间线缩放、面板切换。要逐个确认它们走的是哪条路径。
3. **可能绕过命令的地方。** 界面组件里直接改状态的代码。
4. **外层界面发起的操作。** 现在经过宿主和编辑器之间的消息通道，例如保存、导出、素材登记。
5. **撤销覆盖面。** 每条命令是否都能完整撤销。
6. **撤销的方式。** 是只还原自己改的对象，还是整条轨道一起还原。"粘贴关键帧"执行时存下整组轨道、撤销时整组放回（`paste-keyframes.ts` 第 118、136–142 行），这类命令不能直接拿来做"撤回一份建议"（05 第 D 节）。"分离音频"在 S1-03 改成只撤自己加出的片段。
7. **执行时读了什么现场状态。** 比如自动波纹读"波纹是否开启"，有的命令读当前选区。这些要在日志里记成确定的值，否则以后恢复会算出不一样的结果（05 第 C 节）。

## 5. 盘点的产出格式

一张对照表，每个界面控件一行：

| 控件 | 所在文件 | 触发的命令 | 是否绕过命令 | 能否撤销 | 撤销方式（局部或整轨） | 读了哪些现场状态 | 重做换不换编号 | 备注 |
|---|---|---|---|---|---|---|---|---|

这张表同时是 03 规范方案第 1.5 节"界面控件对照表"的第一版，也是 06 第 11 节总表里"数据和命令"一栏的来源。
