# 附录 C 资料库补齐任务稿

2026-11-16。确认 08 之后，可以把下面分隔线之间的内容直接发给 GPT。【】里的内容由你填。

**11-17 状态：已完成，不用再发。** GPT 已按这份任务稿补齐资料库，结果记在本文件末尾"补齐结果"，方案里怎么用见 08 第 8 节。剩下的只有实测项（竞品登录后的交互、同一台 Mac 上的转写对比、目标账号的生成），挂在对应阶段的任务下。

---

你负责维护调研资料库 `editing-agent-research-library`。这次的任务有两个：补齐缺口，并让资料库更容易被决策者使用。**不要再启动新的底座试验，CutVoke 接入试验到此为止。**

## 背景

剪辑 Agent 的新方案在 `jianji-agent-claude-review` 仓库的 `claude-review/方案-20261115/` 目录。其中 08 号文件是对这个资料库的梳理，第 4 节列了缺口。先读 08，再开始。

## 任务

1. **决策者摘要。** 新建 `DECISIONS.md`，不超过两页。每个专题一行：一句话结论、对剪辑 Agent 的含义、核验日期。不写哈希，不写收据编号。

2. **把 Release 里的关键文本放进仓库。** 只放文字，不放媒体和源码归档：
   - Skill 全景的研究报告全文
   - 16 类任务（T01–T16）的发布稿
   - 核心样本导读
   - 影述的评测样例和规范文件的清单

   放在 `library-sync/release-text/`，每个文件开头写明来自哪个包。

3. **竞品的交互和玩法。** 整理公开资料和能拿到的截图，写三份，每份不超过三页：
   - ChatCut：对话剪辑的界面流程；建议怎么展示、怎么采用；Skill 页和风格页长什么样。
   - 剪映专业版 11.8：剪映助手和剪映 Hub 的流程；模板、剪同款、热点玩法的机制，模板里存了什么、槽位怎么适配素材和时长。
   - CapCut：EditPilot 和 AI 延长的流程。

   每份分"界面怎么走"和"对我们的启发"两部分。拿不到的写"没拿到"，不要推测。

4. **视觉风格的素材来源。** 列出可以合法用于内置风格库的 LUT、调色预设、样张、字体的来源。每条写明许可、能否商用、能否随软件再分发。只列清单，不下载，不入库。

5. **中文转写的公开对比。** 汇总 Whisper、FireRedASR、Fun-ASR、SenseVoice 公开报告里的中文字错误率、词级时间戳、在 Apple 芯片上的速度、许可。只汇总公开数据并注明来源，不做实测。

6. **生成服务的现状。** Seedance、可灵、MiniMax、Vidu 等：接口形式、价格、单次最长时长、是否支持延长和首尾帧衔接、生成内容标识怎么做。只整理公开资料。

## 规则

- 每份新文档先写结论，再写依据。
- 不用"限范围接收""原出口""宿主权威"这类内部用语。
- 不写逐项收据。写清"查了什么、没查到什么"就够了。
- 不新增底座实测，不继续 CutVoke 接入试验。
- 不把任何账号、密钥、个人信息写进仓库。
- 全部用中文。

## 交付

完成后提交到资料库的新分支【分支名】，用三句话汇报：做完了什么；没做完什么、为什么；需要骅仔做什么。

---

## 给骅仔的说明

- 任务 3 里的截图，GPT 可能拿不到最新版本的界面。最可靠的还是你自己试用时截图，交给 GPT 整理。
- 任务 4 只是列来源。用不用、买不买，要你决定，必要时问律师。
- 这份任务稿刻意不包含新的工程试验。阶段一的性能测量和缺陷复测由主统筹在产品仓库里做，不放在资料库。

---

## 补齐结果（2026-11-17）

六项资料已合并到调研资料库 `main`，并从首页回读了三个入口。后续需要真人试用、同条件对照或账号实测的事项列在各项下。 [资料库首页](https://github.com/dengxianghua888-ops/editing-agent-research-library/tree/main) · [附录 C 调研汇总](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/followups/20261117-appendix-c/README.md)

1. **决策者摘要。** 已入库 46 个专题的结论、对剪辑 Agent 的含义和核验日期。摘要项已完成。产品性能与缺陷复测属于产品仓库的阶段一验证。 [决策摘要](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/DECISIONS.md)
2. **Release 关键文本。** 已入库 Skill 全景报告全文、T01–T16 共 16 篇发布稿、核心样本导读、影述评测样例与规范文件清单。文本项已完成。影述九格案例仍缺语义验收、听审和词级金标。 [Release 文本与 T01–T16 目录](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/release-text/README.md) · [全景报告](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/release-text/panorama-report.md) · [核心样本导读](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/release-text/core-sample-guide.md) · [影述清单](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/release-text/reel-scribe-evidence-index.md)
3. **竞品交互和玩法。** 已入库三份报告和可取得的公开截图或演示链接。待补目标版本的登录后录屏或截图，并记录版本、平台和地区。
   - **ChatCut。** 已整理对话剪辑、建议与确认、Skill 广场、设计风格菜单。待实测普通剪辑建议能否预览、逐项采用和撤回，并补这些操作和桌面 0.9.15 完整风格库的截图。 [ChatCut 调研](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/followups/20261117-appendix-c/chatcut-interactions.md)
   - **剪映专业版 11.8。** 已整理助手、Hub、热点发现、模板协议和剪同款流程。待补 11.8 登录后的助手审阅与采用、Hub 转多轨、热榜到剪同款的截图。用同一模板换短、长、横竖及数量不足的素材，记录自动裁剪、补长、槽位匹配和效果保留。 [剪映 11.8 调研](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/followups/20261117-appendix-c/jianying-11-8-interactions.md)
   - **CapCut。** 已整理 EditPilot、AI 延长的公开流程和演示。待在目标版本和地区实测 EditPilot 的入口、审阅与撤回，以及 AI 延长的可选秒数、费用确认和前后镜头衔接，并补对应截图。 [CapCut 调研](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/followups/20261117-appendix-c/capcut-interactions.md)
4. **视觉风格素材来源。** 已入库 LUT、预设、样张和字体的来源清单，逐项记录许可、商用及随软件分发条件。素材选定后还需核对实际文件版本、授权与署名，并制作同一素材的应用前后样张。 [视觉素材来源](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/followups/20261117-appendix-c/visual-style-sources.md)
5. **中文转写。** 已入库 Whisper、FireRedASR、Fun-ASR、SenseVoice 的公开中文字错误率、字词时间戳、Apple 芯片速度和许可。待在同一台 Mac、同一批中文口播和相同对齐设置下实测字错误率、字词边界偏差和端到端耗时。 [中文转写公开对比](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/followups/20261117-appendix-c/chinese-asr.md)
6. **生成服务。** 已入库 Seedance、可灵、MiniMax、Vidu 的公开接口、价格、时长、延长、首尾帧和生成标识。待用目标账号和模型核对可用性、实际扣费、续写和首尾帧衔接质量，并检查可见标识与文件内标识在剪辑导出后是否保留。 [生成服务公开对比](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/main/library-sync/followups/20261117-appendix-c/generation-services.md)
