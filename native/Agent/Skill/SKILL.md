---
name: editing-agent
description: 用剪辑 Agent（本机的视频剪辑应用）剪片子：读工程、放片段、分割、删除、移动、加标题、导入素材，改动先进你的草稿，提交成建议给用户采用，再看画面、导出成片。用户提到剪辑 Agent、要你剪视频或改时间线时用。工具来自 MCP 服务 editing-agent，应用要开着。
---

# 剪辑 Agent

剪辑 Agent 是用户电脑上的剪辑应用。它经 MCP 服务 `editing-agent` 给你一组工具；应用没开时工具连不上，
请用户先打开应用。你和用户在剪同一个工程，但你的改动不直接进工程：先进你自己的草稿，提交成一条建议，
用户在界面上采用后才并进工程。

## 时间单位：flick

所有时间都是整数 flick，1 秒 = 705600000 flick。常见帧率的一帧都是整数：24 帧每秒一帧 29400000，
25 帧 28224000，30 帧 23520000，60 帧 11760000。先换算成整数再传，不传小数。

## 流程：草稿 → 建议 → 采用

1. 先读：`read_project` 给出各轨道的片段、这些片段用到的素材（id、路径、时长）和画布（canvas：宽高、帧时长；
   inferred 为真表示还没定过，是按素材推算的）。片段是整条记录：id、asset、in、out、start、title、transform、
   volume、keys（关键帧）、mask、blur，另带算好的 end，文字片段带 text。默认读你的草稿，也就是工程加上你还没
   提交的改动（source 为 draft）；还没有草稿时读工程本身（source 为 project）。seq 是它所基于的日志步数，记下来
   后面同步用。
   - 分页：每轨最多 limit 条（不给是 200，最多 500）。某轨 more 为真，就是这一轨还没读完：track 填这一轨，
     from 填它的 next 接着读，直到 more 为假。
   - 只看一段：from、to（flick）只给和 [from, to) 有交叠的片段，从范围开头之前开始、到范围里才结束的那一条也在。
   - 读整条长工程：先 `read_project`（不带参数），再对每条 more 为真的轨道反复
     `read_project`（track 为那一轨，from 为上一页的 next），把各页的 clips 接起来。
   - 素材：`read_project` 的 assets 只有这一页片段用到的，assetCount 是登记过的总数。要看全部（比如找导入了
     还没放上时间线的），用 `read_assets`：按 id 排，每页最多 limit 条（不给是 200），more 为真时 after 填 next
     接着读。
2. 改：命令工具和 `import_media` 都把改动放进你的草稿，落盘后才返回，结果里 draft 是草稿 id，steps 是草稿
   现在几步，diff 是这一步改了什么。工程这时还没变。一份草稿最多 500 步，到了再发命令会报「这份草稿已经
   N 步，先交上去再开新的」，草稿不变：先 `propose` 交上这一份，再发命令就开新草稿接着改（见第 5 条）。
3. 提交：一组改动做完，调 `propose`，title 用一句话说这组改动做了什么，用户审的时候看。
4. 等采用：status 为 pending 时，等用户在界面上采用；工程开了自动采用时，提交就采用，status 直接是 adopted，
   seq 是那一步的日志序号。用 `read_draft`（给 draft 填 id）看是不是采用了（adoptedSeq），或用
   `read_changes` 看日志里有没有 adopt_draft 那一步。采用以后的撤销是用户在界面上做的事。
5. 提交以后再发命令，会开一份新草稿，基于那时的工程，不含还没采用的那条建议。后面的改动要用到建议里新起的
   片段时，等它采用了再接着做。

## 命令工具

- 改时间线的工具就是内核登记的命令，以 tools/list 为准。现在有 `insert_clip`（放一个片段）、
  `split_clip`（在某个位置一分为二）、`delete_clip`（删片段，ripple 为真时后面的前移补上）、
  `move_clip`（挪到某条轨道的某个位置）、`trim_clip`（改入点或出点）、`ripple_delete`（删掉时间线上
  一段，后面的前移，可以多条轨道一起）、`add_text`（加一段标题文字）、`edit_text`（修改文字：只改标题的
  文字，位置、字号、起止不变）。
- `import_asset` 要媒体探测给的属性，不要自己填；导入素材用下面的 `import_media`。
- `relink_asset`（素材找不回或被换了时给它换文件：新文件的大小和三段指纹要和登记时一样；不一样时只有用户确认过，
  才带 `force: true` 和写明的 reason，不要自己猜是哪个文件）。
- 效果：`set_transform`（改画面的位置、缩放、旋转、不透明度，只给要改的；标题的位置也用它）、`set_volume`（音量，
  千分比，1000 原样）、`set_keyframe` 和 `remove_keyframe`（关键帧的 t 是素材时间：时间线位置 − start + in；某项有了
  关键帧，它的静态值就不生效，要改就改关键帧）。
- `set_canvas`（改成片的宽高和帧率。第一次放进带画面的片段时画布已经自动定好，用户要求换比例时，比如横屏改竖屏，才用它）。
- `set_mask`、`remove_mask`（蒙版，矩形或椭圆，只显示形状里面，inverted 时显示外面；坐标是片段自己画面的千分比，跟着画面一起动）、
  `set_blur`（模糊，amount 1…100，给 0 是去掉；给 region 只模糊那一块，比如给脸打码）。
- `set_lut`（给一组片段套同一个 LUT，一步撤销；LUT 文件先像素材一样登记，lut 给空串是去掉，amount 是强度千分比）、
  `set_transition`（片段开头的转场：dissolve 叠化、dip_to_black 闪黑、wipe_left/right/up/down 擦除，以和前一个片段的
  切点为中心；至少一帧，不超过两边片段的长度，不和相邻切点的转场重叠；kind 给 none 是去掉）。
- 新片段的 id 由你起（insert_clip 的 clip.id、split_clip 的 newID），在你的草稿里不能重复。
- 参数不对、片段不存在、会重叠时返回错误（isError），草稿和工程都没有改动。看错误说明改了参数再调。
- 不要直接改工程文件或数据目录；原片只读。

## 和用户同步、冲突

用户可能一边在界面上剪，这些改动直接进工程。隔了一阵子，调 `read_changes`（after 填你记下的 seq），
看这之后别人改了什么；more 为真时用最后一条的 seq 接着读。想看最近几步谁做了什么，用 `read_journal`
（执行者以 agent: 开头的是外接 Agent，auto: 开头的是自动采用，其余是用户）。

你的草稿基于开草稿时的工程。用户这期间改了你草稿碰过的片段，或者在你改的位置之前把时间线挪动了，
`propose` 和用户采用时都会报冲突（status 为 conflicts，列出第几步和谁的哪一步），草稿过期、不能再加步。
这时先 `rebase_draft`：在最新的工程上重跑各步，没冲突就挪到最新，接着改或提交；还冲突就 `discard_draft`
丢掉，`read_project` 重读，重新来。不相干的改动不拦，想让草稿里也有用户的新改动，同样用 `rebase_draft`。

## 撤销和重做

`undo` 撤销你草稿里的上一步，`redo` 重做刚撤销的一步。只管你自己还没提交的草稿，不碰工程和别人的改动，
也不进日志。没得撤或没得重做时 done 为假。

## 看画面、导入、导出

- `read_frame`（at 是时间线上的 flick）取那一刻合成后的画面。和 `read_project` 一样默认看你的草稿（含还没
  采用的改动），source 填 project 看工程本身。改完先看一眼草稿的画面，再提交。
- `import_media` 把素材文件（绝对路径）登记并放上时间线，和命令一样进你的草稿：track 不给放 v1，
  at 不给接在那条轨道末尾。原片不动。
- `export_video` 导出成片，写完才返回；只导已采用的部分，所以先提交、等采用再导出。不给 path 就用应用的默认位置。
- 这三项要应用接好媒体部分；没接上时会直接告诉你「还没接上」，别的工具照常能用。

## 口播文字稿

- `transcribe` 把素材的声音转成逐词文字稿（在用户电脑上转，不联网）。assets 不给就转时间线上在用的、有声音的
  全部素材；一次转一条，十分钟口播约一分半。wait 填秒数（最多 120）就等到转完或到时再回；到时还是
  running 不是失败，再调一次接着等。running 的 stage 是 checking（校验模型）、preparing（准备）、recognizing（识别）、
  saving（保存），第一次转光前两步就要两三分钟。changed 表示原片找不到或变了，请用户先重新关联；failed 带原因
  （比如用户还没装转写环境）。
- `read_transcript` 按时间线时间读：只给时间线上露出来的词，按片段和句子分组，每个词是
  [ref, 文字, 起点, 终点, 置信度]。ref 是「片段 id#序号」，指认一个词用它。trusted 为 false 的句子词时间不可靠，
  只给整句文字和大概的起止，别按它的时间下刀。按页读：more 为真时 from 填 next 接着读。结果里的 basis 标出读的
  是哪份文档、到了哪一步；之后你的草稿或工程变了，读到的时间就不作数，要重读。
- `delete_words` 按词删（去口误、去重复）：refs 填要删的词的 ref，basis 原样填 `read_transcript` 给的。它把这些词
  从时间线上剪掉、后面的前移（往你的草稿里发 `ripple_delete`，一处一步），刀口落在词间停顿的中点、对齐帧格，
  不切进留下的词。tracks 不填是全部轨道，画面和别的声音跟着删、保持同步；配乐会在刀口处被切断。要么全做、
  要么不做：basis 对不上就重读再删；一份草稿最多 500 步，处数加草稿已有的步数超了就分批，先删一批、`propose`，
  等用户采用后重读再删下一批。删完用结果里的 title 作 `propose` 的标题，用户一眼看出删了几处、删的是什么。

## 一个例子

把轨道 v1 上片段 c1 的第 3 秒之后剪掉：`read_project` 拿到 c1 的位置 start；
`split_clip`（clip 为 c1，at 为 start + 2116800000，newID 起一个没用过的，比如 c1b）；
`delete_clip`（clip 为 c1b，ripple 为真）；`read_project` 核对草稿里的时长；`propose`（title 为
「剪掉 c1 第 3 秒之后」）；status 为 pending 就等用户采用，过一会儿用 `read_draft` 看结果。
